#Requires -Version 7.0

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if (-not $IsWindows) {
    throw 'These launcher tests require Windows PowerShell 5.1 and PowerShell 7 on Windows.'
}

$scriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\Invoke-FabricItemMigration.ps1'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$powerShell7 = Join-Path $PSHOME 'pwsh.exe'
$script:Passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)

    if (-not $Condition) { throw "FAIL: $Message" }
    $script:Passed++
    Write-Host "PASS: $Message"
}

function ConvertTo-ScriptLiteral {
    param([string]$Value)

    return "'" + $Value.Replace("'", "''") + "'"
}

function Invoke-TestShell {
    param([string]$Executable, [string]$Command, [int]$ExpectedExitCode = 0)

    $Command = '$ErrorActionPreference = ''Stop''; ' + $Command
    $runnerPath = Join-Path $testRoot ([guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($runnerPath, $Command, [Text.UTF8Encoding]::new($true))
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = [Diagnostics.ProcessStartInfo]@{
        FileName = $Executable
        UseShellExecute = $false
        CreateNoWindow = $true
        RedirectStandardOutput = $true
        RedirectStandardError = $true
    }
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text', '-File', $runnerPath)) {
        $process.StartInfo.ArgumentList.Add($argument)
    }
    if ($Executable -eq $windowsPowerShell) {
        # A raw process launch must not load PowerShell 7's modules into Windows PowerShell.
        $process.StartInfo.Environment['PSModulePath'] = Join-Path (Split-Path -Parent $Executable) 'Modules'
    }
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $text = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
        $exitCode = $process.ExitCode
    }
    finally {
        $process.Dispose()
        Remove-Item -LiteralPath $runnerPath -Force -WhatIf:$false -Confirm:$false
    }
    if ($exitCode -ne $ExpectedExitCode) {
        throw "Expected exit code $ExpectedExitCode, got ${exitCode}:`n$text"
    }
    return $text
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
Assert-True ($parseErrors.Count -eq 0) 'The script parses in PowerShell 7.'

$bootstrap = $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.IfStatementAst] -and
    $_.Clauses[0].Item1.Extent.Text -eq '$PSVersionTable.PSVersion.Major -lt 7'
} | Select-Object -First 1
Assert-True ($null -ne $bootstrap) 'The script includes an automatic PowerShell 7 handoff.'

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("Fabric launcher tests '" + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
$originalFabExe = $env:FAB_EXE
$originalOutput = $env:FABRIC_LAUNCHER_TEST_OUTPUT
$originalExitCode = $env:FABRIC_LAUNCHER_TEST_EXIT_CODE
$originalTemp = $env:TEMP
$originalTmp = $env:TMP

try {
    $fixturePath = Join-Path $testRoot 'Migration launcher [test].ps1'
    $resultPath = Join-Path $testRoot 'forwarded.clixml'
    $parameterDirectory = Join-Path $testRoot 'parameters'
    [void][IO.Directory]::CreateDirectory($parameterDirectory)
    $env:TEMP = $parameterDirectory
    $env:TMP = $parameterDirectory
    $env:FABRIC_LAUNCHER_TEST_OUTPUT = $resultPath
    $env:FABRIC_LAUNCHER_TEST_EXIT_CODE = '0'

    $probe = @'

$state = @{
    Version = $PSVersionTable.PSVersion.Major
    Parameters = @{} + $PSBoundParameters
    Phase = $Phase
    MaxRetry = $MaxRetry
    WorkingDirectory = $PWD.Path
    FabExe = $env:FAB_EXE
    ConfirmPreference = [string]$ConfirmPreference
    WouldProcess = $PSCmdlet.ShouldProcess('test fixture', 'write')
}
$state | Export-Clixml -LiteralPath $env:FABRIC_LAUNCHER_TEST_OUTPUT -WhatIf:$false -Confirm:$false
exit ([int]$env:FABRIC_LAUNCHER_TEST_EXIT_CODE)
'@
    $prefix = $ast.Extent.Text.Substring(0, $bootstrap.Extent.EndOffset)
    [IO.File]::WriteAllText($fixturePath, $prefix + $probe, [Text.UTF8Encoding]::new($true))

    $parseCommand = @'
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile(SCRIPT_PATH, [ref]$tokens, [ref]$errors)
if ($errors.Count) { $errors | ForEach-Object { Write-Error $_.Message }; exit 1 }
'@
    [void](Invoke-TestShell $windowsPowerShell ($parseCommand.Replace('SCRIPT_PATH', (ConvertTo-ScriptLiteral $scriptPath))))
    Assert-True $true 'The complete script parses in Windows PowerShell 5.1.'

    $env:FAB_EXE = Join-Path $testRoot 'inherited fab.exe'
    $specialName = 'O''Brien "quoted" $literal ; ' + [char]0x4E2D + ' [item]'
    $workingDirectory = ConvertTo-ScriptLiteral $testRoot
    $fixtureLiteral = ConvertTo-ScriptLiteral $fixturePath
    $specialLiteral = ConvertTo-ScriptLiteral $specialName
    $invocation = @"
Set-Location -LiteralPath $workingDirectory
& $fixtureLiteral -Phase Preflight -ConfigPath '.\config [test].json' -ItemType @('Notebook', 'SparkJobDefinition') -ItemName @($specialLiteral, 'comma,value') -Recurse -NoRemapReferences:`$false -MaxRetry 5 -WhatIf -Confirm:`$false
exit `$LASTEXITCODE
"@
    $output = Invoke-TestShell $windowsPowerShell $invocation
    if (-not (Test-Path -LiteralPath $resultPath)) {
        throw "The child did not write its probe result. Output:`n$output"
    }
    $state = Import-Clixml -LiteralPath $resultPath
    Assert-True ($state.Version -ge 7) 'Direct Windows PowerShell invocation executes the body in PowerShell 7.'
    Assert-True ($state.WorkingDirectory -eq $testRoot) 'The working directory survives paths containing spaces and apostrophes.'
    Assert-True ($state.FabExe -eq $env:FAB_EXE) 'Environment variables are inherited.'
    Assert-True (($state.Parameters.ItemType -join '|') -eq 'Notebook|SparkJobDefinition') 'Array parameters remain separate values.'
    Assert-True ($state.Parameters.ItemName[0] -ceq $specialName) 'Quotes, Unicode and PowerShell metacharacters survive unchanged.'
    Assert-True ($state.Parameters.ItemName[1] -eq 'comma,value') 'Commas inside a string are not split.'
    Assert-True ($state.Parameters.ConfigPath -eq '.\config [test].json') 'Relative configuration paths are preserved.'
    Assert-True ($state.Parameters.Recurse.IsPresent) 'True switch parameters are preserved.'
    Assert-True (-not $state.Parameters.NoRemapReferences.IsPresent) 'Explicit false switch parameters are preserved.'
    Assert-True ($state.MaxRetry -eq 5) 'Numeric parameters are preserved.'
    Assert-True (-not $state.WouldProcess) 'WhatIf remains effective in the child process.'
    Assert-True (@(Get-ChildItem -LiteralPath $parameterDirectory -Force).Count -eq 0) 'Temporary parameters are removed after a successful launch.'

    [void](Invoke-TestShell $windowsPowerShell "& $fixtureLiteral -WhatIf:`$false -NoRemapReferences; exit `$LASTEXITCODE")
    $state = Import-Clixml -LiteralPath $resultPath
    Assert-True ($state.WouldProcess -and $state.Parameters.NoRemapReferences.IsPresent) 'Explicit WhatIf false and another true switch remain distinct.'

    [void](Invoke-TestShell $windowsPowerShell "`$WhatIfPreference = `$true; `$ConfirmPreference = 'Low'; & $fixtureLiteral; exit `$LASTEXITCODE")
    $state = Import-Clixml -LiteralPath $resultPath
    Assert-True (-not $state.WouldProcess -and -not $state.Parameters.ContainsKey('WhatIf')) 'An inherited WhatIf preference is preserved without adding a parameter.'
    Assert-True ($state.ConfirmPreference -eq 'Low') 'The inherited confirmation preference is preserved.'

    [void](Invoke-TestShell $windowsPowerShell "& $fixtureLiteral Preflight '.\config.json'; exit `$LASTEXITCODE")
    $state = Import-Clixml -LiteralPath $resultPath
    Assert-True ($state.Phase -eq 'Preflight' -and $state.Parameters.ConfigPath -eq '.\config.json') 'Positional arguments retain their parameter bindings.'

    [void](Invoke-TestShell $windowsPowerShell "& $fixtureLiteral -ItemName (1..2000 | ForEach-Object { 'Long migration item name ' + `$_ }); exit `$LASTEXITCODE")
    $state = Import-Clixml -LiteralPath $resultPath
    Assert-True ($state.Parameters.ItemName.Count -eq 2000 -and $state.Parameters.ItemName[1999] -eq 'Long migration item name 2000') 'Large selections are not constrained by the native command-line length limit.'

    [void](Invoke-TestShell $windowsPowerShell "& $fixtureLiteral; exit `$LASTEXITCODE")
    $state = Import-Clixml -LiteralPath $resultPath
    Assert-True ($state.Phase -eq 'All' -and $state.MaxRetry -eq 3 -and $state.Parameters.Count -eq 0) 'Omitted parameters retain their existing defaults.'

    foreach ($expectedExitCode in @(1, 2)) {
        $env:FABRIC_LAUNCHER_TEST_EXIT_CODE = [string]$expectedExitCode
        [void](Invoke-TestShell $windowsPowerShell "& $fixtureLiteral; exit `$LASTEXITCODE" $expectedExitCode)
        Assert-True $true "Child exit code $expectedExitCode is returned to the caller."
        Assert-True (@(Get-ChildItem -LiteralPath $parameterDirectory -Force).Count -eq 0) "Temporary parameters are removed after exit code $expectedExitCode."
    }
    $env:FABRIC_LAUNCHER_TEST_EXIT_CODE = '0'

    $brokenFixture = Join-Path $testRoot 'Failed launcher.ps1'
    $failedStart = @'
function Start-Process {
    [CmdletBinding()]
    param(
        [string]$FilePath, [string[]]$ArgumentList, [string]$WorkingDirectory,
        [switch]$NoNewWindow, [switch]$Wait, [switch]$PassThru
    )
    throw 'Simulated child startup failure.'
}

'@
    $brokenPrefix = $prefix.Insert($bootstrap.Extent.StartOffset, $failedStart)
    [IO.File]::WriteAllText($brokenFixture, $brokenPrefix + $probe, [Text.UTF8Encoding]::new($true))
    $output = Invoke-TestShell $windowsPowerShell ('& ' + (ConvertTo-ScriptLiteral $brokenFixture)) 1
    Assert-True ($output.Contains('Simulated child startup failure.')) 'Child startup failures are surfaced.'
    Assert-True (@(Get-ChildItem -LiteralPath $parameterDirectory -Force).Count -eq 0) 'Temporary parameters are removed when child startup fails.'

    [void](Invoke-TestShell $powerShell7 "& $fixtureLiteral -Phase Preflight; exit `$LASTEXITCODE")
    $state = Import-Clixml -LiteralPath $resultPath
    Assert-True ($state.Version -ge 7 -and $state.Phase -eq 'Preflight') 'PowerShell 7 can still invoke the script directly.'

    $stubCli = Join-Path $testRoot 'fab.cmd'
    [IO.File]::WriteAllText($stubCli, "@echo off`r`nif `"%~1`"==`"--version`" (`r`n echo fab version 1.7.0 launcher-test`r`n exit /b 0`r`n)`r`necho Unexpected Fabric command: %*`r`nexit /b 91`r`n")
    $env:FAB_EXE = $stubCli
    $scriptLiteral = ConvertTo-ScriptLiteral $scriptPath
    foreach ($shell in @($windowsPowerShell, $powerShell7)) {
        $output = Invoke-TestShell $shell "& $scriptLiteral -Phase Preflight -SourceWorkspace 'Source' -TargetWorkspace 'Target' -AuthMode Current -ItemType @('Notebook','SparkJobDefinition') -WhatIf; exit `$LASTEXITCODE"
        Assert-True ($output.Contains('Preflight checks passed. Nothing was changed.')) "Real preflight succeeds under $([IO.Path]::GetFileName($shell)) without Python or sign-in."
        Assert-True ($output.Contains('Notebook, SparkJobDefinition')) 'Real preflight receives both item types.'
        Assert-True ($output -notmatch '#< CLIXML|<Objs Version=') 'Console output remains human-readable when redirected.'
    }

    $output = Invoke-TestShell $windowsPowerShell "& $scriptLiteral -Phase Preflight; exit `$LASTEXITCODE" 1
    Assert-True ($output.Contains('Missing required settings') -and $output.Contains('-ConfigPath')) 'Omitted settings produce configuration guidance instead of choosing a tenant silently.'

    $oldCli = Join-Path $testRoot 'old-fab.cmd'
    [IO.File]::WriteAllText($oldCli, "@echo off`r`necho fab version 0.1.10`r`nexit /b 0`r`n")
    $env:FAB_EXE = $oldCli
    $output = Invoke-TestShell $windowsPowerShell "& $scriptLiteral -Phase Preflight -SourceWorkspace Source -TargetWorkspace Target -AuthMode Current; exit `$LASTEXITCODE" 1
    Assert-True ($output.Contains('1.7.0') -and $output.Contains('0.1.10')) 'An incompatible CLI is rejected before sign-in.'
    $env:FAB_EXE = $stubCli

    $restoreFixture = Join-Path $testRoot 'Environment restoration.ps1'
    $simulatedMigration = @'
function Invoke-Migration {
    param([hashtable]$BoundParameters, [string]$Stage)
    $env:HOME = Join-Path $PSScriptRoot 'isolated-home'
    $env:USERPROFILE = $env:HOME
    $env:FAB_CONFIG_DIR = $env:HOME
    if ($Stage -eq 'Export') { throw 'Simulated migration failure.' }
    return 0
}

'@
    $mainEntry = $ast.EndBlock.Statements[-1]
    $restoreScript = $ast.Extent.Text.Insert($mainEntry.Extent.StartOffset, $simulatedMigration)
    [IO.File]::WriteAllText($restoreFixture, $restoreScript, [Text.UTF8Encoding]::new($true))
    foreach ($stage in @('Preflight', 'Export')) {
        $exitCode = if ($stage -eq 'Export') { 1 } else { 0 }
        $restoreCommand = @"
`$homeBefore = `$env:HOME
`$profileBefore = `$env:USERPROFILE
`$configBefore = `$env:FAB_CONFIG_DIR
& $(ConvertTo-ScriptLiteral $restoreFixture) -Phase $stage
`$result = `$LASTEXITCODE
if (`$env:HOME -ne `$homeBefore -or `$env:USERPROFILE -ne `$profileBefore -or `$env:FAB_CONFIG_DIR -ne `$configBefore) {
    throw 'The caller environment was not restored.'
}
exit `$result
"@
        [void](Invoke-TestShell $powerShell7 $restoreCommand $exitCode)
        Assert-True $true "The caller's home and token-store environment is restored after exit code $exitCode."
    }

    . $scriptPath
    & {
        $script:RepoRoot = $testRoot
        try {
            $localCli = Join-Path $testRoot '.tools\fabric-cli\Scripts\fab.exe'
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $localCli))
            [IO.File]::WriteAllText($localCli, '')
            $env:FAB_EXE = $null
            Assert-True ((Resolve-FabricCli) -eq $localCli) 'The project-local CLI is selected without environment activation.'
            $env:FAB_EXE = $stubCli
            Assert-True ((Resolve-FabricCli) -eq $stubCli) 'An explicit CLI override still takes precedence.'
        }
        finally {
            $script:RepoRoot = Split-Path -Parent (Split-Path -Parent $scriptPath)
            $env:FAB_EXE = $stubCli
        }
    }

    & {
        function Invoke-FabricBrowserLogin {
            param([string]$TenantId)
            return @{ Succeeded = $true; ExitCode = 0; Output = ''; Skipped = $false }
        }
        function Invoke-FabCommand {
            param([string[]]$Arguments, [int]$MaxRetry, [switch]$Quiet)
            return @{ Succeeded = $true; ExitCode = 0; Output = '' }
        }
        function Get-FabricSignedInAccount { return 'user@example.test' }
        $homeBefore = $env:HOME
        $profileBefore = $env:USERPROFILE
        $configBefore = $env:FAB_CONFIG_DIR
        try {
            Connect-FabricTenant -TenantKey source -Mode Interactive -TokenStoreRoot $testRoot 6>$null
            $sourceHome = Join-Path $testRoot 'source'
            Assert-True ($env:USERPROFILE -eq $sourceHome -and $env:HOME -eq $sourceHome) 'Source sign-in uses an isolated process home.'
            Connect-FabricTenant -TenantKey target -Mode Interactive -TokenStoreRoot $testRoot 6>$null
            $targetHome = Join-Path $testRoot 'target'
            Assert-True ($env:USERPROFILE -eq $targetHome -and $env:HOME -eq $targetHome) 'Target sign-in uses a different isolated process home.'
            Connect-FabricTenant -TenantKey source -Mode Current -TokenStoreRoot $testRoot 6>$null
            Assert-True ($env:USERPROFILE -eq $profileBefore -and $env:HOME -eq $homeBefore) 'Current auth mode reuses the original user session.'
        }
        finally {
            $env:HOME = $homeBefore
            $env:USERPROFILE = $profileBefore
            $env:FAB_CONFIG_DIR = $configBefore
        }
    }

    $settings = Get-MigrationSettings -BoundParameters @{}
    Assert-True $settings.RemapReferences 'Reference remapping is still enabled by default.'
    $configPath = Join-Path $testRoot 'settings.json'
    [IO.File]::WriteAllText($configPath, '{"behavior":{"remapReferences":false}}')
    $settings = Get-MigrationSettings -BoundParameters @{} -Path $configPath
    Assert-True (-not $settings.RemapReferences) 'An explicit false reference-remapping setting is retained.'
    Assert-True ((Get-TargetFolderPath -Settings $settings) -eq '') 'Null folder settings still resolve to the workspace root.'
    $settings.TargetFolder = 'Target'
    $settings.SourceFolder = 'Source'
    $settings.PreserveFolderStructure = $true
    Assert-True ((Get-TargetFolderPath -SourceFolderPath 'Source/Child' -Settings $settings) -eq 'Target/Child') 'Folder preservation retains the original relative-path behavior.'
    Assert-True ((ConvertTo-SafePathSegment -Value 'A/B\C') -eq 'A_B_C') 'Invalid filename characters are still replaced.'
    $settings.SourceWorkspace = 'x' * 160
    Assert-True ((Get-RunFolderName -Settings $settings).Length -le 120) 'Run folder names remain capped at 120 characters.'

    $records = @(
        [pscustomobject]@{
            displayName = 'Null message'
            type = 'Notebook'
            exportStatus = 'Succeeded'
            importStatus = 'Succeeded'
            exportMessage = $null
            importMessage = "Imported`nwith details"
            remediation = $null
        }
        [pscustomobject]@{
            displayName = 'Empty message'
            type = 'Notebook'
            exportStatus = 'Succeeded'
            importStatus = 'Blocked'
            exportMessage = ''
            importMessage = 'Must not replace an empty export message'
            remediation = "Check`tsource"
        }
    )
    $reportExitCode = Write-MigrationReport -RunPath $testRoot -Records $records 6>$null
    $rows = Import-Csv -LiteralPath (Join-Path $testRoot 'report.csv')
    Assert-True ($reportExitCode -eq 2) 'Blocked records still produce the item-failure exit code.'
    Assert-True ($rows[0].Message -eq 'Imported with details') 'A null export message falls back to the import message.'
    Assert-True ($rows[1].Message -eq '') 'An empty export message is not treated as null.'
    Assert-True ($rows[0].Remediation -eq '' -and $rows[1].Remediation -eq 'Check source') 'Report remediation retains null and whitespace handling.'
    $records[1].importStatus = 'Succeeded'
    $reportExitCode = Write-MigrationReport -RunPath $testRoot -Records $records 6>$null
    Assert-True ($reportExitCode -eq 0) 'Successful records still produce exit code zero.'

    & {
        function Get-Command {
            [CmdletBinding()]
            param([string]$Name, [string]$CommandType)
        }
        function Test-Path {
            [CmdletBinding()]
            param([string]$LiteralPath, [string]$PathType)
            return $false
        }
        $message = ''
        try { Resolve-PowerShell7 | Out-Null }
        catch { $message = $_.Exception.Message }
        Assert-True ($message -like '*PowerShell 7*winget install*') 'A missing PowerShell 7 installation produces an actionable error.'
    }

    Write-Host "`n$script:Passed checks passed. No Fabric sign-in or migration was performed."
}
finally {
    $env:FAB_EXE = $originalFabExe
    $env:FABRIC_LAUNCHER_TEST_OUTPUT = $originalOutput
    $env:FABRIC_LAUNCHER_TEST_EXIT_CODE = $originalExitCode
    $env:TEMP = $originalTemp
    $env:TMP = $originalTmp
    Remove-Item -LiteralPath $testRoot -Recurse -Force -WhatIf:$false -Confirm:$false
}
