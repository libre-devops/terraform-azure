BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:EnginePath = Join-Path $RepoRoot 'Invoke-LdoTerraform.ps1'

    # The names of the inputs an action declares, the text of its runs section, and every run: script in it.
    function Get-ActionPart {
        param([string]$Action)
        $text = Get-Content -Raw (Join-Path $RepoRoot $Action)
        $inputs, $runs = ($text -split '(?m)^inputs:')[1] -split '(?m)^runs:'
        $scripts = @()
        $indent = -1
        foreach ($line in $runs -split '\r?\n') {
            if ($line -match '^( *(?:- +)?)run:') {
                $indent = $Matches[1].Length
                $scripts += $line
            }
            elseif ($indent -ge 0 -and ($line -notmatch '\S' -or $line -match "^ {$($indent + 1)}")) {
                $scripts[-1] += "`n$line"
            }
            else { $indent = -1 }
        }
        [pscustomobject]@{
            Text = $text
            Inputs = [regex]::Matches($inputs, '(?m)^  ([a-z][a-z0-9-]*):').ForEach{ $_.Groups[1].Value }
            Runs = $runs
            Scripts = $scripts
        }
    }

    # Runs a copy of the engine with every helper replaced by a stub, so that nothing is installed,
    # no cloud is called and Terraform never starts. Returns the exit code, what init was given and
    # the stacks in the order they were run.
    function Invoke-StubbedEngine {
        param([string[]]$EngineArgs = @(), [hashtable]$Environment = @{}, [string[]]$Stacks = @('one'))

        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($stack in $Stacks) { New-Item -ItemType Directory -Path (Join-Path $work "stacks/$stack") -Force | Out-Null }
        Copy-Item $EnginePath $work

        $ast = [System.Management.Automation.Language.Parser]::ParseFile($EnginePath, [ref]$null, [ref]$null)
        $helpers = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -match '^\w+-Ldo\w+$' } | Sort-Object -Unique
        $quiet = $helpers | ForEach-Object { "function $_ { }" }
        $stub = @'
