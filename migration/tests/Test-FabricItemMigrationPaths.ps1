#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 7.0

<#
.SYNOPSIS
    Checks long-path definition transfers offline using the installed CLI's storage utilities.
.PARAMETER PythonPath
    Python interpreter from the project-local Fabric CLI installation.
.EXAMPLE
    pwsh -NoProfile -File .\tests\Test-FabricItemMigrationPaths.ps1
#>
[CmdletBinding()]
param(
    [string]$PythonPath = (Join-Path $PSScriptRoot '..\.tools\fabric-cli\Scripts\python.exe')
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'These path regression checks require Windows.' }
if (-not (Test-Path -LiteralPath $PythonPath)) { throw "Fabric CLI Python not found: $PythonPath" }

. (Join-Path $PSScriptRoot '..\scripts\Invoke-FabricItemMigration.ps1')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('fab-path-test-' + [guid]::NewGuid().ToString('N'))
$script:Passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:Passed++
    Write-Host "PASS: $Message"
}

# Exercise the CLI's actual mixed-slash export and recursive import I/O without tenant access.
$storageProbe = @'
import os
import sys
from argparse import Namespace
from fabric_cli.utils.fab_cmd_export_utils import export_json_parts

operation, root, name = sys.argv[1:]
part = "StaticResources/SharedResources/BaseThemes/Fluent2-CY26SU08.json"
if operation == "export":
    output = root + "/" + name
    os.makedirs(output, exist_ok=True)
    export_json_parts(Namespace(), {"parts": [
        {"path": part, "payload": {"theme": "test"}},
        {"path": "StaticResources/image.bin", "payload": bytes(range(256))},
        {"path": ".platform", "payload": {"metadata": {"type": "Report"}}}
    ]}, {"type": "local", "path": output})
else:
    import json
    with open(os.path.join(root, part), encoding="utf-8") as file:
        assert json.load(file) == {"theme": "test"}
    with open(os.path.join(root, "StaticResources/image.bin"), "rb") as file:
        assert file.read() == bytes(range(256))
    assert os.path.isfile(os.path.join(root, ".platform"))
'@

$script:ProbeMode = 'success'
$script:LastCliPath = ''
$script:LastArguments = @()
$script:LastRetry = 0
$reportName = 'Fire Incidents Report_Working_Sharyn.Report'

function Invoke-FabCommand {
    param([string[]]$Arguments, [int]$MaxRetry)
    $script:LastCliPath = $Arguments[3]
    $script:LastArguments = $Arguments
    $script:LastRetry = $MaxRetry
    if ($script:ProbeMode -eq 'throw') { throw 'Simulated command exception.' }
    & $PythonPath -c $storageProbe $Arguments[0] $Arguments[3] $reportName
    if ($LASTEXITCODE -ne 0) { throw "Offline CLI storage probe failed: $LASTEXITCODE" }
    $failed = $script:ProbeMode -eq 'fail'
    return @{ Succeeded = -not $failed; ExitCode = [int]$failed; Output = 'storage probe'; Attempts = 1 }
}

