<#
.SYNOPSIS
    Loads the LibreDevOpsHelpers module: from PSGallery first, or a copy that is there already when that fails.

.DESCRIPTION
    Dot-sourced by the scripts behind the actions in this repository. The published module is
    installed from PSGallery, which is asked three times. When that is not possible (an offline
    runner, or a Gallery that cannot be reached for a minute), a copy that is there already is
    imported instead: the one LDO_HELPERS_PATH points at, the one an earlier step of the job
    installed, or one beside this script. A destroy that follows an apply in the same job therefore
    still runs when the Gallery has gone away in between.
#>
$ldoHelpersLoaded = $false
foreach ($attempt in 1..3) {
    try {
        Write-Host "Installing LibreDevOpsHelpers from PSGallery..."
        Install-Module LibreDevOpsHelpers -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        Import-Module LibreDevOpsHelpers -Force -ErrorAction Stop
        $ldoHelpersLoaded = $true
        break
    }
    catch {
        Write-Host "PSGallery install failed ($($_.Exception.Message))."
        if ($attempt -lt 3) { Start-Sleep -Seconds (10 * $attempt) }
    }
}

if (-not $ldoHelpersLoaded) {
    Write-Host "Trying a copy that is there already..."
    $installed = Get-Module -ListAvailable -Name LibreDevOpsHelpers | Sort-Object Version -Descending | Select-Object -First 1
    $localCandidates = @(
        $env:LDO_HELPERS_PATH,
        $(if ($installed) { $installed.Path }),
        (Join-Path $PSScriptRoot 'LibreDevOpsHelpers/LibreDevOpsHelpers.psd1'),
        (Join-Path $PSScriptRoot 'vendor/LibreDevOpsHelpers/LibreDevOpsHelpers.psd1')
    ) | Where-Object { $_ -and (Test-Path $_) }

    if (-not $localCandidates) {
        throw 'Could not install or locate LibreDevOpsHelpers.'
    }
    Write-Host "Using $(@($localCandidates)[0])."
    Import-Module @($localCandidates)[0] -Force -ErrorAction Stop
}
