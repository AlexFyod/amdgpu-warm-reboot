#requires -Version 5.1
#requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs, updates, or removes the AMDGPU Warm Reboot service.

.DESCRIPTION
    Run in an elevated PowerShell session from the extracted Windows x64
    release ZIP. The installer uses the bundled executable and GPUPerfAPI
    runtime, prompts for an AMD adapter, and checks access before installation.
    Running from a source checkout builds locally with Visual Studio C++ Build
    Tools and a Windows SDK.

.PARAMETER SdkArchive
    Path to a trusted GPUPerfAPI Windows ZIP for an offline build from source.
    A sibling <archive>.sha256 file enables local checksum verification.

.PARAMETER AdapterId
    Adapter ID reported by amdgpu-warm-reboot.exe --list. If omitted, the
    installer selects a single detected adapter or prompts when several appear.

.PARAMETER CrossOS
    Request peak clocks at the later shutdown notification. Use -CrossOS:$false
    to select preshutdown. Omitting the switch prompts for a mode. Windows
    controls the firmware reset method in both modes.

.PARAMETER Uninstall
    Stops and removes the service and its installed files.

.EXAMPLE
    .\install-amdgpu-warm-reboot-windows.ps1
    Installs the utility with interactive selection.

.EXAMPLE
    .\install-amdgpu-warm-reboot-windows.ps1 -Uninstall
    Removes the installed utility and service.
#>

[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
    [Parameter(ParameterSetName = 'Install')]
    [string] $SdkArchive,

    [Parameter(ParameterSetName = 'Install')]
    [string] $AdapterId,

    [Parameter(ParameterSetName = 'Install')]
    [switch] $CrossOS,

    [Parameter(ParameterSetName = 'Uninstall', Mandatory)]
    [switch] $Uninstall
)

$ErrorActionPreference = 'Stop'
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw 'Run this installer from an elevated 64-bit PowerShell session on x64 Windows.'
}

$name = 'AmdGpuWarmReboot'
$root = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) $name
$exe = 'amdgpu-warm-reboot.exe'
$binary = '"{0}" --service' -f (Join-Path $root $exe)
$parameters = "HKLM:\SYSTEM\CurrentControlSet\Services\$name\Parameters"
$eventSource = "HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\$name"
$managedFiles = @($exe, 'GPUPerfAPIDX12-x64.dll', 'GPUPerfAPI-LICENSE.txt')

function Initialize-InstallFiles {
    param(
        [string] $SourceRoot,
        [string] $Destination,
        [string[]] $Files,
        [string] $SdkArchive
    )

    # A checkout always builds its own revision, even if it contains old binaries.
    $buildScript = Join-Path $SourceRoot 'windows\build.ps1'
    if (Test-Path -LiteralPath $buildScript -PathType Leaf) {
        & $buildScript -OutputDirectory $Destination -SdkArchive $SdkArchive
        return
    }

    if ($SdkArchive) {
        throw 'Use -SdkArchive from a source checkout. The release includes the GPUPerfAPI runtime.'
    }

    $bin = Join-Path $SourceRoot 'bin'
    foreach ($file in $Files) {
        $path = Join-Path $bin $file
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Missing bin\$file. Extract the entire Windows x64 release ZIP before running the installer."
        }
        Copy-Item -LiteralPath $path -Destination $Destination
    }
}

function Select-AmdAdapter {
    param(
        [string[]] $Lines,
        [string] $Requested
    )

    # Match the tab-separated output from the utility's --list command.
    $cards = @(foreach ($line in $Lines) {
        if ($line -notmatch '^(1002-[0-9A-F]{4}-[0-9A-F]{8}-[0-9A-F]{2})\t(.+)$') {
            throw "Unexpected adapter description '$line'."
        }
        [pscustomobject]@{
            Id          = $Matches[1]
            Description = $Matches[2]
        }
    })
    if (-not $cards.Count) {
        throw 'No AMD hardware adapters found. Install the AMD graphics driver first.'
    }
    for ($i = 0; $i -lt $cards.Count; $i++) {
        Write-Host ('  [{0}] {1}  ({2})' -f ($i + 1), $cards[$i].Description, $cards[$i].Id)
    }
    if (-not $Requested) {
        $index = 1
        if ($cards.Count -gt 1) {
            do {
                $answer = Read-Host 'Select an AMD GPU by number, or q to cancel'
                if ($answer -eq 'q') {
                    return
                }
            } until ([int]::TryParse($answer, [ref]$index) -and $index -ge 1 -and $index -le $cards.Count)
        }
        $Requested = $cards[$index - 1].Id
    }
    $selected = @($cards | Where-Object Id -eq $Requested)
    if ($selected.Count -ne 1) {
        throw "Expected exactly one adapter with ID '$Requested'. Found $($selected.Count)."
    }
    Write-Host "Selected $($selected[0].Description)."
    return $selected[0].Id
}

