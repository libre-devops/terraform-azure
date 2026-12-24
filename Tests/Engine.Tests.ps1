BeforeAll {
    $script:EnginePath = Join-Path $PSScriptRoot '..' 'Invoke-LdoTerraform.ps1'
}

Describe 'Invoke-LdoTerraform.ps1' {

    It 'exists at the repository root' {
        Test-Path $EnginePath | Should -BeTrue
    }

    It 'parses without syntax errors' {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path $EnginePath), [ref]$null, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }

    It 'declares the expected run-* parameters' -ForEach @(
        'RunTerraformInit', 'RunTerraformValidate', 'RunTerraformPlan',
        'RunTerraformPlanDestroy', 'RunTerraformApply', 'RunTerraformDestroy',
        'RunTfLint', 'RunTrivy', 'RunConftest', 'RunTfPolicy'
    ) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path $EnginePath), [ref]$null, [ref]$null)
        $names = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        $names | Should -Contain $_
    }
}

Describe 'The scripts and the actions that call them' {

    It '<_> parses without syntax errors' -ForEach @('Import-LdoHelpers.ps1', 'policy/Invoke-LdoTerraformPolicy.ps1') {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path (Join-Path $PSScriptRoot '..' $_)), [ref]$null, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }

    # An input nobody passes on, or a parameter that is not there or gets nothing, is only seen when it is used.
    It '<Action> uses every input it declares, and passes <Script> every parameter it has and no other' -ForEach @(
        @{ Action = 'action.yaml'; Script = 'Invoke-LdoTerraform.ps1' }
        @{ Action = 'policy/action.yaml'; Script = 'policy/Invoke-LdoTerraformPolicy.ps1' }
    ) {
        $text = Get-Content -Raw (Join-Path $PSScriptRoot '..' $Action)
        $inputs, $runs = ($text -split '(?m)^inputs:')[1] -split '(?m)^runs:'
        foreach ($name in [regex]::Matches($inputs, '(?m)^  ([a-z][a-z0-9-]*):').ForEach{ $_.Groups[1].Value }) {
            $runs | Should -Match "inputs\.$name(?![\w-])"
        }
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Resolve-Path (Join-Path $PSScriptRoot '..' $Script)), [ref]$null, [ref]$null)
        $parameters = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        $passed = [regex]::Matches($runs, '(?m)^          -(\w+)\s').ForEach{ $_.Groups[1].Value }
        foreach ($name in $passed) { $parameters | Should -Contain $name }
        # Signing in as a person is for running the script by hand.
        foreach ($name in $parameters -ne 'UseAzureUserLogin') { $passed | Should -Contain $name }
    }
}
