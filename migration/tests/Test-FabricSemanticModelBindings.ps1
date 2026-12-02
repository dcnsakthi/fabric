#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Exercises semantic model promotion mappings and binding without connecting to Fabric.
.EXAMPLE
    pwsh -NoProfile -File .\tests\Test-FabricSemanticModelBindings.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\Invoke-FabricItemMigration.ps1')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('fabric-binding-test-' + [guid]::NewGuid().ToString('N'))
$script:Passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:Passed++
    Write-Host "PASS: $Message"
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern, [string]$Message)
    $detail = ''
    try { & $Action | Out-Null } catch { $detail = $_.Exception.Message }
    Assert-True ($detail -like $Pattern) "$Message [$detail]"
}

try {
    [void][IO.Directory]::CreateDirectory($testRoot)
    $script:ApiArguments = @()
    function Invoke-FabCommand {
        param([string[]]$Arguments, [int]$MaxRetry)
        $script:ApiArguments = $Arguments
        return @{ Succeeded = $true; Output = '{"status_code":200,"text":"(Empty)"}' }
    }
    Invoke-FabApi -Endpoint 'test/bindConnection' -Method post -Body @{ connectionBinding = @{ connectivityType = 'Automatic' } }
    Assert-True ($script:ApiArguments -contains 'x-ms-fabric-skill=semantic-model-authoring') 'Fabric API requests carry the skill header.'
    $bodyIndex = [array]::IndexOf($script:ApiArguments, '-i')
    Assert-True (($script:ApiArguments[$bodyIndex + 1] | ConvertFrom-Json).connectionBinding.connectivityType -eq 'Automatic') 'JSON binding bodies are forwarded and empty success responses are accepted.'

    $settings = Get-MigrationSettings -BoundParameters @{} -Path (Join-Path $PSScriptRoot '..\config\migration.sample.json')
    Assert-True ($settings.ReferenceMap.Count -eq 0) 'Reference map comments are not treated as replacements.'
    Test-SemanticModelBindingConfiguration -Settings $settings -Records @()
    Assert-True (-not $settings.RequireSemanticModelBindings) 'Existing configurations retain opt-in binding behavior.'

    $hops = @('dev-to-sit', 'sit-to-uat', 'uat-to-prod')
    foreach ($hop in $hops) {
        $config = Get-MigrationSettings -BoundParameters @{} -Path (Join-Path $PSScriptRoot "..\config\promotions\$hop.sample.json")
        Assert-True ($config.RequireSemanticModelBindings -and $config.ItemType.Count -eq 2) "$hop selects semantic models/reports with mandatory bindings."
        Assert-Throws { Test-SemanticModelBindingConfiguration -Settings $config -Records @(
                [pscustomobject]@{ type = 'SemanticModel'; displayName = 'Sales'; exportStatus = 'Succeeded' }
            ) } '*No semanticModelBindings*' "$hop refuses unconfigured model import."
    }

    $sourceId = '11111111-1111-1111-1111-111111111111'
    $targetId = '22222222-2222-2222-2222-222222222222'
    $source = Join-Path $testRoot 'source'
    [void][IO.Directory]::CreateDirectory($source)
    [IO.File]::WriteAllText((Join-Path $source 'definition.json'), "{`"expression`":`"dev.datawarehouse.fabric.microsoft.com;$sourceId`"}")
    [IO.File]::WriteAllBytes((Join-Path $source 'image.bin'), [byte[]](0..255))
    $destination = Join-Path $testRoot 'mapped'
    $map = @{ 'dev.datawarehouse.fabric.microsoft.com' = 'sit.datawarehouse.fabric.microsoft.com'; $sourceId = $targetId }
    $applied = New-RemappedDefinition -SourcePath $source -DestinationPath $destination -Map $map
    Assert-True ($applied.Count -eq 2 -and [IO.File]::ReadAllText((Join-Path $destination 'definition.json')).Contains("sit.datawarehouse.fabric.microsoft.com;$targetId")) 'SQL hostnames and catalog IDs are both remapped.'
    Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $destination 'image.bin'))) -eq [Convert]::ToBase64String([byte[]](0..255))) 'Reference remapping preserves binary definition parts.'

    $binding = [pscustomobject]@{
        modelName = 'Sales'; connectionId = $targetId; connectivityType = 'ShareableCloud'
        connectionDetails = [pscustomobject]@{ type = 'SQL'; path = "sit.host;$targetId" }
    }
    $model = [pscustomobject]@{ type = 'SemanticModel'; displayName = 'Sales'; exportStatus = 'Succeeded' }
    $settings.SemanticModelBindings = @($binding)
    $settings.RequireSemanticModelBindings = $true
    Test-SemanticModelBindingConfiguration -Settings $settings -Records @($model)
    Assert-True $true 'A complete explicit binding passes configuration validation.'
    $settings.SemanticModelBindings = @($binding, $binding)
    Assert-Throws { Test-SemanticModelBindingConfiguration -Settings $settings -Records @($model) } '*Duplicate data source*' 'Duplicate bindings are rejected.'
    $settings.SemanticModelBindings = @($binding)
    Assert-Throws { Test-SemanticModelBindingConfiguration -Settings $settings -Records @($model, $model) } '*Multiple semantic models*' 'Ambiguous model names are rejected.'

    $script:Requests = [Collections.Generic.List[object]]::new()
    $script:References = @([pscustomobject]@{
        id = $targetId; connectivityType = 'ShareableCloud'; connectionDetails = $binding.connectionDetails
    })
    $script:Connections = $script:References
    $script:ReadCount = 0
    $script:FailVerification = $false
    function Invoke-FabApiCollection {
        param([string]$Endpoint)
        if ($Endpoint -eq 'connections') { return $script:Connections }
        $script:ReadCount++
        if ($script:FailVerification -and $script:ReadCount -gt 1) {
            return @([pscustomobject]@{ connectivityType = 'None'; connectionDetails = $binding.connectionDetails })
        }
        return $script:References
    }
    function Invoke-FabApi {
        param([string]$Endpoint, [string]$Method, [hashtable]$Body, [int]$MaxRetry)
        $script:Requests.Add(@{ endpoint = $Endpoint; method = $Method; body = $Body })
    }

    Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($binding)
    Assert-True ($script:Requests.Count -eq 1 -and $script:Requests[0].body.connectionBinding.id -eq $targetId -and $script:ReadCount -eq 2) 'Cloud binding sends one POST and re-lists model connections for verification.'
    $script:Requests.Clear()
    Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($binding) -WhatIf
    Assert-True ($script:Requests.Count -eq 0) 'WhatIf never sends a binding request.'
    $badBinding = [pscustomobject]@{
        modelName = 'Sales'; connectionId = $targetId; connectivityType = 'ShareableCloud'
        connectionDetails = [pscustomobject]@{ type = 'SQL'; path = 'dev.host;old-catalog' }
    }
    Assert-Throws { Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($badBinding) } '*Fix referenceMap*' 'A stale dev data source is rejected before binding.'
    Assert-True ($script:Requests.Count -eq 0) 'A rejected mapping performs no writes.'
    $script:Connections = @()
    Assert-Throws { Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($binding) } '*inaccessible or does not match*' 'An inaccessible target connection is rejected.'
    $script:Connections = $script:References
    $script:ReadCount = 0
    $script:FailVerification = $true
    Assert-Throws { Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($binding) } '*verification failed*' 'A success response without the expected persisted binding is rejected.'
    $script:FailVerification = $false
    $script:Requests.Clear()
    $automatic = [pscustomobject]@{ modelName = 'Sales'; connectivityType = 'Automatic'; connectionDetails = $binding.connectionDetails }
    $script:References = @([pscustomobject]@{ connectivityType = 'Automatic'; connectionDetails = $binding.connectionDetails })
    Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($automatic)
    Assert-True (-not $script:Requests[0].body.connectionBinding.ContainsKey('id')) 'Automatic SSO binding omits the connection ID.'
    Assert-Throws { Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($automatic, $binding) } '*Configure every data source*' 'Data source count mismatches are rejected.'

    $script:Requests.Clear()
    $script:References = @(
        [pscustomobject]@{ connectivityType = 'Automatic'; connectionDetails = $automatic.connectionDetails },
        [pscustomobject]@{ id = $targetId; connectivityType = 'ShareableCloud'; connectionDetails = [pscustomobject]@{ type = 'AzureDataLakeStorage'; path = 'https://onelake.dfs.fabric.microsoft.com/target/data' } }
    )
    $script:Connections = @($script:References[1])
    $lakeBinding = [pscustomobject]@{
        modelName = 'Sales'; connectionId = $targetId; connectivityType = 'ShareableCloud'
        connectionDetails = $script:References[1].connectionDetails
    }
    Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($automatic, $lakeBinding)
    Assert-True ($script:Requests.Count -eq 2) 'Mixed SQL/OneLake sources each receive a separate binding request.'
    $script:Requests.Clear()
    $script:Connections = @()
    Assert-Throws { Set-SemanticModelConnectionBinding -WorkspaceId $sourceId -ModelId $targetId -Bindings @($automatic, $lakeBinding) } '*inaccessible or does not match*' 'An invalid second connection fails the complete plan.'
    Assert-True ($script:Requests.Count -eq 0) 'All sources are validated before any binding is written.'

    function Connect-FabricTenant {}
    function Get-FabricWorkspace { return [pscustomobject]@{ id = $targetId; displayName = 'Target' } }
    function Get-FabricFolderMap { return @{} }
    function Get-FabricItemInventory {
        return @([pscustomobject]@{ Id = $targetId; DisplayName = 'Sales'; Type = 'SemanticModel'; FolderPath = '' })
    }
    function Write-UnresolvedReference {}
    function Invoke-FabDefinitionCommand { return @{ Succeeded = $true; Output = '' } }
    function Set-SemanticModelConnectionBinding { throw 'Simulated binding failure.' }
    $reportPath = Join-Path $testRoot 'report'
    [void][IO.Directory]::CreateDirectory($reportPath)
    [IO.File]::WriteAllText((Join-Path $reportPath 'definition.json'), "{`"datasetId`":`"$sourceId`"}")
    $records = @(
        [pscustomobject]@{ id = $sourceId; displayName = 'Sales'; type = 'SemanticModel'; exportStatus = 'Succeeded'; exportPath = 'source'; targetFolderPath = ''; importStatus = 'Pending'; importMessage = $null },
        [pscustomobject]@{ id = '33333333-3333-3333-3333-333333333333'; displayName = 'Sales Report'; type = 'Report'; exportStatus = 'Succeeded'; exportPath = 'report'; targetFolderPath = ''; importStatus = 'Pending'; importMessage = $null }
    )
    @{ source = @{ workspaceId = $sourceId }; target = @{ workspace = 'Target' }; items = $records } |
        ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $testRoot 'manifest.json')
    $settings.TargetWorkspace = 'Target'
    $settings.TargetTenantId = $targetId
    $settings.Overwrite = $true
    $settings.ContinueOnError = $true
    $settings.ReferenceMap = @{ 'dev.datawarehouse.fabric.microsoft.com' = 'sit.datawarehouse.fabric.microsoft.com' }
    $result = @(Invoke-ImportPhase -Settings $settings -RunPath $testRoot)
    Assert-True ($result[0].importStatus -eq 'Failed' -and $result[0].importMessage -like '*Post-import connection binding failed*') 'Import records a post-import binding failure rather than success.'
    Assert-True ($result[1].importStatus -eq 'Blocked') 'Reports are blocked when their semantic model binding fails.'
    $persisted = Get-Content -LiteralPath (Join-Path $testRoot 'manifest.json') -Raw | ConvertFrom-Json
    Assert-True ($persisted.items[0].importStatus -eq 'Failed') 'Binding failure status is persisted for retries.'
    Assert-True ([IO.File]::ReadAllText((Join-Path $testRoot 'remapped\source\definition.json')).Contains('sit.datawarehouse.fabric.microsoft.com')) 'Import applies non-GUID hostname mappings, not just GUID mappings.'

    function Set-SemanticModelConnectionBinding {}
    $settings.Overwrite = $false
    $result = @(Invoke-ImportPhase -Settings $settings -RunPath $testRoot)
    Assert-True ($result[0].importStatus -eq 'Skipped' -and $result[0].importMessage -like '*Re-run with -Overwrite*') 'Existing items still explain how to enable overwrite when it is disabled.'
    $settings.Overwrite = $true
    $result = @(Invoke-ImportPhase -Settings $settings -RunPath $testRoot)
    Assert-True ($result[0].importStatus -eq 'Succeeded' -and $null -eq $result[0].importMessage -and
        $null -eq $result[0].PSObject.Properties['remediation']) 'Successful overwrite clears earlier skip messages and failure remediation.'
    $persisted = Get-Content -LiteralPath (Join-Path $testRoot 'manifest.json') -Raw | ConvertFrom-Json
    Assert-True ($persisted.items[0].importStatus -eq 'Succeeded' -and $null -eq $persisted.items[0].importMessage -and
        $null -eq $persisted.items[0].PSObject.Properties['remediation']) 'Clean success details persist in the manifest for later summaries.'
    $reportExitCode = Write-MigrationReport -RunPath $testRoot -Records $result
    $reportRows = @(Import-Csv -LiteralPath (Join-Path $testRoot 'report.csv'))
    Assert-True ($reportExitCode -eq 0 -and $reportRows[0].Message -eq '' -and $reportRows[0].Remediation -eq '') 'Generated success reports contain no stale overwrite warning or remediation.'

    function Get-FabricItemInventory {
        return @(
            [pscustomobject]@{ Id = $targetId; DisplayName = 'Sales'; Type = 'SemanticModel'; FolderPath = '' },
            [pscustomobject]@{ Id = $sourceId; DisplayName = 'Data'; Type = 'Lakehouse'; FolderPath = '' },
            [pscustomobject]@{ Id = '33333333-3333-3333-3333-333333333333'; DisplayName = 'Warehouse'; Type = 'Warehouse'; FolderPath = '' }
        )
    }
    function Invoke-FabApi {
        param([string]$Endpoint)
        if ($Endpoint -like '*/lakehouses/*') {
            return [pscustomobject]@{ properties = [pscustomobject]@{ sqlEndpointProperties = [pscustomobject]@{ id = $targetId; connectionString = 'lakehouse.host' } } }
        }
        return [pscustomobject]@{ properties = [pscustomobject]@{ connectionString = 'warehouse.host' } }
    }
    Show-TargetReference -Settings $settings -RunPath $testRoot
    $discovered = Get-Content -LiteralPath (Join-Path $testRoot 'target-references.json') -Raw | ConvertFrom-Json
    Assert-True ($discovered.dataSources.Count -eq 2 -and $discovered.dataSources[0].sqlEndpointId -eq $targetId) 'Read-only Reference persists lakehouse item IDs separately from SQL endpoint IDs.'
    Assert-True ($discovered.dataSources[1].sqlConnectionString -eq 'warehouse.host' -and $discovered.dataSources[0].oneLakeUrl -like "*/$targetId/$sourceId") 'Reference includes warehouse hostnames and OneLake URLs.'
    Assert-True ($discovered.semanticModels.Count -eq 1 -and $discovered.semanticModels[0].connections.Count -eq 2) 'Reference persists exact per-model connection details.'

    Write-Host "Passed $script:Passed checks."
}
finally {
    if (Test-Path -LiteralPath $testRoot) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
