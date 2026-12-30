#requires -Version 5.1
<#
.SYNOPSIS
    Stages the GPUPerfAPI Windows SDK ZIP and returns the upstream tag for downloads.

.DESCRIPTION
    Online builds use the latest stable release and require its SHA-256 digest.
    Offline builds use a trusted local ZIP and check a sibling .sha256 file if present.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Destination,

    [string] $SdkArchive
)

$ErrorActionPreference = 'Stop'
$expectedHash = $null
$tag = $null

if ($SdkArchive) {
    Copy-Item -LiteralPath $SdkArchive -Destination $Destination
    $checksumFile = "$SdkArchive.sha256"
    if (Test-Path -LiteralPath $checksumFile -PathType Leaf) {
        $checksum = Get-Content -LiteralPath $checksumFile -TotalCount 1
        if ($checksum -notmatch '^(?:sha256:)?([a-f0-9]{64})(?:\s|$)') {
            throw "Invalid SHA-256 checksum in $checksumFile."
        }
        $expectedHash = $Matches[1]
    } else {
        Write-Warning "Using the supplied SDK archive without a checksum file: $SdkArchive"
    }
} else {
    $headers = @{ Accept = 'application/vnd.github+json' }
    if ($env:GITHUB_ACTIONS -and $env:GITHUB_TOKEN) {
        $headers.Authorization = "Bearer $env:GITHUB_TOKEN"
    }
    $uri = 'https://api.github.com/repos/GPUOpen-Tools/gpu_performance_api/releases/latest'
    $release = Invoke-RestMethod -Uri $uri -Headers $headers -UserAgent 'amdgpu-warm-reboot' -UseBasicParsing
    $tag = $release.tag_name
    if (-not $tag -or $release.draft -or $release.prerelease) {
        throw 'GitHub did not return a stable GPUPerfAPI release.'
    }

    $assets = @($release.assets | Where-Object {
        $_.state -eq 'uploaded' -and $_.name -match '^GPUPerfAPI-(?:Windows-)?[0-9]+(?:\.[0-9]+)*\.zip$'
    })
    if ($assets.Count -ne 1) {
        throw "Expected one Windows SDK ZIP in GPUPerfAPI $tag. Found $($assets.Count)."
    }

    $asset = $assets[0]
    if (-not $asset.digest -or $asset.digest -notmatch '^sha256:([a-f0-9]{64})$') {
        throw "GitHub did not provide a valid SHA-256 digest for $($asset.name)."
    }
    $expectedHash = $Matches[1]
    Write-Host "Downloading GPUPerfAPI $tag ($($asset.name))"
    Invoke-WebRequest -UseBasicParsing -Uri $asset.browser_download_url -OutFile $Destination
}

$actualHash = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
if ($expectedHash -and $actualHash -ne $expectedHash) {
    throw 'GPUPerfAPI SDK archive failed SHA-256 verification.'
}
Write-Host "GPUPerfAPI SDK SHA-256: $actualHash"
return $tag
