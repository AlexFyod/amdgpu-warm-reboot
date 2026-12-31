#requires -Version 5.1
# Exercise the installer's staging and prompts without registering a service.
param(
    [string] $SdkArchive,
    [string] $PackagePath
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $root 'install-amdgpu-warm-reboot-windows.ps1'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$errors)
if ($errors) { throw ($errors -join [Environment]::NewLine) }

# Load the functions under test without executing the elevated installer.
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $statement.Name -in @('Initialize-InstallFiles', 'Select-AmdAdapter', 'Read-CrossOSMode',
            'Install-StagedService', 'Uninstall-RebootService', 'Restore-RebootService')) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}
function Read-Host($Prompt) { return $answers.Dequeue() }
$answers = [Collections.Generic.Queue[string]]::new()
$card = '1002-744C-12341043-C8'
$igpu = '1002-164E-00000000-00'
$lines = @("$igpu`tIntegrated", "$card`tRX 7900 XTX")
if ((Select-AmdAdapter @($lines[1]) '') -ne $card) { throw 'Single adapter selection failed.' }
if ((Select-AmdAdapter $lines $igpu) -ne $igpu) { throw 'Explicit adapter selection failed.' }
$answers.Enqueue('0')
$answers.Enqueue('2')
if ((Select-AmdAdapter $lines '') -ne $card) { throw 'Interactive GPU selection failed.' }
$answers.Enqueue('q')
if ($null -ne (Select-AmdAdapter $lines '')) { throw 'GPU cancellation failed.' }
$rejected = $false
try {
    Select-AmdAdapter @($lines[1], $lines[1]) $card
} catch {
    $rejected = $_.Exception.Message -like 'Expected exactly one adapter*'
}
if (!$rejected) { throw 'Ambiguous selection was not rejected.' }
$answers.Enqueue('')
$answers.Enqueue('y')
$answers.Enqueue('q')
if ($false -ne (Read-CrossOSMode)) { throw 'Standard mode should be the default.' }
if ($true -ne (Read-CrossOSMode)) { throw 'Cross-OS mode selection failed.' }
if ($null -ne (Read-CrossOSMode)) { throw 'Mode cancellation failed.' }