function Read-CrossOSMode {
    Write-Host 'Standard mode requests peak clocks at preshutdown.'
    Write-Host 'Cross-OS mode uses the later shutdown notification. Windows controls the reset method.'
    do {
        $answer = Read-Host 'Enable cross-OS mode? [y/N/q]'
        if ($answer -eq 'q') {
            return
        }
    } until ($answer -in @('y', 'yes', 'n', 'no', ''))
    return $answer -in @('y', 'yes')
}

function Stop-RebootService {
    # The SCM can see STOPPED just before the process releases its executable.
    $process = $null
    if ($existing.ProcessId) {
        $process = Get-Process -Id $existing.ProcessId -ErrorAction SilentlyContinue
    }
    Stop-Service -Name $name
    if ($process -and -not $process.WaitForExit(5000)) {
        throw "The $name service process did not exit."
    }
}

function Remove-RebootService {
    & "$env:SystemRoot\System32\sc.exe" delete $name
    if ($LASTEXITCODE -ne 0) {
        throw "Could not delete service $name."
    }
}

function New-RebootEventSource {
    [Diagnostics.EventLog]::CreateEventSource($name, 'Application')
}

function Remove-RebootEventSource {
    [Diagnostics.EventLog]::DeleteEventSource($name)
}

function Remove-InstalledFiles {
    foreach ($file in $managedFiles) {
        $path = Join-Path $root $file
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            Remove-Item -LiteralPath $path -Force
        }
    }
    if ((Test-Path -LiteralPath $root) -and -not (Get-ChildItem -LiteralPath $root -Force)) {
        [IO.Directory]::Delete($root)
    }
}

function Restore-RebootService {
    param([string] $Backup, [string[]] $ChangedFiles, [string[]] $ChangedValues, $OldConfig)

    $failed = $false
    # Attempt every restoration even if an earlier one failed.
    foreach ($file in $changedFiles) {
        try {
            $saved = Join-Path $backup $file
            $target = Join-Path $root $file
            if (Test-Path -LiteralPath $saved -PathType Leaf) {
                [IO.File]::Copy($saved, $target, $true)
            } else {
                [IO.File]::Delete($target)
            }
        } catch {
            $failed = $true
            Write-Warning "Could not restore $file. $_"
        }
    }
    foreach ($key in $changedValues) {
        try {
            Set-ItemProperty -LiteralPath $parameters -Name $key -Value $oldConfig.$key
        } catch {
            $failed = $true
            Write-Warning "Could not restore $key to $($oldConfig.$key). $_"
        }
    }
    if ($existing.State -eq 'Running' -and -not $failed) {
        try {
            Start-Service -Name $name
        } catch {
            $failed = $true
            Write-Warning "Could not restart $name. $_"
        }
    }
    return (-not $failed)
}

function Uninstall-RebootService {
    # Keep every managed file recoverable until the SCM accepts deletion.
    $backup = "$root-" + [IO.Path]::GetRandomFileName() + '.previous'
    $null = New-Item -Path $backup -ItemType Directory
    $changedFiles = @()
    $removedSource = $false
    $keepBackup = $true
    try {
        Stop-RebootService
        foreach ($file in $managedFiles) {
            $target = Join-Path $root $file
            if (Test-Path -LiteralPath $target -PathType Leaf) {
                [IO.File]::Move($target, (Join-Path $backup $file))
                $changedFiles += $file
            }
        }
        if (Test-Path -LiteralPath $eventSource) {
            Remove-RebootEventSource
            $removedSource = $true
        }
        Remove-RebootService
        $keepBackup = $false
    } catch {
        $sourceRestored = $true
        if ($removedSource) {
            try {
                New-RebootEventSource
            } catch {
                $sourceRestored = $false
                Write-Warning "Could not restore the event source for $name. $_"
            }
        }
        # Always attempt file recovery, even when the Event Log is unavailable.
        $serviceRestored = Restore-RebootService -Backup $backup -ChangedFiles $changedFiles
        $keepBackup = -not ($sourceRestored -and $serviceRestored)
        throw
    } finally {
        if ($keepBackup) {
            Write-Warning "Recovery was incomplete. Previous files are in $backup."
        } else {
            Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Continue
        }
    }
    if ((Test-Path -LiteralPath $root) -and -not (Get-ChildItem -LiteralPath $root -Force)) {
        [IO.Directory]::Delete($root)
    }
}

