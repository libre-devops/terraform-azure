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
    # no cloud is called and Terraform never starts. Returns the exit code, what init was given,
    # the stacks in the order they were run and what each plan was given. -Files names files to
    # put under the stacks folder first, and <work> in an argument stands for the folder above it.
    function Invoke-StubbedEngine {
        param([string[]]$EngineArgs = @(), [hashtable]$Environment = @{}, [string[]]$Stacks = @('one'), [string[]]$Files = @())

        $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        foreach ($stack in $Stacks) { New-Item -ItemType Directory -Path (Join-Path $work "stacks/$stack") -Force | Out-Null }
        foreach ($file in $Files) { New-Item -ItemType File -Path (Join-Path $work "stacks/$file") -Force | Out-Null }
        $EngineArgs = @($EngineArgs | ForEach-Object { $_.Replace('<work>', ($work -replace '\\', '/')) })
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
function Write-PlanRecord {
    param($Kind, $CodePath, $PlanArgs, $VarFile, $Given)
    [pscustomobject]@{
        Kind = $Kind; Stack = (Split-Path $CodePath -Leaf); PlanArgs = @($PlanArgs); VarFile = @($VarFile); Given = @($Given.Keys | Sort-Object)
    } | ConvertTo-Json -Compress | Add-Content -Path $env:LDO_TEST_PLAN_RECORD
}
function Invoke-LdoTerraformPlan {
    param($CodePath, $PlanFile, [string[]]$PlanArgs, [string[]]$VarFile)
    Write-PlanRecord 'plan' $CodePath $PlanArgs $VarFile $PSBoundParameters
}
function Invoke-LdoTerraformPlanDestroy {
    param($CodePath, $PlanFile, [string[]]$PlanArgs, [string[]]$VarFile)
    Write-PlanRecord 'destroy' $CodePath $PlanArgs $VarFile $PSBoundParameters
}
'@
        Set-Content -Path (Join-Path $work 'Import-LdoHelpers.ps1') -Value (@($quiet) + $stub)

        $record = Join-Path $work 'init.json'
        $planRecord = Join-Path $work 'plan.json'
        $saved = @{}
        foreach ($name in @($Environment.Keys) + 'LDO_TEST_INIT_RECORD' + 'LDO_TEST_PLAN_RECORD') { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
        try {
            foreach ($name in $Environment.Keys) { [Environment]::SetEnvironmentVariable($name, $Environment[$name]) }
            $env:LDO_TEST_INIT_RECORD = $record
            $env:LDO_TEST_PLAN_RECORD = $planRecord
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
            Plans = if (Test-Path $planRecord) { @(Get-Content $planRecord | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() }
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

    It 'plans as before when no variable file is given' {
        $run = Invoke-StubbedEngine -Stacks '01-network', '02-app'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Plans.Kind | Should -Be @('plan', 'plan')
        foreach ($plan in $run.Plans) { $plan.Given | Should -Be @('CodePath', 'PlanFile') }
        $extra = Invoke-StubbedEngine -EngineArgs '-TerraformPlanExtraArgsJson', '["-refresh=false"]'
        $extra.Plans[0].PlanArgs | Should -Be @('-refresh=false')
        $extra.Plans[0].Given | Should -Be @('CodePath', 'PlanArgs', 'PlanFile')
    }

    It 'gives each stack the variable files it has, in the order given, and says which it has not' {
        $run = Invoke-StubbedEngine -Stacks '01-network', '02-app' `
            -Files '01-network/common.tfvars', '02-app/common.tfvars', '02-app/env/dev.tfvars', 'shared.tfvars' `
            -EngineArgs '-LogLevel', 'INFO', '-TerraformVarFilesJson', '["common.tfvars","<work>/stacks/shared.tfvars","env/dev.tfvars"]'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Plans.Stack | Should -Be @('01-network', '02-app')
        $run.Plans[0].VarFile | Should -HaveCount 2
        $run.Plans[0].VarFile[0] | Should -Be 'common.tfvars'
        $run.Plans[0].VarFile[1] | Should -BeLike '*stacks/shared.tfvars'
        $run.Plans[1].VarFile | Should -HaveCount 3
        $run.Plans[1].VarFile[2] | Should -Be 'env/dev.tfvars'
    }

    It 'gives a destroy plan the same files, so it has the values the plan had' {
        $run = Invoke-StubbedEngine -Files 'one/dev.tfvars' `
            -EngineArgs '-RunTerraformPlan', 'false', '-RunTerraformPlanDestroy', 'true', '-TerraformVarFilesJson', '["dev.tfvars"]'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Plans.Kind | Should -Be @('destroy')
        $run.Plans[0].VarFile | Should -Be @('dev.tfvars')
    }

    It 'stops before any stack is touched when a variable file is nowhere (<Files>)' -ForEach @(
        @{ Files = '["dev.tfvars"]'; Message = "*Variable file 'dev.tfvars' was not found*" }
        @{ Files = '["common.tfvars","<work>/stacks/missing.tfvars"]'; Message = '*missing.tfvars*was not found*' }
        @{ Files = '["one"]'; Message = "*Variable file 'one' was not found*" }
    ) {
        $run = Invoke-StubbedEngine -Stacks 'one', 'two' -Files 'one/common.tfvars', 'two/one/keep' -EngineArgs '-TerraformVarFilesJson', $Files
        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike $Message
        $run.Init | Should -BeNullOrEmpty
        $run.Plans | Should -BeNullOrEmpty
    }

    It 'takes only a list of file names for the variable files (<_>)' -ForEach @('[""]', '[1]', '[["a.tfvars"]]', '{"a":"b"}', 'dev.tfvars') {
        $run = Invoke-StubbedEngine -Files 'one/a.tfvars' -EngineArgs '-TerraformVarFilesJson', $_
        $run.ExitCode | Should -Be 1
        $run.Plans | Should -BeNullOrEmpty
    }

    It 'does not look for variable files on a run that plans nothing' {
        $run = Invoke-StubbedEngine -EngineArgs '-RunTerraformPlan', 'false', '-TerraformVarFilesJson', '["nowhere.tfvars"]'
        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Plans | Should -BeNullOrEmpty
    }

    It 'stops when tenv cannot install the version' {
        $tenv = New-FakeTenv -ExitCode 3
        $run = Invoke-StubbedEngine -EngineArgs '-TerraformVersion', '1.17.3' -Environment $tenv.Environment
        $run.ExitCode | Should -Be 1
        $run.Init | Should -BeNullOrEmpty
    }
}

Describe 'Loading the helper module' {

    BeforeAll {
        # Dot-sources the loader in a new process where the Gallery and the module commands are stand-ins.
        # Install-Module fails as often as -GalleryFailures says, and Get-Module finds a copy when
        # -Installed is given. Returns what was imported, how often the Gallery was asked, and the error.
        function Invoke-StubbedLoader {
            param([int]$GalleryFailures = 0, [string]$Installed, [string]$HelpersPath)

            $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            Copy-Item (Join-Path $RepoRoot 'Import-LdoHelpers.ps1') $work
            $script = @"
`$script:asked = 0
function Install-Module { `$script:asked++; if (`$script:asked -le $GalleryFailures) { throw 'Unable to resolve package source' } }
function Start-Sleep { }
function Write-Host { }
function Get-Module { if ('$Installed') { [pscustomobject]@{ Version = [version]'3.10.0'; Path = '$Installed' } } }
function Import-Module { param(`$Name) "IMPORTED=`$Name" }
try { . '$work/Import-LdoHelpers.ps1' } catch { "ERROR=`$(`$_.Exception.Message)" }
"ASKED=`$script:asked"
"@
            $saved = $env:LDO_HELPERS_PATH
            try {
                $env:LDO_HELPERS_PATH = $HelpersPath
                Set-Content -Path (Join-Path $work 'run.ps1') -Value $script
                $lines = & pwsh -NoLogo -NoProfile -File (Join-Path $work 'run.ps1')
            }
            finally {
                $env:LDO_HELPERS_PATH = $saved
            }
            [pscustomobject]@{
                Imported = ($lines | Where-Object { $_ -like 'IMPORTED=*' }) -replace '^IMPORTED='
                Asked = [int](($lines | Where-Object { $_ -like 'ASKED=*' }) -replace '^ASKED=')
                Error = ($lines | Where-Object { $_ -like 'ERROR=*' }) -replace '^ERROR='
            }
        }
    }

    It 'takes the module from the Gallery when it answers' {
        $run = Invoke-StubbedLoader
        $run.Imported | Should -Be 'LibreDevOpsHelpers'
        $run.Asked | Should -Be 1
        $run.Error | Should -BeNullOrEmpty
    }

    It 'asks the Gallery again when it fails once' {
        $run = Invoke-StubbedLoader -GalleryFailures 1
        $run.Imported | Should -Be 'LibreDevOpsHelpers'
        $run.Asked | Should -Be 2
    }

    # The case that leaves a stack up: the apply had installed the module, and the destroy of the
    # same job could not reach the Gallery.
    It 'uses the copy an earlier step installed when the Gallery cannot be reached' {
        $installed = Join-Path $TestDrive 'installed.psd1'
        Set-Content -Path $installed -Value '@{}'
        $run = Invoke-StubbedLoader -GalleryFailures 3 -Installed $installed
        $run.Imported | Should -Be $installed
        $run.Asked | Should -Be 3
        $run.Error | Should -BeNullOrEmpty
    }

    It 'takes LDO_HELPERS_PATH before an installed copy' {
        $installed = Join-Path $TestDrive 'installed.psd1'
        $given = Join-Path $TestDrive 'given.psd1'
        Set-Content -Path $installed, $given -Value '@{}'
        $run = Invoke-StubbedLoader -GalleryFailures 3 -Installed $installed -HelpersPath $given
        $run.Imported | Should -Be $given
    }

    It 'fails when there is no Gallery and no copy' {
        $run = Invoke-StubbedLoader -GalleryFailures 3
        $run.Imported | Should -BeNullOrEmpty
        $run.Error | Should -Be 'Could not install or locate LibreDevOpsHelpers.'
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