try {
    $destination = Join-Path $testRoot (('run-' + ('x' * 95)) + '\items\Dataplatform_Development_DF4')
    [void][IO.Directory]::CreateDirectory($destination)
    $definition = Join-Path $destination $reportName
    $theme = Join-Path $definition 'StaticResources\SharedResources\BaseThemes\Fluent2-CY26SU08.json'
    Assert-True ($theme.Length -gt 300) "The regression fixture exceeds MAX_PATH ($($theme.Length) characters)."

    $result = Invoke-FabDefinitionCommand -Operation export -FabricPath '/Source.Workspace/Report.Report' -LocalPath $destination -MaxRetry 3
    Assert-True $result.Succeeded 'The installed CLI storage utilities export through a short path.'
    Assert-True (([IO.File]::ReadAllText($theme) | ConvertFrom-Json).theme -eq 'test') 'The nested theme is persisted at the original long destination.'
    Assert-True ([IO.File]::Exists((Join-Path $definition '.platform'))) 'Hidden definition metadata is preserved.'
    Assert-True (-not (Test-Path -LiteralPath $script:LastCliPath)) 'Export temporary storage is removed.'
    Assert-True ($script:LastArguments[1] -eq '/Source.Workspace/Report.Report' -and $script:LastRetry -eq 3) 'Fabric paths and retry settings are forwarded unchanged.'

    $result = Invoke-FabDefinitionCommand -Operation import -FabricPath '/Target.Workspace/Report.Report' -LocalPath $definition
    Assert-True $result.Succeeded 'The CLI can read every nested JSON and binary part from the short import path.'
    Assert-True (-not (Test-Path -LiteralPath (Split-Path -Parent $script:LastCliPath))) 'Import temporary storage is removed.'
    Assert-True ([IO.File]::Exists($theme)) 'Import leaves the persistent export intact.'

    $script:ProbeMode = 'fail'
    $result = Invoke-FabDefinitionCommand -Operation export -FabricPath '/Source.Workspace/Report.Report' -LocalPath $destination
    Assert-True (-not $result.Succeeded -and $result.Output -eq 'storage probe') 'CLI failures are returned without masking the original output.'
    Assert-True ([IO.File]::Exists($theme)) 'Partial export content is retained even after a CLI failure.'
    Assert-True (-not (Test-Path -LiteralPath $script:LastCliPath)) 'Failed exports also remove temporary storage.'

    $script:ProbeMode = 'throw'
    $message = ''
    try {
        Invoke-FabDefinitionCommand -Operation import -FabricPath '/Target.Workspace/Report.Report' -LocalPath $definition | Out-Null
    }
    catch { $message = $_.Exception.Message }
    Assert-True ($message -eq 'Simulated command exception.') 'Unexpected command errors are surfaced.'
    Assert-True (-not (Test-Path -LiteralPath (Split-Path -Parent $script:LastCliPath))) 'Unexpected errors also remove temporary storage.'
    $bindingSource = Join-Path $testRoot 'binding-source'
    $bindingTarget = Join-Path $testRoot 'binding-target'
    [void][IO.Directory]::CreateDirectory($bindingSource)
    $sourceModelId = '11111111-1111-1111-1111-111111111111'
    $targetModelId = '22222222-2222-2222-2222-222222222222'
    $originalBinding = [ordered]@{
        '$schema' = 'https://developer.microsoft.com/json-schemas/fabric/item/report/definitionProperties/2.0.0/schema.json'
        version = '4.0'
        datasetReference = @{
            byConnection = @{
                connectionString = "Data Source=`"powerbi://api.powerbi.com/v1.0/myorg/Source Workspace`";initial catalog=SourceModel;integrated security=ClaimsToken;semanticmodelid=$sourceModelId"
            }
        }
    } | ConvertTo-Json -Depth 10
    $bindingFile = Join-Path $bindingSource 'definition.pbir'
    [IO.File]::WriteAllText($bindingFile, $originalBinding)
    [IO.File]::WriteAllBytes((Join-Path $bindingSource 'image.bin'), [byte[]](0..255))
    $applied = New-RemappedDefinition -SourcePath $bindingSource -DestinationPath $bindingTarget -Map @{ $sourceModelId = $targetModelId }
    $mapped = [IO.File]::ReadAllText((Join-Path $bindingTarget 'definition.pbir')) | ConvertFrom-Json
    Assert-True ($mapped.datasetReference.byConnection.connectionString -ceq "semanticmodelid=$targetModelId") 'A mapped report drops stale source workspace and catalog bindings.'
    Assert-True ($mapped.version -eq '4.0' -and $applied[$sourceModelId] -eq $targetModelId) 'Report metadata and applied mappings are preserved.'
    Assert-True ([IO.File]::ReadAllText($bindingFile) -ceq $originalBinding) 'Remapping does not modify the source export.'
    Assert-True ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $bindingTarget 'image.bin'))) -eq
        [Convert]::ToBase64String([byte[]](0..255))) 'Report remapping preserves binary resources.'

    $originalBinding = $originalBinding.Replace('/2.0.0/schema.json', '/1.0.0/schema.json')
    [IO.File]::WriteAllText($bindingFile, $originalBinding)
    New-RemappedDefinition -SourcePath $bindingSource -DestinationPath $bindingTarget -Map @{ $sourceModelId = $targetModelId } | Out-Null
    $mapped = [IO.File]::ReadAllText((Join-Path $bindingTarget 'definition.pbir')) | ConvertFrom-Json
    Assert-True ($mapped.datasetReference.byConnection.connectionString -like '*Source Workspace*' -and
        $mapped.datasetReference.byConnection.connectionString -like "*semanticmodelid=$targetModelId") 'Legacy report schemas retain their existing connection-string behavior.'

    [IO.File]::WriteAllText($bindingFile, $originalBinding.Replace('/1.0.0/schema.json', '/2.0.0/schema.json'))
    New-RemappedDefinition -SourcePath $bindingSource -DestinationPath $bindingTarget -Map @{} | Out-Null
    Assert-True ([IO.File]::ReadAllText((Join-Path $bindingTarget 'definition.pbir')) -ceq
        [IO.File]::ReadAllText($bindingFile)) 'Unmapped report bindings remain unchanged.'
    Write-Host "`n$script:Passed checks passed. No Fabric sign-in or migration was performed."
}
finally {
    if (Test-Path -LiteralPath $testRoot) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -WhatIf:$false -Confirm:$false
    }
}