$out = Join-Path $PSScriptRoot ('Windows build ' + [IO.Path]::GetRandomFileName())
try {
    $stage = Join-Path $out 'stage'
    $null = [IO.Directory]::CreateDirectory($stage)

    # Exercise updates and removals with real file locks and mock services.
    & {
        $name = 'TestService'
        $existing = [pscustomobject]@{ State = 'Running' }
        $managedFiles = @('test.exe', 'test.dll')
        $parameters = 'MockParameters'
        function Stop-RebootService { $service.Running = $false }
        function Remove-RebootEventSource { $service.Source = $false }
        function New-RebootEventSource {
            if ($scenario -eq 'event-restore-failed') { throw 'Event source recovery failed' }
            $service.Source = $true
        }
        function Remove-RebootService {
            if ($scenario -in @('delete-failed', 'event-restore-failed')) { throw 'Service deletion failed' }
            $service.Deleted = $true
        }
        function Start-Service($Name) {
            if ($config.AdapterId -eq 'new' -and $scenario -ne 'success') { throw 'Startup failed' }
            if ($scenario -eq 'restart-failed') { throw 'Restart failed' }
            $service.Running = $true
        }
        function Get-ItemProperty($LiteralPath) { return $config.Clone() }
        function New-ItemProperty($LiteralPath, $Name, $Value, $PropertyType, [switch] $Force) {
            $config[$Name] = $Value
        }
        function Set-ItemProperty($LiteralPath, $Name, $Value) { $config[$Name] = $Value }

        $removals = @('remove-locked', 'delete-failed', 'event-restore-failed', 'remove')
        $scenarios = @('locked', 'startup-failed', 'restart-failed', 'success') + $removals
        foreach ($scenario in $scenarios) {
            $root = Join-Path $out "installed-$scenario"
            $removing = $scenario -in $removals
            $eventSource = $root   # An existing path stands in for a registered source.
            $update = Join-Path $out "update-$scenario"
            $null = [IO.Directory]::CreateDirectory($root)
            $null = [IO.Directory]::CreateDirectory($update)
            foreach ($file in $managedFiles) {
                [IO.File]::WriteAllText((Join-Path $root $file), 'old')
                [IO.File]::WriteAllText((Join-Path $update $file), 'new')
            }
            $config = @{ AdapterId = 'old'; CrossOS = 0 }
            $service = @{ Running = $true; Deleted = $false; Source = $true }
            $lock = $null
            if ($scenario -in @('locked', 'remove-locked')) {
                $lock = [IO.File]::OpenRead((Join-Path $root 'test.dll'))
            }
            $failed = $false
            try {
                if ($removing) {
                    Uninstall-RebootService
                } else {
                    Install-StagedService -Stage $update -Id 'new' -Mode $true
                }
            } catch {
                $failed = $true
                if ($scenario -in @('success', 'remove')) { throw }
            } finally {
                if ($lock) { $lock.Dispose() }
            }
            if ($service.Source -ne ($scenario -notin @('remove', 'event-restore-failed'))) {
                throw "Incorrect event source state after $scenario."
            }
            if ($removing) {
                $retained = @(Get-ChildItem -LiteralPath $out -Directory -Filter "installed-$scenario-*.previous")
                if ($retained.Count -ne [int]($scenario -eq 'event-restore-failed')) {
                    throw "Incorrect removal backup cleanup after $scenario."
                }
            }
            if ($scenario -eq 'remove') {
                if (!$service.Deleted -or $service.Running -or (Test-Path -LiteralPath $root)) {
                    throw 'Service removal left installed files or a registered service.'
                }
                continue
            }
            $expected = if ($scenario -eq 'success') { 'new' } else { 'old' }
            if ($service.Deleted -or $failed -ne ($scenario -ne 'success') -or
                $service.Running -ne ($scenario -ne 'restart-failed') -or
                $config.AdapterId -ne $expected -or $config.CrossOS -ne [int]($scenario -eq 'success')) {
                throw "Incorrect service or configuration after $scenario."
            }
            foreach ($file in $managedFiles) {
                if ([IO.File]::ReadAllText((Join-Path $root $file)) -ne $expected) {
                    throw "Incorrect $file after $scenario."
                }
            }
            if ((Test-Path -LiteralPath "$update.previous") -ne ($scenario -eq 'restart-failed')) {
                throw "Incorrect backup cleanup after $scenario."
            }
            if ($scenario -eq 'restart-failed') {
                foreach ($file in $managedFiles) {
                    if ([IO.File]::ReadAllText((Join-Path "$update.previous" $file)) -ne 'old') {
                        throw "Missing $file from the recovery backup."
                    }
                }
            }
        }
    }

    # Keep these mocks local so the real source build can download its SDK.
    & {
        $fetch = Join-Path $root 'windows\get-gpuperfapi.ps1'
        $sample = Join-Path $out 'fixture.zip'
        $destination = Join-Path $out 'download.zip'
        Set-Content -LiteralPath $sample -Value 'SDK fixture' -Encoding Ascii
        $hash = (Get-FileHash -LiteralPath $sample).Hash.ToLowerInvariant()
        $windowsAsset = @{
            name                 = 'GPUPerfAPI-10.2.0.zip'
            state                = 'uploaded'
            browser_download_url = 'https://example.invalid/windows.zip'
            digest               = "sha256:$hash"
        }
        $metadata = @{
            tag_name = 'v10.2.0'
            assets   = @(
                @{ name = 'GPUPerfAPI-Linux-10.2.0.tgz'; state = 'uploaded' }
                $windowsAsset
            )
        }
        function Invoke-RestMethod($Uri, $Headers, $UserAgent, [switch] $UseBasicParsing) {
            if ($Uri -ne 'https://api.github.com/repos/GPUOpen-Tools/gpu_performance_api/releases/latest') {
                throw "Unexpected SDK endpoint: $Uri"
            }
            return $metadata
        }
        function Invoke-WebRequest($Uri, $OutFile, [switch] $UseBasicParsing) {
            if ($Uri -ne $windowsAsset.browser_download_url) { throw 'Incorrect SDK asset.' }
            Copy-Item -LiteralPath $sample -Destination $OutFile
        }
        function Assert-SdkFailure([string] $Expected) {
            try {
                & $fetch -Destination $destination
            } catch {
                if ($_.Exception.Message -like $Expected) { return }
                throw
            }
            throw "Expected SDK error: $Expected"
        }

        $resolvedTag = & $fetch -Destination $destination
        if ($resolvedTag -ne $metadata.tag_name) { throw 'Incorrect GPUPerfAPI release tag.' }
        $windowsAsset.digest = $null
        Assert-SdkFailure 'GitHub did not provide a valid SHA-256 digest*'
        $windowsAsset.digest = 'sha256:' + ('0' * 64)
        Assert-SdkFailure 'GPUPerfAPI SDK archive failed SHA-256 verification*'
        $metadata.assets += $windowsAsset
        Assert-SdkFailure 'Expected one Windows SDK ZIP*'

        Set-Content -LiteralPath "$sample.sha256" -Value $hash -Encoding Ascii
        & $fetch -Destination $destination -SdkArchive $sample
    }

    $source = $root
    $files = @('amdgpu-warm-reboot.exe', 'GPUPerfAPIDX12-x64.dll', 'GPUPerfAPI-LICENSE.txt')

    if ($PackagePath) {
        $digest = (Get-FileHash -LiteralPath $PackagePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $filename = [IO.Path]::GetFileName($PackagePath)
        if ((Get-Content -LiteralPath "$PackagePath.sha256" -Raw) -cne "$digest  $filename`n") {
            throw 'The packaged checksum does not match the ZIP.'
        }
        $source = Join-Path $out 'extracted'
        Expand-Archive -LiteralPath $PackagePath -DestinationPath $source
        foreach ($file in 'install-amdgpu-warm-reboot-windows.ps1', 'uninstall-amdgpu-warm-reboot-windows.ps1',
            'LICENSE', 'README.md') {
            $original = Get-FileHash -LiteralPath (Join-Path $root $file)
            $packaged = Get-FileHash -LiteralPath (Join-Path $source $file)
            if ($original.Hash -ne $packaged.Hash) {
                throw "Incorrect release file: $file"
            }
        }
        if (Test-Path -LiteralPath (Join-Path $source 'windows\build.ps1')) {
            throw 'The packaged installer would build from source.'
        }
    }

    # Test the removal entry point against a stub in an isolated directory.
    # The real installer enforces elevation and would modify the host service.
    $wrapper = 'uninstall-amdgpu-warm-reboot-windows.ps1'
    Copy-Item -LiteralPath (Join-Path $source $wrapper) -Destination $out
    Set-Content -LiteralPath (Join-Path $out 'install-amdgpu-warm-reboot-windows.ps1') -Value @'
param([switch] $Uninstall)
if ($Uninstall -and !$args.Count) { 'Removal requested' }
'@
    $result = & (Join-Path $out $wrapper)
    if ($result -ne 'Removal requested') { throw 'Uninstaller did not request removal.' }

    Initialize-InstallFiles -SourceRoot $source -Destination $stage -Files $files -SdkArchive $SdkArchive
    if (-not (Test-Path -LiteralPath (Join-Path $stage 'GPUPerfAPIDX12-x64.dll') -PathType Leaf)) {
        throw 'Missing GPUPerfAPI runtime DLL.'
    }
    $exe = Join-Path $stage 'amdgpu-warm-reboot.exe'
    & $exe --help
    if ($LASTEXITCODE -ne 0) { throw 'Cannot start utility.' }
    & $exe --list
    if ($LASTEXITCODE -ne 0) { throw 'DXGI discovery failed.' }

    if ($PackagePath) {
        # A partial extraction must fail before the installer tries to run the EXE.
        Remove-Item -LiteralPath (Join-Path $source 'bin\GPUPerfAPIDX12-x64.dll')
        $rejected = $false
        try {
            Initialize-InstallFiles -SourceRoot $source -Destination $stage -Files $files
        } catch {
            $rejected = $_.Exception.Message -like 'Missing bin\GPUPerfAPIDX12-x64.dll*'
        }
        if (-not $rejected) { throw 'Incomplete release package was accepted.' }
    }
} finally {
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
}
