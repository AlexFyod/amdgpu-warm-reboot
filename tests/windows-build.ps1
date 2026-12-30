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

# Load only the functions that can run on a hosted machine without a Radeon.
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $statement.Name -in @('Initialize-InstallFiles', 'Select-AmdAdapter', 'Read-CrossOSMode')) {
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
    $source = $root
    $files = @('amdgpu-warm-reboot.exe', 'GPUPerfAPIDX12-x64.dll', 'GPUPerfAPI-LICENSE.txt')

    if ($PackagePath) {
        $source = Join-Path $out 'extracted'
        Expand-Archive -LiteralPath $PackagePath -DestinationPath $source
        foreach ($file in 'install-amdgpu-warm-reboot-windows.ps1', 'LICENSE', 'README.md') {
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
