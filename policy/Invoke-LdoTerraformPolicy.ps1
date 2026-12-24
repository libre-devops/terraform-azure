<#
.SYNOPSIS
    Checks Terraform policies and their tests with tfpolicy, using the LibreDevOpsHelpers module.

.DESCRIPTION
    The script behind the libre-devops/terraform-azure/policy GitHub Action. Checks the format of the
    files, the Libre DevOps standard, the attributes they read against the provider schemas, and the
    tests. Nothing signs in to Azure or HCP Terraform, and no plan is judged. String-typed boolean
    parameters are used so the composite action can pass them straight through.
#>
param (
    [string]$PoliciesPath = "policies",
    [string]$TestsPath = "tests",
    [string]$InstallTfPolicy = "true",
    [string]$TfPolicyVersion = "0.5.0",
    [string]$ExcludeRulesJson = "[]",
    [string]$SoftFail = "false",
    [string]$LogLevel = "INFO",
    [string]$LogFormat = "Text"
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..' 'Import-LdoHelpers.ps1')

if (-not $env:LDO_SERVICE_NAME) { $env:LDO_SERVICE_NAME = 'terraform-azure-policy' }
Set-LdoLogLevel -Level ($LogLevel.ToUpperInvariant())
Set-LdoLogFormat -Format $LogFormat
Set-LdoTraceContext -Generate
Clear-LdoFinding
$invocation = $MyInvocation.MyCommand.Name

try {
    if (ConvertTo-LdoBoolean $InstallTfPolicy) { Install-LdoTfPolicy -Version $TfPolicyVersion }
    Invoke-LdoTfPolicyCheck -PolicyPath $PoliciesPath -TestPath $TestsPath `
        -ExcludeRule @($ExcludeRulesJson | ConvertFrom-Json) -SoftFail:(ConvertTo-LdoBoolean $SoftFail)
    Write-LdoLog -Level SUCCESS -Message 'Terraform policy checks completed.' -InvocationName $invocation
}
catch {
    Write-LdoLog -Level ERROR -Message "Terraform policy checks failed: $($_.Exception.Message)" -InvocationName $invocation
    exit 1
}