function ConvertTo-LdoBoolean { param($Value) "$Value" -eq 'true' }
function ConvertTo-LdoNull { param($Value) if ([string]::IsNullOrWhiteSpace($Value)) { $null } else { $Value } }
function New-LdoSpanId { 'span' }
function Get-LdoTerraformStackFolders { param($CodeRoot, $StacksToRun) $StacksToRun | ForEach-Object { Join-Path $CodeRoot $_ } }
function Write-LdoLog { param($Level, $Message) if ($Level -eq 'ERROR') { [Console]::Error.WriteLine($Message) } }
function Invoke-LdoTerraformInit {
    param($CodePath, [string[]]$InitArgs, [switch]$CreateBackendKey, $StackFolderName, $BackendKeyPrefix, $BackendKeySuffix)
    [pscustomobject]@{ InitArgs = @($InitArgs); Stack = (Split-Path $CodePath -Leaf) } | ConvertTo-Json -Compress | Add-Content -Path $env:LDO_TEST_INIT_RECORD
}
'@
        Set-Content -Path (Join-Path $work 'Import-LdoHelpers.ps1') -Value (@($quiet) + $stub)

        $record = Join-Path $work 'init.json'
        $saved = @{}
        foreach ($name in @($Environment.Keys) + 'LDO_TEST_INIT_RECORD') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
        try {
            foreach ($name in $Environment.Keys) { [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
            $env:LDO_TEST_INIT_RECORD = $record
            Push-Location $work
            $output = & pwsh -NoLogo -NoProfile -File (Join-Path $work 'Invoke-LdoTerraform.ps1') `
                -TerraformCodeLocation stacks -TerraformStackToRunJson (ConvertTo-Json -Compress -InputObject @($Stacks)) @EngineArgs 2>&1
            $code = $LASTEXITCODE
        }
        finally {
            Pop-Location
            foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
        }
        $inits = if (Test-Path $record) { @(Get-Content $record | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() }
        [pscustomobject]@{
            ExitCode = $code
            Output = ($output | Out-String)
            Init = if ($inits.Count -gt 0) { $inits[0] } else { $null }
            Stacks = @($inits.Stack)
        }
    }

    # A folder holding a tenv that writes down what it is asked and ends with the given exit code.
    function New-FakeTenv {
        param([int]$ExitCode = 0)
        $bin = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $bin | Out-Null
        $calls = Join-Path $bin 'calls.txt'
        Set-Content -Path (Join-Path $bin 'tenv') -Value "#!/usr/bin/env bash`necho `"`$*`" >> '$calls'`nexit $ExitCode`n"
        chmod +x (Join-Path $bin 'tenv')
        [pscustomobject]@{ Calls = $calls; Environment = @{ PATH = "$bin$([IO.Path]::PathSeparator)$env:PATH" } }
    }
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

Describe 'The engine, with the helpers stubbed' {

    It 'gives init only -reconfigure by default, so the lock file decides the provider versions' {
        $run = Invoke-StubbedEngine
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Init.InitArgs | Should -Be @('-reconfigure')
    }

    It 'runs the stacks in the order given' {
        $run = Invoke-StubbedEngine -Stacks '01-network', '02_app', '03-data'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Stacks | Should -Be @('01-network', '02_app', '03-data')
    }

    It 'destroys numbered stacks last first, whether the number ends in a hyphen or an underscore' {
        $run = Invoke-StubbedEngine -Stacks '01-network', '02_app', '03-data', '10-edge' `
            -EngineArgs '-RunTerraformPlan', 'false', '-RunTerraformPlanDestroy', 'true'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Stacks | Should -Be @('10-edge', '03-data', '02_app', '01-network')
    }

    It 'installs a full Terraform version with tenv itself (<_>)' -ForEach @('1.17.3', '1.18.0-beta1') {
        $tenv = New-FakeTenv
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformVersion', $_ -Environment $tenv.Environment
        $run.ExitCode | Should -Be 0 -Because $run.Output
        Get-Content $tenv.Calls | Should -Be @("tf install $_", "tf use $_")
    }

    It 'leaves <_> to the helper' -ForEach @('1.17', 'latest', 'latest-1') {
        $tenv = New-FakeTenv
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformVersion', $_ -Environment $tenv.Environment
        $run.ExitCode | Should -Be 0 -Because $run.Output
        Test-Path $tenv.Calls | Should -BeFalse
    }

    It 'stops when tenv cannot install the version' {
        $tenv = New-FakeTenv -ExitCode 3
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformVersion', '1.17.3' -Environment $tenv.Environment
        $run.ExitCode | Should -Be 1
        $run.Init | Should -BeNullOrEmpty
    }
}

Describe 'The scripts and the actions that call them' {

    It '<_> parses without syntax errors' -ForEach @('Import-LdoHelpers.ps1', 'policy/Invoke-LdoTerraformPolicy.ps1') {
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $RepoRoot $_), [ref]$null, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }

    # An input nobody passes on, or a parameter that is not there or gets nothing, is only seen when it is used.
    It '<Action> uses every input it declares, and passes <Script> every parameter it has and no other' -ForEach @(
        @{ Action = 'action.yaml'; Script = 'Invoke-LdoTerraform.ps1' }
        @{ Action = 'policy/action.yaml'; Script = 'policy/Invoke-LdoTerraformPolicy.ps1' }
    ) {
        $part = Get-ActionPart -Action $Action
        foreach ($name in $part.Inputs) {
            $part.Runs | Should -Match "inputs\.$name(?![\w-])"
        }
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $RepoRoot $Script), [ref]$null, [ref]$null)
        $parameters = $ast.ParamBlock.Parameters.Name.VariablePath.UserPath
        $passed = [regex]::Matches($part.Runs, '(?m)^          -(\w+)\s').ForEach{ $_.Groups[1].Value }
        foreach ($name in $passed) { $parameters | Should -Contain $name }
        # Signing in as a person is for running the script by hand.
        foreach ($name in $parameters -ne 'UseAzureUserLogin') { $passed | Should -Contain $name }
    }

    # An expression written into a script is run as script, whatever it holds.
    It '<_> puts no expression into the text of a script' -ForEach @('action.yaml', 'policy/action.yaml') {
        $part = Get-ActionPart -Action $_
        $part.Scripts.Count | Should -BeGreaterThan 0
        foreach ($script in $part.Scripts) { $script | Should -Not -Match '\$\{\{' }
    }

    # A misspelt variable is empty and says nothing, so the names in env: and in the script have to agree.
    It '<_> sets every variable its script reads, and reads every input it sets' -ForEach @('action.yaml', 'policy/action.yaml') {
        $part = Get-ActionPart -Action $_
        $read = [regex]::Matches($part.Scripts -join "`n", '\$env:(\w+)').ForEach{ $_.Groups[1].Value }
        $set = [regex]::Matches($part.Runs, '(?m)^        ([A-Z][A-Z0-9_]*): ').ForEach{ $_.Groups[1].Value }
        $read.Count | Should -BeGreaterThan 0
        foreach ($name in $read) { $set | Should -Contain $name }
        foreach ($name in $set -like 'LDO_IN_*') { $read | Should -Contain $name }
    }

    It 'action.yaml gives init only -reconfigure by default, as the engine does' {
        (Get-ActionPart -Action 'action.yaml').Text |
            Should -Match '(?m)^  terraform-init-extra-args-json:\r?\n(?:    .*\r?\n)*?    default: ''\["-reconfigure"\]''\r?$'
    }

    It '<_> pins every action it uses by commit' -ForEach @('action.yaml', 'policy/action.yaml', '.github/workflows/ci.yml') {
        $text = Get-Content -Raw (Join-Path $RepoRoot $_)
        $used = [regex]::Matches($text, '(?m)^\s*-?\s*uses:\s*(\S+)').ForEach{ $_.Groups[1].Value } | Where-Object { $_ -notmatch '^\./' }
        foreach ($action in $used) { $action | Should -Match '@[0-9a-f]{40}$' }
    }

    It 'asks azure/login for a kind of sign-in it has' {
        $types = [regex]::Matches((Get-ActionPart -Action 'action.yaml').Runs, '(?m)^\s*auth-type:\s*(\S+)').ForEach{ $_.Groups[1].Value }
        $types | Should -Not -BeNullOrEmpty
        foreach ($type in $types) { $type | Should -BeIn @('SERVICE_PRINCIPAL', 'IDENTITY') }
    }
}
