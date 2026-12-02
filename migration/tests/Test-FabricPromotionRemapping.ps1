#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Exercises name-based environment promotion without accessing Fabric.
.EXAMPLE
    pwsh -NoProfile -File .\tests\Test-FabricPromotionRemapping.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\scripts\Invoke-FabricItemMigration.ps1')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('fabric-promotion-test-' + [guid]::NewGuid().ToString('N'))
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
    $sourceWorkspaceId = '11111111-1111-1111-1111-111111111111'
    $targetWorkspaceId = '22222222-2222-2222-2222-222222222222'
    $sourceItemId = '33333333-3333-3333-3333-333333333333'
    $targetItemId = '44444444-4444-4444-4444-444444444444'
    $sourceSqlId = '55555555-5555-5555-5555-555555555555'
    $targetSqlId = '66666666-6666-6666-6666-666666666666'
    $settings = Get-MigrationSettings -BoundParameters @{} -Path (Join-Path $PSScriptRoot '..\config\promotions\dev-to-sit.sample.json')
    $script:TargetName = 'silver'
    $script:TargetCount = 1
    $script:Imports = 0
    function Get-FabricWorkspace {
        param([string]$NameOrId)
        if ($NameOrId -eq 'fabric-ws-dev') {
            return [pscustomobject]@{ id = $sourceWorkspaceId; displayName = $NameOrId }
        }
        return [pscustomobject]@{ id = $targetWorkspaceId; displayName = $NameOrId }
    }
    function Get-FabricItemInventory {
        param([string]$WorkspaceId, [hashtable]$FolderMap)
        if ($WorkspaceId -eq $sourceWorkspaceId) {
            return [pscustomobject]@{ Id = $sourceItemId; DisplayName = 'silver'; Type = 'Lakehouse'; FolderPath = '' }
        }
        foreach ($index in 1..$script:TargetCount) {
            if ($script:TargetCount -eq 0) { break }
            [pscustomobject]@{ Id = $targetItemId; DisplayName = $script:TargetName; Type = 'Lakehouse'; FolderPath = '' }
        }
        [pscustomobject]@{ Id = '77777777-7777-7777-7777-777777777777'; DisplayName = 'Sales'; Type = 'SemanticModel'; FolderPath = '' }
    }
    function Invoke-FabApi {
        param([string]$Endpoint)
        $isSource = $Endpoint.Contains($sourceWorkspaceId)
        return [pscustomobject]@{ properties = [pscustomobject]@{ sqlEndpointProperties = [pscustomobject]@{
                    id = if ($isSource) { $sourceSqlId } else { $targetSqlId }
                    connectionString = if ($isSource) { 'dev.datawarehouse.fabric.microsoft.com' } else { 'sit.datawarehouse.fabric.microsoft.com' }
                } } }
    }
    $definition = Join-Path $testRoot 'model'
    [void][IO.Directory]::CreateDirectory($definition)
    $sourceExpression = "Sql.Database(`"dev.datawarehouse.fabric.microsoft.com`",   `"silver`")"
    [IO.File]::WriteAllText((Join-Path $definition 'expressions.tmdl'), "$sourceExpression`n$sourceItemId`n$sourceSqlId")
    $records = @([pscustomobject]@{
            id = '88888888-8888-8888-8888-888888888888'; type = 'SemanticModel'; displayName = 'Sales'
            exportStatus = 'Succeeded'; exportPath = 'model'; targetFolderPath = ''
            importStatus = 'Pending'; importMessage = $null
            dataSourceReferences = @([pscustomobject]@{
                    id = 'cccccccc-cccc-cccc-cccc-cccccccccccc'; displayName = 'Dev SQL'
                    connectivityType = 'ShareableCloud'
                    connectionDetails = [pscustomobject]@{ type = 'SQL'; path = "dev.datawarehouse.fabric.microsoft.com;$sourceSqlId" }
                })
        })
    Export-PromotionReference -Settings $settings -Workspace (Get-FabricWorkspace 'fabric-ws-dev') -Records $records -RunPath $testRoot
    $snapshot = Get-Content -LiteralPath (Join-Path $testRoot 'source-references.json') -Raw | ConvertFrom-Json
    Assert-True ($snapshot.workspaces[0].items.Count -eq 1) 'Export discovers referenced lakehouses outside the selected semantic model items.'
    [IO.File]::WriteAllText((Join-Path $definition 'expressions.tmdl'), $sourceExpression)
    $savedReferences = $records[0].dataSourceReferences
    $records[0].dataSourceReferences = @()
    Export-PromotionReference -Settings $settings -Workspace (Get-FabricWorkspace 'fabric-ws-dev') -Records $records -RunPath $testRoot
    $snapshot = Get-Content -LiteralPath (Join-Path $testRoot 'source-references.json') -Raw | ConvertFrom-Json
    Assert-True ($snapshot.workspaces[0].items.Count -eq 1) 'SQL host/catalog-name discovery works without any embedded GUIDs.'
    $records[0].dataSourceReferences = $savedReferences
    $map = Resolve-PromotionReference -Settings $settings -RunPath $testRoot
    Assert-True ($map[$sourceItemId] -eq $targetItemId -and $map[$sourceSqlId] -eq $targetSqlId -and $map[$sourceWorkspaceId] -eq $targetWorkspaceId) 'Same-name promotion resolves workspace, lakehouse and SQL endpoint IDs separately.'

    $script:TargetName = 'silver_sit'
    $settings.WorkspaceMappings = @([pscustomobject]@{
            sourceWorkspace = 'fabric-ws-dev'; targetWorkspace = 'fabric-ws-sit'
            itemMappings = @([pscustomobject]@{ type = 'Lakehouse'; sourceName = 'silver'; targetName = 'silver_sit' })
        })
    $map = Resolve-PromotionReference -Settings $settings -RunPath $testRoot
    $mappedExpression = ConvertTo-RemappedText -Text $sourceExpression -Map $map
    Assert-True ($mappedExpression -ceq 'Sql.Database("sit.datawarehouse.fabric.microsoft.com",   "silver_sit")') 'Renamed SQL catalogs are remapped contextually without changing unrelated model names.'
    $escaped = $sourceExpression | ConvertTo-Json -Compress
    Assert-True (((ConvertTo-RemappedText -Text $escaped -Map $map) | ConvertFrom-Json) -ceq $mappedExpression) 'JSON-escaped SQL expressions are remapped too.'
    Assert-True ((ConvertTo-RemappedText -Text 'https://onelake.dfs.fabric.microsoft.com/fabric-ws-dev/silver.Lakehouse/Tables' -Map $map) -ceq 'https://onelake.dfs.fabric.microsoft.com/fabric-ws-sit/silver_sit.Lakehouse/Tables') 'Named OneLake paths retain table suffixes and honor rename overrides.'
    Assert-True ((ConvertTo-RemappedText -Text "https://onelake.dfs.fabric.microsoft.com/$sourceWorkspaceId/$sourceItemId/Tables" -Map $map) -ceq "https://onelake.dfs.fabric.microsoft.com/$targetWorkspaceId/$targetItemId/Tables") 'GUID-based Direct Lake paths remap both workspace and item identity.'
    Assert-True ((ConvertTo-RemappedText -Text 'a ab b' -Map @{ a = 'b'; ab = '$1'; b = 'c' }) -ceq 'b $1 c') 'Literal substitutions are longest-first, non-cascading and preserve dollar signs.'
    $settings.ReferenceMap = @{ $sourceItemId = 'manual-override' }
    $overrideRows = [System.Collections.Generic.List[object]]::new()
    $overridden = Resolve-PromotionReference -Settings $settings -RunPath $testRoot -SummaryRows $overrideRows
    Assert-True ($overridden[$sourceItemId] -eq 'manual-override') 'Explicit ID mappings take precedence.'
    $overrideRow = @($overrideRows | Where-Object { $_.Category -eq 'Lakehouse.itemId' })[0]
    Assert-True ($overrideRow.TargetId -eq 'manual-override' -and -not $overrideRow.TargetName -and
        $overrideRow.TargetValue -eq 'manual-override') 'Mapping summaries use effective overrides and never attach an unverified target name.'
    $settings.ReferenceMap = @{}
    $script:TargetCount = 0
    Assert-Throws { Resolve-PromotionReference -Settings $settings -RunPath $testRoot } '*found 0*' 'Missing dependencies fail before import.'
    $script:TargetCount = 2
    Assert-Throws { Resolve-PromotionReference -Settings $settings -RunPath $testRoot } '*found 2*' 'Ambiguous target names fail instead of selecting the first match.'
    $script:TargetCount = 1

    $script:Connections = @([pscustomobject]@{
            id = '99999999-9999-9999-9999-999999999999'; displayName = 'SIT SQL'; connectivityType = 'ShareableCloud'
            connectionDetails = [pscustomobject]@{ type = 'SQL'; path = "sit.datawarehouse.fabric.microsoft.com;$targetSqlId" }
        })
    function Invoke-FabApiCollection { return $script:Connections }
    $bindings = @(Resolve-PromotionBinding -Settings $settings -Records $records -Map $map)
    Assert-True ($bindings.Count -eq 1 -and $bindings[0].connectionId -eq $script:Connections[0].id) 'Binding selects the unique target connection from the post-remap path.'
    $connectionManifest = [pscustomobject]@{
        source = [pscustomobject]@{ workspace = 'dev'; workspaceId = $sourceWorkspaceId }
        target = [pscustomobject]@{ workspace = 'sit'; workspaceId = $targetWorkspaceId }
        items = @([pscustomobject]@{
                id = $records[0].id; displayName = 'Sales'; type = 'SemanticModel'; importStatus = 'Succeeded'
                targetId = $targetItemId; mappingBindings = $bindings; dataSourceReferences = $records[0].dataSourceReferences
            })
    }
    Write-MappingSummary -RunPath $testRoot -Manifest $connectionManifest
    $connectionRows = @(Import-Csv -LiteralPath (Join-Path $testRoot 'mapping-summary.csv'))
    $connectionRow = @($connectionRows | Where-Object { $_.Category -eq 'Connection.SQL' })[0]
    Assert-True ($connectionRow.SourceName -eq 'Dev SQL' -and $connectionRow.TargetName -eq 'SIT SQL' -and
        $connectionRow.SourceId -eq 'cccccccc-cccc-cccc-cccc-cccccccccccc' -and
        $connectionRow.TargetId -eq $script:Connections[0].id -and $connectionRow.Status -eq 'Verified' -and
        $connectionRow.ModelName -eq 'Sales') 'Connection summary includes model, source/target names and IDs, and verification status.'
    $connectionManifest.items[0].importStatus = 'WhatIf'
    Write-MappingSummary -RunPath $testRoot -Manifest $connectionManifest
    $previewRows = @(Get-Content -LiteralPath (Join-Path $testRoot 'mapping-summary.json') -Raw | ConvertFrom-Json)
    Assert-True (@($previewRows | Where-Object { $_.Category -eq 'Connection.SQL' })[0].Status -eq 'Planned (WhatIf)') 'Preview summaries never claim a connection was verified.'
    $script:Connections += $script:Connections[0]
    Assert-Throws { Resolve-PromotionBinding -Settings $settings -Records $records -Map $map } '*found 2*' 'Ambiguous connections require an explicit binding.'
    $script:Connections = @()
    Assert-Throws { Resolve-PromotionBinding -Settings $settings -Records $records -Map $map } '*found 0*' 'Unavailable target connections are not silently replaced by SSO.'
    $settings.SemanticModelBindings = $bindings
    $explicitBindings = @(Resolve-PromotionBinding -Settings $settings -Records $records -Map $map)
    Assert-True ($explicitBindings[0].connectionId -eq $bindings[0].connectionId) 'Explicit model bindings override automatic connection discovery.'
    $settings.SemanticModelBindings = @()
    $records[0].dataSourceReferences[0].connectivityType = 'Automatic'
    $bindings = @(Resolve-PromotionBinding -Settings $settings -Records $records -Map $map)
    Assert-True ($bindings[0].connectivityType -eq 'Automatic' -and -not $bindings[0].connectionId) 'Existing SSO mode is preserved without a connection ID.'
    Assert-Throws { Resolve-PromotionBinding -Settings $settings -Records $records -Map @{} } '*was not remapped*' 'Unmapped Fabric data sources cannot silently remain in dev.'

    function Connect-FabricTenant {}
    function Get-FabricFolderMap { return @{} }
    function Write-UnresolvedReference {}
    function Invoke-FabDefinitionCommand {
        $script:Imports++
        return @{ Succeeded = $true; Output = '' }
    }
    function Set-SemanticModelConnectionBinding {
        param([string]$WorkspaceId, [string]$ModelId, [object[]]$Bindings)
        Assert-True ($Bindings[0].connectionDetails.path -eq "sit.datawarehouse.fabric.microsoft.com;$targetSqlId") 'Import passes resolved bindings to persisted-binding verification.'
    }
    @{
        source = @{ workspace = 'fabric-ws-dev'; workspaceId = $sourceWorkspaceId }
        target = @{ workspace = 'fabric-ws-sit' }; items = $records
    } | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath (Join-Path $testRoot 'manifest.json')
    $settings.TargetTenantId = $targetWorkspaceId
    $settings.Overwrite = $true
    $result = @(Invoke-ImportPhase -Settings $settings -RunPath $testRoot)
    Assert-True ($result[0].importStatus -eq 'Succeeded' -and $script:Imports -eq 1) 'Automatic remapping integrates with the import lifecycle.'
    $persisted = Get-Content -LiteralPath (Join-Path $testRoot 'resolved-promotion.json') -Raw | ConvertFrom-Json
    $mappedText = [IO.File]::ReadAllText((Join-Path $testRoot 'remapped\model\expressions.tmdl'))
    Assert-True ($persisted.referenceMap.$sourceSqlId -eq $targetSqlId -and $mappedText.Contains($mappedExpression)) 'Resolved plans and remapped definitions are persisted.'
    $mappingRows = @(Import-Csv -LiteralPath (Join-Path $testRoot 'mapping-summary.csv'))
    $lakehouseRow = @($mappingRows | Where-Object { $_.Category -eq 'Lakehouse.itemId' })[0]
    $sqlRow = @($mappingRows | Where-Object { $_.Category -eq 'Lakehouse.sqlEndpointId' })[0]
    $modelRow = @($mappingRows | Where-Object { $_.Category -eq 'SemanticModel' })[0]
    Assert-True ($lakehouseRow.SourceName -eq 'silver' -and $lakehouseRow.TargetName -eq 'silver_sit' -and
        $lakehouseRow.SourceId -eq $sourceItemId -and $lakehouseRow.TargetId -eq $targetItemId -and
        $lakehouseRow.SourceWorkspaceId -eq $sourceWorkspaceId -and $lakehouseRow.TargetWorkspaceId -eq $targetWorkspaceId) 'CSV summary includes renamed lakehouses and both workspace/item IDs.'
    Assert-True ($sqlRow.SourceId -eq $sourceSqlId -and $sqlRow.TargetId -eq $targetSqlId -and
        $modelRow.SourceId -eq $records[0].id -and $modelRow.TargetId -eq '77777777-7777-7777-7777-777777777777' -and
        $modelRow.Status -eq 'Succeeded') 'SQL endpoint identities stay distinct from lakehouse IDs and imported model IDs are discovered.'
    $script:TargetCount = 0
    Assert-Throws { Invoke-ImportPhase -Settings $settings -RunPath $testRoot } '*found 0*' 'Import stops on unresolved dependencies.'
    Assert-True ($script:Imports -eq 1) 'An invalid plan performs no Fabric imports.'

    $script:TargetCount = 1
    $failedId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
    $reportPath = Join-Path $testRoot 'dependent-report'
    [void][IO.Directory]::CreateDirectory($reportPath)
    [IO.File]::WriteAllText((Join-Path $reportPath 'definition.json'), "{`"datasetId`":`"$failedId`"}")
    $failedModel = [pscustomobject]@{
        id = $failedId; type = 'SemanticModel'; displayName = 'File Model'
        exportStatus = 'Succeeded'; exportPath = 'model'; targetFolderPath = ''
        importStatus = 'Pending'; importMessage = $null
        dataSourceReferences = @(
            $records[0].dataSourceReferences[0],
            [pscustomobject]@{
                connectivityType = 'ShareableCloud'
                connectionDetails = [pscustomobject]@{ type = 'File'; path = 'file:///C:/test/source.csv' }
            }
        )
    }
    $dependentReport = [pscustomobject]@{
        id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'; type = 'Report'; displayName = 'File Report'
        exportStatus = 'Succeeded'; exportPath = 'dependent-report'; targetFolderPath = ''
        importStatus = 'Pending'; importMessage = $null
    }
    @{
        source = @{ workspace = 'fabric-ws-dev'; workspaceId = $sourceWorkspaceId }
        target = @{ workspace = 'fabric-ws-sit' }; items = @($failedModel, $dependentReport) + $records
    } | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath (Join-Path $testRoot 'manifest.json')
    Assert-Throws { Invoke-ImportPhase -Settings $settings -RunPath $testRoot } '*File Model*found 0*' 'Fail-fast mode still stops on a missing file connection.'
    $persisted = Get-Content -LiteralPath (Join-Path $testRoot 'manifest.json') -Raw | ConvertFrom-Json
    Assert-True ($persisted.items[0].importStatus -eq 'Failed' -and $script:Imports -eq 1) 'Fail-fast connection errors are persisted before any import.'
    $settings.ContinueOnError = $true
    $result = @(Invoke-ImportPhase -Settings $settings -RunPath $testRoot)
    Assert-True ($result[0].importStatus -eq 'Failed' -and $result[0].importMessage -like '*File*source.csv*') 'ContinueOnError preserves the failed model and actionable connection error.'
    Assert-True ($result[1].importStatus -eq 'Blocked') 'A report depending on the unresolved model is blocked.'
    Assert-True ($result[2].importStatus -eq 'Succeeded' -and $script:Imports -eq 2) 'An unrelated model imports despite the missing file connection.'
    $failureRows = @(Get-Content -LiteralPath (Join-Path $testRoot 'mapping-summary.json') -Raw | ConvertFrom-Json)
    Assert-True (@($failureRows | Where-Object { $_.Category -eq 'SemanticModel' -and $_.SourceName -eq 'File Model' })[0].Status -eq 'Failed' -and
        @($failureRows | Where-Object { $_.Category -eq 'Report' })[0].Status -eq 'Blocked' -and
        @($failureRows | Where-Object { $_.Category -eq 'Connection.File' })[0].Status -eq 'Unresolved') 'JSON summary preserves failed/blocked outcomes and unresolved file connections.'
    $persisted = Get-Content -LiteralPath (Join-Path $testRoot 'manifest.json') -Raw | ConvertFrom-Json
    $plan = Get-Content -LiteralPath (Join-Path $testRoot 'resolved-promotion.json') -Raw | ConvertFrom-Json
    Assert-True ($persisted.items[0].importStatus -eq 'Failed' -and $persisted.items[1].importStatus -eq 'Blocked' -and
        @($plan.semanticModelBindings | Where-Object { $_.modelName -eq 'File Model' }).Count -eq 0) 'Failure statuses persist and no partial binding plan survives for a failed model.'
    $settings.RetryFailed = $true
    $result = @(Invoke-ImportPhase -Settings $settings -RunPath $testRoot)
    Assert-True ($result[0].importStatus -eq 'Failed' -and $result[1].importStatus -eq 'Blocked' -and
        $result[2].importStatus -eq 'Succeeded' -and $script:Imports -eq 2) 'RetryFailed reprocesses failed/blocked items without reimporting successful items.'
    Write-Host "Passed $script:Passed checks."
}
finally {
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
