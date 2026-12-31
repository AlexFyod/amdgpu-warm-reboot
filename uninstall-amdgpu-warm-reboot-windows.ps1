#requires -Version 5.1
<#
.SYNOPSIS
    Removes the AMDGPU Warm Reboot service, event source, and installed files.

.DESCRIPTION
    Run in an elevated 64-bit PowerShell session from the extracted Windows
    release or a source checkout. The installer enforces administrator access
    and checks service ownership before removing files.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'install-amdgpu-warm-reboot-windows.ps1') -Uninstall