function Install-StagedService {
    param([string] $Stage, [string] $Id, [bool] $Mode)

    # Keep backups beside staging so cleanup cannot erase a failed recovery.
    $backup = "$Stage.previous"
    $changedFiles = @()
    $changedValues = @()
    $createdService = $createdSource = $createdRoot = $false
    $keepBackup = [bool]$existing
    if ($existing) {
        $oldConfig = Get-ItemProperty -LiteralPath $parameters
        $null = New-Item -Path $backup -ItemType Directory
    }

    try {
        if ($existing) {
            Stop-RebootService
        } else {
            $null = New-Item -Path $root -ItemType Directory
            $createdRoot = $true
        }

        # All three directories are on the same volume. A failed move of a
        # locked file leaves the original intact and out of the rollback list.
        foreach ($file in $managedFiles) {
            $source = Join-Path $Stage $file
            if (-not [IO.File]::Exists($source)) { continue }
            $target = Join-Path $root $file
            $replacing = $existing -and (Test-Path -LiteralPath $target -PathType Leaf)
            if ($replacing) {
                [IO.File]::Move($target, (Join-Path $backup $file))
                $changedFiles += $file
            }
            [IO.File]::Move($source, $target)
            if (-not $replacing) { $changedFiles += $file }
        }
        if (-not (Test-Path -LiteralPath $eventSource)) {
            New-RebootEventSource
            $createdSource = $true
        }
        if (-not $existing) {
            $settings = @{
                Name           = $name
                DisplayName    = 'AMDGPU Warm Reboot'
                BinaryPathName = $binary
                StartupType    = 'Automatic'
                Credential     = [pscredential]::new('NT AUTHORITY\LocalService', [Security.SecureString]::new())
            }
            (New-Service @settings).Dispose()
            $createdService = $true
            $null = New-Item -Path $parameters
        }
        $null = New-ItemProperty -LiteralPath $parameters -Name AdapterId -Value $Id -PropertyType String -Force
        $changedValues += 'AdapterId'
        $null = New-ItemProperty -LiteralPath $parameters -Name CrossOS -Value ([int]$Mode) -PropertyType DWord -Force
        $changedValues += 'CrossOS'
        Start-Service -Name $name
        $keepBackup = $false
    } catch {
        if ($existing) {
            $keepBackup = -not (Restore-RebootService -Backup $backup -ChangedFiles $changedFiles `
                -ChangedValues $changedValues -OldConfig $oldConfig)
        } else {
            if ($createdService) { Remove-RebootService }
            if ($createdRoot) { Remove-InstalledFiles }
        }
        if ($createdSource) {
            Remove-RebootEventSource
        }
        throw
    } finally {
        if ($keepBackup) {
            Write-Warning "Recovery was incomplete. Previous files are in $backup."
        } elseif ($existing) {
            Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Continue
        }
    }
}

$existing = Get-CimInstance -ClassName Win32_Service -Filter "Name='$name'"
if ($existing -and $existing.PathName -ne $binary) {
    throw "Another service is already using the name $name."
}
if ((Test-Path -LiteralPath $root) -and
    ((Get-Item -LiteralPath $root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw "Refusing to install or remove files through a link at $root."
}

if ($Uninstall) {
    if (-not $existing) {
        Write-Host 'AMDGPU Warm Reboot is not installed.'
        return
    }
    Uninstall-RebootService
    Write-Host 'Removed AMDGPU Warm Reboot.'
    return
}
if (-not $existing -and ((Test-Path -LiteralPath $root) -or (Test-Path -LiteralPath $eventSource))) {
    throw "No matching service owns the existing installation directory or event source for $name."
}

# Stage under Program Files so the EXE and DLL inherit its access controls.
$stage = Join-Path (Split-Path -Parent $root) ("$name-" + [IO.Path]::GetRandomFileName())
$null = New-Item -Path $stage -ItemType Directory
try {
    Initialize-InstallFiles -SourceRoot $PSScriptRoot -Destination $stage -Files $managedFiles -SdkArchive $SdkArchive
    $tool = Join-Path $stage $exe
    $lines = @(& $tool --list)
    if ($LASTEXITCODE -ne 0) {
        throw 'DXGI adapter enumeration failed.'
    }
    $id = Select-AmdAdapter $lines $AdapterId
    if (-not $id) {
        return
    }
    $mode = $CrossOS.IsPresent
    if (-not $PSBoundParameters.ContainsKey('CrossOS')) {
        $mode = Read-CrossOSMode
        if ($null -eq $mode) {
            return
        }
    }

    & $tool --check $id
    if ($LASTEXITCODE -ne 0) {
        throw 'GPUPerfAPI could not open this adapter. No installation changes made.'
    }

    Install-StagedService -Stage $stage -Id $id -Mode $mode
    Write-Host "Installed $name for $id. Cross-OS mode = $mode."
    Write-Host "The service is running. Installed utility at $root\$exe."
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
