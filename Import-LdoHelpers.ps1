<#
.SYNOPSIS
    Loads the LibreDevOpsHelpers module: from PSGallery first, or a local copy when that fails.

.DESCRIPTION
    Dot-sourced by the scripts behind the actions in this repository. The published module is
    installed from PSGallery. When that is not possible (for example an offline runner), a local copy
    is imported instead: the one LDO_HELPERS_PATH points at, or one beside this script.
#>
try {
    Write-Host "Installing LibreDevOpsHelpers from PSGallery..."
    Install-Module LibreDevOpsHelpers -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
    Import-Module LibreDevOpsHelpers -Force -ErrorAction Stop
}
catch {
    Write-Host "PSGallery install failed ($($_.Exception.Message)); trying a local copy..."
    $localCandidates = @(
        $env:LDO_HELPERS_PATH,
        (Join-Path $PSScriptRoot 'LibreDevOpsHelpers/LibreDevOpsHelpers.psd1'),
        (Join-Path $PSScriptRoot 'vendor/LibreDevOpsHelpers/LibreDevOpsHelpers.psd1')
    ) | Where-Object { $_ -and (Test-Path $_) }

    if (-not $localCandidates) {
        throw 'Could not install or locate LibreDevOpsHelpers.'
    }
    Import-Module @($localCandidates)[0] -Force -ErrorAction Stop
}
