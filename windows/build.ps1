#requires -Version 5.1
<#
.SYNOPSIS
    Builds the Windows AMDGPU Warm Reboot utility with MSVC.

.DESCRIPTION
    Verifies the pinned GPUPerfAPI archive, compiles the x64 executable,
    and places it beside the Direct3D 12 runtime DLL.

.PARAMETER OutputDirectory
    New or empty directory for the executable and its runtime files.

.PARAMETER SdkArchive
    Path to the pinned GPUPerfAPI ZIP. If omitted, the script downloads it.

.PARAMETER Package
    Create a Windows x64 release ZIP containing the installer, binaries,
    documentation, and licenses.

.EXAMPLE
    .\windows\build.ps1 -OutputDirectory .\out

.EXAMPLE
    .\windows\build.ps1 -OutputDirectory .\dist -Package
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $OutputDirectory,

    [string] $SdkArchive,

    [switch] $Package
)

$ErrorActionPreference = 'Stop'
if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw 'Build from a 64-bit PowerShell session on x64 Windows.'
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$missingTools = 'Install Visual Studio 2022 or newer with Desktop development with C++ and the Windows SDK.'
if (-not (Test-Path -LiteralPath $vswhere -PathType Leaf)) {
    throw $missingTools
}
$vs = & $vswhere -latest -products '*' -version '[17.0,)' `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ($LASTEXITCODE -ne 0 -or -not $vs) {
    throw $missingTools
}

$OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
[void] [IO.Directory]::CreateDirectory($OutputDirectory)
if (Get-ChildItem -LiteralPath $OutputDirectory -Force) {
    throw "Choose an empty output directory. '$OutputDirectory' is in use."
}

$work = Join-Path $OutputDirectory ([IO.Path]::GetRandomFileName())
[void] [IO.Directory]::CreateDirectory($work)
try {
    # Verify a private copy before extracting any headers or loading the DLL.
    $zip = Join-Path $work 'GPUPerfAPI.zip'
    $version = '4.4.1.3'
    $sha256 = '2e3eed3651f86f2a629ad7efe5bd28d14a769c2a91deeb26c5e4904eadbe1465'
    if ($SdkArchive) {
        Copy-Item -LiteralPath $SdkArchive -Destination $zip
    } else {
        $url = "https://github.com/GPUOpen-Tools/gpu_performance_api/releases/download/v$version/GPUPerfAPI-$version.zip"
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zip
    }
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $sha256) {
        throw "Expected the official GPUPerfAPI-$version.zip archive. SHA-256 verification failed."
    }

    $sdk = Join-Path $work 'sdk'
    Expand-Archive -LiteralPath $zip -DestinationPath $sdk
    $files = Get-ChildItem -LiteralPath $sdk -Recurse -File
    $header = $files | Where-Object {
        $_.Name -eq 'gpu_perf_api.h' -and $_.Directory.Name -eq 'gpu_performance_api'
    } | Select-Object -First 1
    $dll = $files | Where-Object Name -eq 'GPUPerfAPIDX12-x64.dll' | Select-Object -First 1
    if (-not $header -or -not $dll) {
        throw 'Missing GPUPerfAPI headers or the DirectX 12 x64 DLL.'
    }

    # Keep the Visual Studio environment local to the command interpreter.
    # Pass paths through quoted environment variables to allow spaces.
    $build = [Diagnostics.ProcessStartInfo]::new()
    $build.UseShellExecute = $false
    $build.FileName = "$env:SystemRoot\System32\cmd.exe"
    $build.WorkingDirectory = Join-Path $vs 'VC\Auxiliary\Build'
    $build.EnvironmentVariables['AMD_BUILD_DIR'] = $work
    $build.EnvironmentVariables['AMD_INCLUDE_DIR'] = $header.Directory.Parent.FullName
    $build.EnvironmentVariables['AMD_SOURCE'] = Join-Path $PSScriptRoot 'main.cpp'
    $build.Arguments = '/d /s /v:off /c "call .\vcvars64.bat && cd /d "%AMD_BUILD_DIR%" && ' +
        'cl.exe /nologo /std:c++17 /EHsc /MT /W4 /O2 /DUNICODE /D_UNICODE ' +
        '/DWIN32_LEAN_AND_MEAN /DNOMINMAX /D_WIN32_WINNT=0x0A00 /I"%AMD_INCLUDE_DIR%" ' +
        '"%AMD_SOURCE%" /Fe:amdgpu-warm-reboot.exe /link /MACHINE:X64 ' +
        'dxgi.lib d3d12.lib advapi32.lib user32.lib gdi32.lib"'
    $compiler = [Diagnostics.Process]::Start($build)
    try {
        $compiler.WaitForExit()
        if ($compiler.ExitCode -ne 0) {
            throw "MSVC build failed with exit code $($compiler.ExitCode)."
        }
    } finally {
        $compiler.Dispose()
    }

    $bin = $OutputDirectory
    if ($Package) {
        $bundle = Join-Path $work 'package'
        $bin = Join-Path $bundle 'bin'
        $null = [IO.Directory]::CreateDirectory($bin)
    }

    Copy-Item -LiteralPath (Join-Path $work 'amdgpu-warm-reboot.exe') -Destination $bin
    Copy-Item -LiteralPath $dll.FullName -Destination $bin
    $licensePath = Join-Path $bin 'GPUPerfAPI-LICENSE.txt'
    $license = $files | Where-Object BaseName -eq 'LICENSE' |
        Where-Object { Select-String -LiteralPath $_.FullName -SimpleMatch 'Advanced Micro Devices' -Quiet } |
        Sort-Object { $_.FullName.Length } | Select-Object -First 1
    if ($license) {
        Copy-Item -LiteralPath $license.FullName -Destination $licensePath
    } elseif ($Package) {
        # Use the matching source tag if the binary archive lacks AMD's notice.
        $licenseUrl = "https://raw.githubusercontent.com/GPUOpen-Tools/gpu_performance_api/v$version/LICENSE.txt"
        Invoke-WebRequest -UseBasicParsing -Uri $licenseUrl -OutFile $licensePath
    }

    if ($Package) {
        $repo = Split-Path -Parent $PSScriptRoot
        foreach ($file in 'install-amdgpu-warm-reboot-windows.ps1', 'README.md', 'LICENSE') {
            Copy-Item -LiteralPath (Join-Path $repo $file) -Destination $bundle
        }

        # Keep the installer at the archive root and the compiler workspace outside it.
        $archive = Join-Path $OutputDirectory 'amdgpu-warm-reboot-windows-x64.zip'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory($bundle, $archive)
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
