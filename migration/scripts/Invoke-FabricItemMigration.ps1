#!/usr/bin/env pwsh
# Copyright (c) Microsoft Corporation.
# SPDX-License-Identifier: MIT
#Requires -Version 5.1

<#
.SYNOPSIS
    Migrates Microsoft Fabric items from a workspace in one tenant to a workspace in another tenant using the Fabric CLI (fab).

.DESCRIPTION
    Can be invoked directly from Windows PowerShell 5.1. The script automatically starts an
    installed PowerShell 7 runtime, preserving parameters and the current working directory.
    Python is still required by the Fabric CLI, but virtual environment activation is not required.

    Runs a two-phase, cross-tenant migration:

      Export phase - signs in to the source tenant, discovers items in the source workspace,
                     filters them by name / type / source folder, and exports each item
                     definition into a local staging run folder together with a manifest.

      Import phase - signs in to the target tenant, recreates folders when requested, and
                     imports every successfully exported item from the staging run folder.

    The two phases are fully separable. The staging run folder plus its manifest.json is the
    hand-off contract, so the export can run today against tenant A and the import can run
    later (or on a different machine) against tenant B.

    Settings can come from a JSON configuration file, from parameters, or both. Explicit
    parameters always win over configuration file values, which makes the same config file
    reusable across repeated runs with small per-run overrides.

    For environment promotion, behavior.autoRemapReferences resolves lakehouses and warehouses
    by the configured source/target workspaces, item type and exact item name. Use
    behavior.workspaceMappings for external data workspaces or renamed target items.
    Target data items and required connections must already exist; credentials are not copied.

.PARAMETER Phase
    Which stage to run: Preflight, Export, Import, Reference, or All. Defaults to All.
    Preflight validates the CLI and settings without signing in or moving anything. Reference signs in to the
    target only and saves items, connections, model data source references and Lakehouse/Warehouse
    endpoints to target-references.json so referenceMap and semanticModelBindings can be filled in.

.PARAMETER ConfigPath
    Path to a JSON configuration file. See config/migration.sample.json.

.PARAMETER SourceTenantId
    Microsoft Entra tenant ID that owns the source workspace.

.PARAMETER SourceWorkspace
    Display name (or GUID) of the source workspace.

.PARAMETER SourceFolder
    Optional workspace folder path to scope the export, for example 'Bronze' or 'Bronze/Ingest'.
    Omit to consider every item in the workspace.

.PARAMETER Recurse
    Include items in subfolders of SourceFolder. Without it only the folder itself is considered.

.PARAMETER TargetTenantId
    Microsoft Entra tenant ID that owns the target workspace.

.PARAMETER TargetWorkspace
    Display name (or GUID) of the target workspace.

.PARAMETER TargetFolder
    Optional destination folder path in the target workspace. Omit to import into the workspace root.

.PARAMETER PreserveFolderStructure
    Recreate the source folder hierarchy underneath TargetFolder instead of flattening everything.

.PARAMETER CreateTargetFolders
    Create missing destination folders. Without it the run fails when a destination folder is absent.

.PARAMETER ItemName
    One or more item display names to migrate. Wildcards are supported. Omit to take every item
    that matches the other filters.

.PARAMETER ItemType
    One or more Fabric item types (Notebook, DataPipeline, Report, ...) or 'All'. Defaults to All.

.PARAMETER ExcludeItemName
    One or more item display names to skip. Wildcards are supported.

.PARAMETER ExportPath
    Base directory that holds run folders. Each run creates a uniquely named subfolder underneath it.
    Defaults to .staging next to the script.

.PARAMETER StagingPath
    Staging run folder. For Export it is created; for Import it is read. When omitted, Export
    creates .staging/run-<timestamp> and Import picks the newest run folder holding a manifest.

.PARAMETER RetryFailed
    Reprocess only the items that failed to import in an existing run folder. Requires Phase Import.
    Items that already succeeded or were skipped keep their previous status.
.PARAMETER NoRemapReferences
    Import definitions exactly as exported. By default the source workspace ID and the IDs of items
    imported earlier in the run are rewritten to their target equivalents, because Fabric rejects a
    definition that references an object ID from another tenant.
    Requires behavior.autoRemapReferences to be false in the configuration.

.PARAMETER CleanupExport
    Delete the exported definitions and cached tokens once the run finishes without failures.
    The manifest and reports are always kept. Ignored for an Export-only run.

.PARAMETER Overwrite
    Overwrite items that already exist in the target workspace.

.PARAMETER SkipUnsupportedTypes
    Skip item types that have no exportable definition instead of attempting and reporting failure.

.PARAMETER ContinueOnError
    Keep processing remaining items after an item-level failure. Enabled by default in config.

.PARAMETER MaxRetry
    Attempts per Fabric CLI call before a step is treated as failed. Defaults to 3.

.PARAMETER AuthMode
    Default sign-in mode for both sides: Interactive, ServicePrincipal, ManagedIdentity, or Current
    (reuse the existing fab session). Override either side with SourceAuthMode or TargetAuthMode.

.PARAMETER SourceAuthMode
    Sign-in mode for the source tenant. Defaults to AuthMode.

.PARAMETER TargetAuthMode
    Sign-in mode for the target tenant. Defaults to AuthMode.

.PARAMETER SourceAccount
    Expected sign-in account (UPN) for the source tenant. The script prompts for this account and
    fails if the resulting interactive session belongs to a different one.

.PARAMETER TargetAccount
    Expected sign-in account (UPN) for the target tenant.

.PARAMETER ForceLogin
    Sign the stored session out before signing in, forcing a fresh account prompt on both sides.

.PARAMETER SourceClientId
    Service principal or managed identity client ID used for the source tenant.

.PARAMETER TargetClientId
    Service principal or managed identity client ID used for the target tenant.

.EXAMPLE
    Set-Location 'C:\Workspace\Experiments\VSCodeWS\Migration'
    Get-Help .\scripts\Invoke-FabricItemMigration.ps1 -Examples
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json -Phase Preflight

    Run all examples below from the Migration directory. Preflight validates the CLI install and
    required settings without signing in. It does not verify live target items or connections.
    Windows PowerShell 5.1 automatically hands off to PowerShell 7; Python activation is not needed.

.EXAMPLE
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Export

    Recommended first step: export semantic models and reports from the configured DF4 folder.
    Automatic mode also saves source dependency identities in source-references.json.
    Keep the exact staging run folder printed by this command for the next steps.

.EXAMPLE
    $run = '.\.staging\<exact-run-folder-printed-by-export>'
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Reference -StagingPath $run

    Replace the placeholder with your actual export run folder. Signs in to the target and saves
    target-references.json for inspection, including item IDs, SQL endpoints and connection paths.
    Optional in automatic mode; useful for troubleshooting or preparing explicit binding overrides.

.EXAMPLE
    $run = '.\.staging\<exact-run-folder-printed-by-export>'
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Import -StagingPath $run -WhatIf

    Previews import from a real export without importing items or binding connections.
    This signs in, reads live target metadata, and writes local plan/status files.
    Automatic resolution must succeed, including finding required target connections.

.EXAMPLE
    $run = '.\.staging\<exact-run-folder-printed-by-export>'
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Import -StagingPath $run

    Imports into sit. With autoRemapReferences enabled and workspaceMappings empty,
    a reference to dev/silver resolves to sit/silver of the same item type.
    Existing target items are skipped unless -Overwrite is supplied. Inspect resolved-promotion.json
    for the resolved reference and binding plan. Refresh and test the target reports afterwards.

.EXAMPLE
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase All

    Runs export and import together with automatic dependency resolution. Use this after validating
    the configuration and target readiness; it performs live writes. All is also the default phase.

.EXAMPLE
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Export -ItemType SemanticModel,Report -ItemName 'Sales*' -ExcludeItemName '*_scratch'

    Exports only matching models/reports within the configured source folder.
    Include a report's model in the selection, or explicitly map it to an existing target model.

.EXAMPLE
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Export -SourceFolder 'DF4' -Recurse -TargetFolder 'DF4' -PreserveFolderStructure

    Overrides the configured folder settings for this export and preserves relative subfolders.
    Lakehouse discovery is workspace-wide, even when only the DF4 models/reports are selected.

.EXAMPLE
    $run = '.\.staging\<exact-run-folder-printed-by-export>'
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Import -StagingPath $run -RetryFailed -Overwrite -ContinueOnError

    Retries failed and blocked imports after correcting the target or configuration.
    -Overwrite also allows retrying a model whose import succeeded but connection binding failed.
    With -ContinueOnError, a model whose connection cannot be resolved is marked Failed,
    its dependent reports are Blocked, and unrelated items continue. Shared workspace/item
    reference-resolution errors still stop the plan.
    Add -ItemName 'Sales' to narrow a retry only when its dependencies are already available.

.EXAMPLE
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase All -ForceLogin `
        -SourceAccount 'alice@sourcetenant.onmicrosoft.com' `
        -TargetAccount 'bob@targettenant.onmicrosoft.com'

    Forces fresh interactive sign-in with explicit expected source/target accounts.
    Account and authentication settings can instead be maintained in the config's auth section.

.EXAMPLE
    $run = '.\.staging\<exact-run-folder-printed-by-export>'
    .\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
        -Phase Import -StagingPath $run -TargetAuthMode ServicePrincipal `
        -TargetClientId '<target-application-client-id>'

    Uses a service principal for target import. Set FABRIC_TARGET_CLIENT_SECRET securely in the
    process environment beforehand; do not put the secret in the config or command history.
    Supply the correct target tenant ID in the config. Source authentication is unchanged.

.NOTES
    NAME OVERRIDES (configuration only; not command-line switches)

    Same-name promotion needs only behavior.autoRemapReferences = true and the configured
    source.workspace / target.targetWorkspace. Leave behavior.workspaceMappings as [].

    For a differently named target lakehouse, set behavior.workspaceMappings to:
    [
      {
        "sourceWorkspace": "dev",
        "targetWorkspace": "sit",
        "itemMappings": [
          { "type": "Lakehouse", "sourceName": "silver", "targetName": "silver_sit" }
        ]
      }
    ]

    For a lakehouse in a separate data workspace, add another workspaceMappings entry:
    { "sourceWorkspace": "data-dev", "targetWorkspace": "data-sit" }
    Names remain unchanged when itemMappings is omitted. Use type "Warehouse" for warehouses.
    Workspace names must resolve uniquely; item names are exact and case-sensitive.

    Enable automatic mode before Export. Re-export when source dependency/workspace discovery
    changes; old exports without source-references.json cannot be used with automatic mode.
    A targetName-only correction can be made in the config before importing the same export.
    Explicit behavior.referenceMap values override discovered replacements. Explicit
    behavior.semanticModelBindings replace automatic bindings for that model; cover all its sources.
    SSO is preserved only when the source uses Automatic; other modes need an accessible, unique
    matching target connection, or an explicit binding. No target lakehouse or connection is created.
    Keep an explicit -StagingPath for each promotion hop to avoid importing the wrong export.

    MAPPING SUMMARY

    Import automatically writes mapping-summary.csv and mapping-summary.json in the run folder.
    Rows include source/target workspace names and IDs, item/connection names and IDs where known,
    SQL endpoint IDs, reference values, model names and outcomes. Resolved dependencies are not
    reported as successful imports. Unknown names/IDs are blank; failed/blocked items are retained.
    Preview bindings are Planned (WhatIf), not Verified. Open the CSV in Excel, or inspect it with:
    Import-Csv (Join-Path $run 'mapping-summary.csv') |
        Format-Table Category, SourceName, SourceId, TargetName, TargetId, Status -AutoSize

    Requires Fabric CLI 1.7.0 or later, installed with Python 3.10 through 3.13.
    The project-local .tools\fabric-cli environment is selected automatically when available.
    Service principal secrets are read from the FABRIC_SOURCE_CLIENT_SECRET and
    FABRIC_TARGET_CLIENT_SECRET environment variables and are never written to disk or logs.

    Exit codes: 0 = success, 1 = fatal error, 2 = completed with item-level failures.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Preflight', 'Export', 'Import', 'Reference', 'All')]
    [string]$Phase = 'All',

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath,

    [Parameter(Mandatory = $false)]
    [string]$SourceTenantId,

    [Parameter(Mandatory = $false)]
    [string]$SourceWorkspace,

    [Parameter(Mandatory = $false)]
    [string]$SourceFolder,

    [Parameter(Mandatory = $false)]
    [switch]$Recurse,

    [Parameter(Mandatory = $false)]
    [string]$TargetTenantId,

    [Parameter(Mandatory = $false)]
    [string]$TargetWorkspace,

    [Parameter(Mandatory = $false)]
    [string]$TargetFolder,

    [Parameter(Mandatory = $false)]
    [switch]$PreserveFolderStructure,

    [Parameter(Mandatory = $false)]
    [switch]$CreateTargetFolders,

    [Parameter(Mandatory = $false)]
    [string[]]$ItemName,

    [Parameter(Mandatory = $false)]
    [string[]]$ItemType,

    [Parameter(Mandatory = $false)]
    [string[]]$ExcludeItemName,

    [Parameter(Mandatory = $false)]
    [string]$ExportPath,

    [Parameter(Mandatory = $false)]
    [string]$StagingPath,

    [Parameter(Mandatory = $false)]
    [switch]$RetryFailed,

    [Parameter(Mandatory = $false)]
    [switch]$NoRemapReferences,

    [Parameter(Mandatory = $false)]
    [switch]$CleanupExport,

    [Parameter(Mandatory = $false)]
    [switch]$Overwrite,

    [Parameter(Mandatory = $false)]
    [switch]$SkipUnsupportedTypes,

    [Parameter(Mandatory = $false)]
    [switch]$ContinueOnError,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 10)]
    [int]$MaxRetry = 3,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Interactive', 'ServicePrincipal', 'ManagedIdentity', 'Current')]
    [string]$AuthMode,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Interactive', 'ServicePrincipal', 'ManagedIdentity', 'Current')]
    [string]$SourceAuthMode,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Interactive', 'ServicePrincipal', 'ManagedIdentity', 'Current')]
    [string]$TargetAuthMode,

    [Parameter(Mandatory = $false)]
    [string]$SourceAccount,

    [Parameter(Mandatory = $false)]
    [string]$TargetAccount,

    [Parameter(Mandatory = $false)]
    [switch]$ForceLogin,

    [Parameter(Mandatory = $false)]
    [string]$SourceClientId,

    [Parameter(Mandatory = $false)]
    [string]$TargetClientId
)

$ErrorActionPreference = 'Stop'

#region PowerShell host

function Resolve-PowerShell7 {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $candidates = [System.Collections.Generic.List[string]]::new()
    $command = Get-Command -Name 'pwsh' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) { $candidates.Add($command.Source) }
    if ($env:ProgramFiles) {
        $candidates.Add((Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'))
    }
    if ($env:LOCALAPPDATA) {
        $candidates.Add((Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'))
        $candidates.Add((Join-Path $env:LOCALAPPDATA 'Microsoft\PowerShell\7\pwsh.exe'))
    }

    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }

        $version = & $candidate -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.Major' 2>$null
        $major = 0
        if ($LASTEXITCODE -eq 0 -and [int]::TryParse(($version -join '').Trim(), [ref]$major) -and $major -ge 7) {
            return $candidate
        }
        Write-Verbose "Not a usable PowerShell 7 runtime: $candidate"
    }

    throw "PowerShell 7 or later is required to run the migration. Install it with 'winget install --id Microsoft.PowerShell --source winget', then run this script again."
}

# Keep this file parseable by Windows PowerShell; only the migration runtime requires PowerShell 7.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    if ($MyInvocation.InvocationName -eq '.') {
        throw "Dot-sourcing requires PowerShell 7. Run 'pwsh' first, or invoke this script normally to launch PowerShell 7 automatically."
    }

    $powerShell7 = Resolve-PowerShell7
    $forwardedParameters = @{}
    foreach ($entry in $PSBoundParameters.GetEnumerator()) {
        $value = $entry.Value
        if ($value -is [System.Management.Automation.SwitchParameter]) { $value = [bool]$value }
        $forwardedParameters[$entry.Key] = $value
    }

    # CLIXML preserves arrays and false switches without native command-line quoting or length limits.
    $parameterPath = [System.IO.Path]::GetTempFileName()
    try {
        $launchState = @{
            Parameters        = $forwardedParameters
            WhatIfPreference  = [bool]$WhatIfPreference
            ConfirmPreference = [string]$ConfirmPreference
        }
        Export-Clixml -LiteralPath $parameterPath -InputObject $launchState -Depth 32 -WhatIf:$false -Confirm:$false
        $quotedScriptPath = $PSCommandPath.Replace("'", "''")
        $quotedParameterPath = $parameterPath.Replace("'", "''")
        $commandText = @"
`$ErrorActionPreference = 'Stop'
`$state = Import-Clixml -LiteralPath '$quotedParameterPath'
`$WhatIfPreference = `$state.WhatIfPreference
`$ConfirmPreference = `$state.ConfirmPreference
`$parameters = `$state.Parameters
& '$quotedScriptPath' @parameters
exit `$LASTEXITCODE
"@
        $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($commandText))

        Write-Host "==> Launching PowerShell 7 from Windows PowerShell $($PSVersionTable.PSVersion)." -ForegroundColor Cyan
        # Inherit the console so the Fabric CLI's interactive sign-in remains usable.
        $process = Start-Process -FilePath $powerShell7 `
            -ArgumentList @('-NoLogo', '-NoProfile', '-OutputFormat', 'Text', '-ExecutionPolicy', (Get-ExecutionPolicy), '-EncodedCommand', $encodedCommand) `
            -WorkingDirectory $PWD.ProviderPath -NoNewWindow -Wait -PassThru
        $handoffExitCode = $process.ExitCode
    }
    finally {
        Remove-Item -LiteralPath $parameterPath -Force -WhatIf:$false -Confirm:$false
    }
    exit $handoffExitCode
}

#endregion PowerShell host

# fab signals recoverable conditions through exit codes; let this script inspect them instead of throwing.
$PSNativeCommandUseErrorActionPreference = $false

#region Constants

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:RunId = "run-{0:yyyyMMdd-HHmmss}" -f (Get-Date)
$script:FabExe = $null
$script:FabricCliVersion = $null
$script:FabricPython = $null
$script:MinimumFabricCliVersion = [version]'1.7.0'
$script:ActiveTenantKey = $null
$script:InitialFabricHome = $env:HOME
$script:InitialFabricUserProfile = $env:USERPROFILE

# Item types Fabric exposes without an exportable definition; these cannot be moved by export/import.
$script:DefaultUnsupportedTypes = @(
    'Lakehouse'
    'Warehouse'
    'SQLEndpoint'
    'SQLEndpoints'
    'SQLDatabase'
    'MLModel'
    'MLExperiment'
    'Dashboard'
    'Datamart'
    'PaginatedReport'
)

#endregion Constants

#region Utility

function Write-Step {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message
    )

    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Info {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message
    )

    Write-Host "    $Message" -ForegroundColor Gray
}

function Write-Ok {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message
    )

    Write-Host "    [OK]   $Message" -ForegroundColor Green
}

function Write-Warn {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message
    )

    Write-Host "    [WARN] $Message" -ForegroundColor Yellow
}

function Write-Fail {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message
    )

    Write-Host "    [FAIL] $Message" -ForegroundColor Red
}

function ConvertFrom-FabJson {
    <#
    .SYNOPSIS
        Extracts the first JSON document from Fabric CLI output, tolerating banner or progress lines.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory = $false)][string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }

    $start = $Text.IndexOfAny([char[]]@('{', '['))
    if ($start -lt 0) { return $null }

    try {
        return $Text.Substring($start) | ConvertFrom-Json -Depth 64
    }
    catch {
        return $null
    }
}

#endregion Utility

#region Configuration

function Get-MigrationSettings {
    <#
    .SYNOPSIS
        Merges configuration file values with explicit parameters, with parameters taking precedence.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$BoundParameters,
        [Parameter(Mandatory = $false)][string]$Path
    )

    $config = @{}

    if (-not [string]::IsNullOrWhiteSpace($Path)) {
        $resolved = Resolve-Path -Path $Path -ErrorAction SilentlyContinue
        if (-not $resolved) {
            throw "Configuration file not found: $Path"
        }

        $raw = Get-Content -Path $resolved -Raw -Encoding UTF8
        $parsed = $raw | ConvertFrom-Json -Depth 32

        foreach ($section in @('source', 'target', 'selection', 'behavior', 'auth')) {
            if ($null -eq $parsed.$section) { continue }
            foreach ($property in $parsed.$section.PSObject.Properties) {
                $config[$property.Name] = $property.Value
            }
        }
    }

    $settings = @{
        SourceTenantId          = $config.tenantId
        SourceWorkspace         = $config.workspace
        SourceFolder            = $config.folder
        Recurse                 = [bool]$config.recurse
        TargetTenantId          = $config.targetTenantId
        TargetWorkspace         = $config.targetWorkspace
        TargetFolder            = $config.targetFolder
        PreserveFolderStructure = [bool]$config.preserveFolderStructure
        CreateTargetFolders     = [bool]$config.createTargetFolders
        ItemName                = $config.itemNames
        ItemType                = $config.itemTypes
        ExcludeItemName         = $config.excludeItemNames
        ExportPath              = $config.exportPath
        CleanupExport           = [bool]$config.cleanupExport
        RetryFailed             = [bool]$config.retryFailed
        StagingPath             = $config.stagingPath
        Overwrite               = [bool]$config.overwrite
        SkipUnsupportedTypes    = [bool]$config.skipUnsupportedTypes
        ContinueOnError         = [bool]$config.continueOnError
        MaxRetry                = $config.maxRetry
        RemapReferences         = if ($null -eq $config.remapReferences) { $true } else { [bool]$config.remapReferences }
        ReferenceMap            = @{}
        AutoRemapReferences     = [bool]$config.autoRemapReferences
        WorkspaceMappings       = @($config.workspaceMappings | Where-Object { $null -ne $_ })
        SemanticModelBindings   = @($config.semanticModelBindings | Where-Object { $null -ne $_ })
        RequireSemanticModelBindings = [bool]$config.requireSemanticModelBindings
        AuthMode                = $config.mode
        SourceAuthMode          = $config.sourceAuthMode
        TargetAuthMode          = $config.targetAuthMode
        SourceAccount           = $config.sourceAccount
        TargetAccount           = $config.targetAccount
        ForceLogin              = [bool]$config.forceLogin
        SourceClientId          = $config.sourceClientId
        TargetClientId          = $config.targetClientId
        UnsupportedTypes        = $config.unsupportedTypes
    }

    # Config uses source/target sections with overlapping key names; disambiguate the target side.
    if ($null -ne $config.targetTenantId) { $settings.TargetTenantId = $config.targetTenantId }
    if ($null -ne $config.targetWorkspace) { $settings.TargetWorkspace = $config.targetWorkspace }

    if ($config.referenceMap) {
        foreach ($entry in $config.referenceMap.PSObject.Properties) {
            # Blank values are placeholders the operator has not filled in yet.
            if (-not $entry.Name.StartsWith('$') -and -not [string]::IsNullOrWhiteSpace($entry.Value)) {
                $settings.ReferenceMap[$entry.Name] = $entry.Value
            }
        }
    }

    foreach ($key in @($settings.Keys)) {
        if ($BoundParameters.ContainsKey($key)) {
            $settings[$key] = $BoundParameters[$key]
        }
    }

    if (-not $settings.ItemType) { $settings.ItemType = @('All') }
    if (-not $settings.MaxRetry) { $settings.MaxRetry = 3 }
    if (-not $settings.AuthMode) { $settings.AuthMode = 'Interactive' }
    if (-not $settings.SourceAuthMode) { $settings.SourceAuthMode = $settings.AuthMode }
    if (-not $settings.TargetAuthMode) { $settings.TargetAuthMode = $settings.AuthMode }
    if (-not $settings.UnsupportedTypes) { $settings.UnsupportedTypes = $script:DefaultUnsupportedTypes }

    $settings.ItemType = @($settings.ItemType)
    $settings.ItemName = @($settings.ItemName | Where-Object { $_ })
    $settings.ExcludeItemName = @($settings.ExcludeItemName | Where-Object { $_ })
    $settings.UnsupportedTypes = @($settings.UnsupportedTypes)

    return $settings
}

function Test-MigrationSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $true)][string]$Stage
    )

    $missing = [System.Collections.Generic.List[string]]::new()

    if ($Stage -in @('Export', 'All')) {
        if (-not $Settings.SourceWorkspace) { $missing.Add('SourceWorkspace') }
        if (-not $Settings.SourceTenantId -and $Settings.SourceAuthMode -ne 'Current') { $missing.Add('SourceTenantId') }
        if ($Settings.SourceAuthMode -eq 'ServicePrincipal' -and -not $Settings.SourceClientId) { $missing.Add('SourceClientId') }
    }

    if ($Stage -in @('Import', 'All')) {
        if (-not $Settings.TargetWorkspace) { $missing.Add('TargetWorkspace') }
        if (-not $Settings.TargetTenantId -and $Settings.TargetAuthMode -ne 'Current') { $missing.Add('TargetTenantId') }
        if ($Settings.TargetAuthMode -eq 'ServicePrincipal' -and -not $Settings.TargetClientId) { $missing.Add('TargetClientId') }
    }

    if ($missing.Count -gt 0) {
        throw "Missing required settings for phase '$Stage': $($missing -join ', '). Specify -ConfigPath <path-to-config.json> or supply the corresponding parameters."
    }
    if ($Settings.AutoRemapReferences -and -not $Settings.RemapReferences) {
        throw 'autoRemapReferences requires remapReferences to be true.'
    }
}

#endregion Configuration

#region Fabric CLI

function Initialize-FabEncoding {
    <#
    .SYNOPSIS
        Puts the Fabric CLI into UTF-8 mode so its Unicode output survives a redirected stdout.
    .DESCRIPTION
        The CLI prints characters such as the arrow in 'Importing x -> y'. When stdout is a pipe,
        Python falls back to the ANSI code page (cp1252 on Windows), which cannot encode them and
        raises UnicodeEncodeError. The CLI surfaces that as '[UnexpectedError] charmap', so every
        import fails. PEP 540 UTF-8 mode removes the fallback.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param()

    $env:PYTHONUTF8 = '1'
    $env:PYTHONIOENCODING = 'utf-8'

    if ([System.Console]::OutputEncoding.CodePage -ne 65001) {
        $script:PreviousOutputEncoding = [System.Console]::OutputEncoding
        [System.Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    }
}

function Restore-FabEncoding {
    <#
    .SYNOPSIS
        Restores the console output encoding changed by Initialize-FabEncoding.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param()

    if ($script:PreviousOutputEncoding) {
        [System.Console]::OutputEncoding = $script:PreviousOutputEncoding
        $script:PreviousOutputEncoding = $null
    }
}

function Resolve-FabricCli {
    <#
    .SYNOPSIS
        Locates an explicit fab override, the project-local CLI, or an installation on PATH.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($env:FAB_EXE) {
        if (-not (Test-Path -LiteralPath $env:FAB_EXE -PathType Leaf)) {
            throw 'FAB_EXE points to a missing executable. Clear $env:FAB_EXE to use the project-local CLI, or set a valid path.'
        }
        return $env:FAB_EXE
    }

    $projectCli = Join-Path $script:RepoRoot '.tools\fabric-cli\Scripts\fab.exe'
    if (Test-Path -LiteralPath $projectCli -PathType Leaf) { return $projectCli }

    $command = Get-Command -Name 'fab' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) {
        return $command.Source
    }

    $candidates = [System.Collections.Generic.List[string]]::new()

    # Ask Python where pip puts console scripts; Microsoft Store builds use a path no static list would guess.
    foreach ($interpreter in @('python', 'python3', 'py')) {
        $python = Get-Command -Name $interpreter -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $python) { continue }
        $probe = & $python.Source -c "import sysconfig;print(sysconfig.get_path('scripts','nt_user'));print(sysconfig.get_path('scripts'))" 2>$null
        if ($LASTEXITCODE -eq 0 -and $probe) {
            foreach ($directory in @($probe)) {
                if ($directory) { $candidates.Add((Join-Path $directory.Trim() 'fab.exe')) }
            }
            break
        }
    }

    $candidates.Add((Join-Path $env:APPDATA 'Python/Python313/Scripts/fab.exe'))
    $candidates.Add((Join-Path $HOME '.local/bin/fab'))

    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -Path $candidate)) { return $candidate }
    }

    throw 'Fabric CLI (fab) was not found. Create .tools\fabric-cli with Python 3.13 and install requirements-fabric-cli.txt as described in the README, or set FAB_EXE to a supported installation.'
}

function Test-FabricCliVersion {
    [CmdletBinding()]
    [OutputType([version])]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $match = [regex]::Match($Text, '(?im)^\s*fab version\s+(\d+\.\d+\.\d+)')
    $version = $null
    if (-not $match.Success -or -not [version]::TryParse($match.Groups[1].Value, [ref]$version)) {
        throw "Could not determine the Fabric CLI version from '--version': $Text"
    }
    if ($version -lt $script:MinimumFabricCliVersion) {
        throw "Fabric CLI $($script:MinimumFabricCliVersion) or later is required; found $version. Install requirements-fabric-cli.txt in .tools\fabric-cli using Python 3.13. Clear an old `$env:FAB_EXE override to use that environment automatically."
    }
    return $version
}

function Resolve-FabricPython {
    <#
    .SYNOPSIS
        Finds a supported Python interpreter with the same Fabric CLI version, or returns null.
    .DESCRIPTION
        The browser sign-in helper runs inside the same package the CLI ships, so the interpreter has
        to be the one ms-fabric-cli was installed into rather than just any Python on PATH.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($script:FabricPython) { return $script:FabricPython }

    $candidates = [System.Collections.Generic.List[string]]::new()
    if ($env:FAB_PYTHON) {
        $candidates.Add($env:FAB_PYTHON)
    }
    else {
        if ($script:FabExe) {
            $cliDirectory = Split-Path -Parent $script:FabExe
            $candidates.Add((Join-Path $cliDirectory 'python.exe'))
            $candidates.Add((Join-Path (Split-Path -Parent $cliDirectory) 'python.exe'))
        }
        $candidates.AddRange([string[]]@('python', 'python3', 'py'))
    }

    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        $command = Get-Command -Name $candidate -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $command) { continue }

        $probe = & $command.Source -c 'import sys; from importlib.metadata import version; sys.exit(1) if not (3, 10) <= sys.version_info[:2] < (3, 14) else None; import fabric_cli; print(version("ms-fabric-cli"))' 2>$null
        $version = $null
        if ($LASTEXITCODE -eq 0 -and
            [version]::TryParse(($probe -join '').Trim(), [ref]$version) -and
            $version -ge $script:MinimumFabricCliVersion -and
            ($null -eq $script:FabricCliVersion -or $version -eq $script:FabricCliVersion)) {
            $script:FabricPython = $command.Source
            return $script:FabricPython
        }
    }

    if ($env:FAB_PYTHON) {
        throw 'FAB_PYTHON must use Python 3.10-3.13 with the same supported ms-fabric-cli version as FAB_EXE. Clear $env:FAB_PYTHON to use the CLI environment automatically.'
    }
    return $null
}

function Invoke-FabCommand {
    <#
    .SYNOPSIS
        Runs a Fabric CLI command with retry and returns a structured result instead of throwing.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $false)][int]$MaxRetry = 1,
        [Parameter(Mandatory = $false)][switch]$Quiet,
        [Parameter(Mandatory = $false)][switch]$PassThroughConsole
    )

    if ($PassThroughConsole) {
        # The CLI renders its interactive prompts with prompt_toolkit, which fails unless stdout is
        # the real console screen buffer. Start-Process inherits the console handles, whereas the
        # PowerShell pipeline would hand the child a pipe and break sign-in.
        if (-not $Quiet) {
            Write-Verbose "fab $($Arguments -join ' ') (console passthrough)"
        }

        $quoted = @($Arguments | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } })
        $process = Start-Process -FilePath $script:FabExe -ArgumentList $quoted -NoNewWindow -Wait -PassThru

        return @{
            ExitCode  = $process.ExitCode
            Output    = ''
            Succeeded = ($process.ExitCode -eq 0)
            Attempts  = 1
        }
    }

    $attempt = 0
    $result = $null

    while ($attempt -lt $MaxRetry) {
        $attempt++

        if (-not $Quiet) {
            Write-Verbose "fab $($Arguments -join ' ') (attempt $attempt/$MaxRetry)"
        }

        $output = & $script:FabExe @Arguments 2>&1
        $exitCode = $LASTEXITCODE
        $text = ($output | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine

        $result = @{
            ExitCode  = $exitCode
            Output    = $text
            Succeeded = ($exitCode -eq 0)
            Attempts  = $attempt
        }

        if ($result.Succeeded) { break }

        # Authorisation, validation and conflict failures never succeed on retry.
        if ($text -match '(?i)(unauthor|forbidden|not\s+found|already\s+exists|invalid|expired)') { break }

        if ($attempt -lt $MaxRetry) {
            Start-Sleep -Seconds ([Math]::Min(30, [Math]::Pow(2, $attempt)))
        }
    }

    return $result
}

function Invoke-FabDefinitionCommand {
    <#
    .SYNOPSIS
        Stages Windows CLI definition transfers through a short temporary path.
    .DESCRIPTION
        The CLI's Python file operations can hit MAX_PATH beneath the descriptive run folder.
        PowerShell 7 copies the complete definition tree between that folder and temporary storage.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('export', 'import')][string]$Operation,
        [Parameter(Mandatory = $true)][string]$FabricPath,
        [Parameter(Mandatory = $true)][string]$LocalPath,
        [Parameter(Mandatory = $false)][int]$MaxRetry = 1
    )

    $pathOption = if ($Operation -eq 'export') { '-o' } else { '-i' }
    if (-not $IsWindows) {
        return (Invoke-FabCommand -Arguments @($Operation, $FabricPath, $pathOption, $LocalPath, '-f') -MaxRetry $MaxRetry)
    }

    $temporaryPath = Join-Path ([System.IO.Path]::GetTempPath()) ('fab-' + [guid]::NewGuid().ToString('N'))
    New-Item -Path $temporaryPath -ItemType Directory -WhatIf:$false | Out-Null
    try {
        $cliPath = $temporaryPath
        if ($Operation -eq 'import') {
            $cliPath = Join-Path $temporaryPath 'definition'
            Copy-Item -LiteralPath $LocalPath -Destination $cliPath -Recurse -Force -WhatIf:$false
        }

        Write-Verbose "Staging definition $Operation through '$cliPath' for '$LocalPath'."
        $result = Invoke-FabCommand -Arguments @($Operation, $FabricPath, $pathOption, $cliPath, '-f') -MaxRetry $MaxRetry

        if ($Operation -eq 'export') {
            # Keep partial exports as well, so failures retain their diagnostic files in the run folder.
            foreach ($entry in (Get-ChildItem -LiteralPath $temporaryPath -Force)) {
                Copy-Item -LiteralPath $entry.FullName -Destination $LocalPath -Recurse -Force -WhatIf:$false
            }
        }
        return $result
    }
    finally {
        Remove-Item -LiteralPath $temporaryPath -Recurse -Force -WhatIf:$false
    }
}

function Invoke-FabApi {
    <#
    .SYNOPSIS
        Calls a Fabric REST endpoint through the CLI and returns the deserialised payload.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory = $true)][string]$Endpoint,
        [Parameter(Mandatory = $false)][string]$Method = 'get',
        [Parameter(Mandatory = $false)][hashtable]$Body,
        [Parameter(Mandatory = $false)][int]$MaxRetry = 3
    )

    $arguments = @('api', '-X', $Method, $Endpoint, '-H', 'x-ms-fabric-skill=semantic-model-authoring')
    if ($null -ne $Body) { $arguments += @('-i', ($Body | ConvertTo-Json -Depth 32 -Compress)) }
    $result = Invoke-FabCommand -Arguments $arguments -MaxRetry $MaxRetry

    if (-not $result.Succeeded) {
        throw "Fabric API call failed ($Method $Endpoint): $($result.Output)"
    }

    $response = ConvertFrom-FabJson -Text $result.Output
    if ($null -eq $response) {
        throw "Could not parse the Fabric API response for '$Endpoint'. Raw output: $($result.Output)"
    }

    $payload = $response
    if ($response.PSObject.Properties.Name -contains 'text') {
        $payload = $response.text
    }

    if ($payload -is [string]) {
        if ($payload -eq '(Empty)' -and $Method -ne 'get') { return }
        $payload = ConvertFrom-FabJson -Text $payload
    }

    return $payload
}

function Invoke-FabApiCollection {
    <#
    .SYNOPSIS
        Calls a paged Fabric list endpoint and returns every page flattened into one array.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Endpoint
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $next = $Endpoint

    while ($next) {
        $payload = Invoke-FabApi -Endpoint $next

        $page = if ($null -ne $payload.value) { $payload.value } else { $payload }
        foreach ($entry in @($page)) {
            if ($null -ne $entry) { $items.Add($entry) }
        }

        $token = $payload.continuationToken
        if ([string]::IsNullOrWhiteSpace($token)) {
            $next = $null
        }
        else {
            $separator = if ($Endpoint.Contains('?')) { '&' } else { '?' }
            $next = "$Endpoint$separator" + "continuationToken=" + [uri]::EscapeDataString($token)
        }
    }

    return $items.ToArray()
}

function Get-FabricSignedInAccount {
    <#
    .SYNOPSIS
        Returns the account of the session in the active token store, or null when it cannot be determined.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $result = Invoke-FabCommand -Arguments @('auth', 'status') -MaxRetry 1 -Quiet
    if (-not $result.Succeeded) { return $null }

    $upn = [regex]::Match($result.Output, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}')
    if ($upn.Success) { return $upn.Value }
    return $null
}

function Test-InteractiveConsole {
    <#
    .SYNOPSIS
        Reports whether stdout is a console, which the CLI needs to draw its interactive sign-in prompts.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    return -not [System.Console]::IsOutputRedirected
}

function Invoke-FabricBrowserLogin {
    <#
    .SYNOPSIS
        Signs in with a web browser, bypassing the Fabric CLI's unscriptable sign-in menu.
    .DESCRIPTION
        'fab auth login' only takes flags for service principal and managed identity. Without them it
        always draws a questionary menu asking how to authenticate, and on Windows prompt_toolkit
        reads that menu straight from CONIN$ rather than stdin, so no launcher can answer it and the
        run stalls on "How would you like to authenticate Fabric CLI?". The helper script calls the
        same fabric_cli routines the "Interactive with a web browser" entry runs, writing to the same
        token store, so later fab commands see the session as usual.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $false)][string]$TenantId
    )

    $python = Resolve-FabricPython
    if (-not $python) {
        return @{ Succeeded = $false; ExitCode = -1; Output = 'No Python interpreter that can import fabric_cli was found.'; Skipped = $true }
    }

    $helper = Join-Path $PSScriptRoot 'fab_browser_login.py'
    if (-not (Test-Path -Path $helper)) {
        return @{ Succeeded = $false; ExitCode = -1; Output = "The browser sign-in helper was not found at '$helper'."; Skipped = $true }
    }

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add($helper)
    if ($TenantId) { $arguments.AddRange([string[]]@('--tenant', $TenantId)) }

    Write-Verbose "$python $($arguments -join ' ')"

    # Sign-in prints the browser notice and any MSAL error as it goes, so nothing here is captured.
    $quoted = @($arguments | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } })
    $process = Start-Process -FilePath $python -ArgumentList $quoted -NoNewWindow -Wait -PassThru

    return @{ Succeeded = ($process.ExitCode -eq 0); ExitCode = $process.ExitCode; Output = ''; Skipped = $false }
}

function Connect-FabricTenant {
    <#
    .SYNOPSIS
        Signs the Fabric CLI in to a tenant, using an isolated token store and account per side.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$TenantKey,
        [Parameter(Mandatory = $false)][string]$TenantId,
        [Parameter(Mandatory = $false)][string]$ClientId,
        [Parameter(Mandatory = $false)][string]$ClientSecret,
        [Parameter(Mandatory = $false)][string]$Account,
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$TokenStoreRoot,
        [Parameter(Mandatory = $false)][switch]$Force
    )

    # A per-side token store lets the source and target run under different accounts at the same time.
    $store = Join-Path $TokenStoreRoot $TenantKey
    New-Item -Path $store -ItemType Directory -Force -WhatIf:$false | Out-Null
    $env:FAB_CONFIG_DIR = $store
    $script:ActiveTenantKey = $TenantKey

    if ($Mode -eq 'Current') {
        $env:HOME = $script:InitialFabricHome
        $env:USERPROFILE = $script:InitialFabricUserProfile
        $current = Get-FabricSignedInAccount
        Write-Info "Reusing the existing Fabric CLI session for '$TenantKey'$(if ($current) { " ($current)" } else { '' })."
        return
    }

    # Fabric CLI uses ~/.config/fab, not FAB_CONFIG_DIR. Scope its home to this tenant's run folder.
    $env:HOME = $store
    $env:USERPROFILE = $store

    $signOutFirst = [bool]$Force

    if ($Mode -eq 'Interactive' -and $Account) {
        $existing = Get-FabricSignedInAccount
        if ($existing -and $existing -ne $Account) {
            Write-Warn "The '$TenantKey' store holds a session for '$existing'; signing out to switch to '$Account'."
            $signOutFirst = $true
        }
    }

    if ($signOutFirst) {
        Invoke-FabCommand -Arguments @('auth', 'logout') -MaxRetry 1 -Quiet | Out-Null
    }

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.AddRange([string[]]@('auth', 'login'))

    switch ($Mode) {
        'ServicePrincipal' {
            if ([string]::IsNullOrWhiteSpace($ClientSecret)) {
                throw "No client secret supplied for '$TenantKey'. Set the FABRIC_$($TenantKey.ToUpperInvariant())_CLIENT_SECRET environment variable."
            }
            $arguments.AddRange([string[]]@('-u', $ClientId, '-p', $ClientSecret))
        }
        'ManagedIdentity' {
            $arguments.Add('--identity')
            if ($ClientId) { $arguments.AddRange([string[]]@('-u', $ClientId)) }
        }
    }

    if ($TenantId) {
        $arguments.AddRange([string[]]@('--tenant', $TenantId))
    }

    if ($Mode -eq 'Interactive') {
        $who = if ($Account) { "'$Account'" } else { "the account with access to the $TenantKey tenant" }
        Write-Info "Signing in to the $TenantKey tenant as $who. A browser window will open."
        Write-Info 'If the browser signs you in silently as the wrong account, sign out of that account or use a private window.'

        $result = Invoke-FabricBrowserLogin -TenantId $TenantId

        if ($result.Skipped) {
            # Fall back to the CLI's own menu, which needs a console and a keypress on the first entry.
            Write-Warn "$($result.Output) Falling back to the Fabric CLI sign-in menu."
            if (-not (Test-InteractiveConsole)) {
                throw "Interactive sign-in for '$TenantKey' needs a console, but this host's output is redirected. Run the script directly in the VS Code integrated terminal (PowerShell/pwsh profile), Windows Terminal, or a standalone PowerShell window - not the PowerShell Extension terminal, a debug session, or a piped command. To avoid interactive sign-in entirely, use -SourceAuthMode/-TargetAuthMode ServicePrincipal."
            }

            Write-Warn 'Choose "Interactive with a web browser" (the first entry) and press Enter.'
            $result = Invoke-FabCommand -Arguments $arguments.ToArray() -PassThroughConsole
        }
    }
    else {
        $result = Invoke-FabCommand -Arguments $arguments.ToArray() -MaxRetry 1

        if (-not $result.Succeeded -and $TenantId -and $result.Output -match '(?i)(unrecognized|unknown|unexpected)\s+(argument|option|flag)|no such option') {
            # Older Fabric CLI builds do not accept --tenant; retry without it rather than failing outright.
            Write-Warn 'This Fabric CLI build does not accept --tenant; retrying without it.'
            $fallback = @($arguments.ToArray() | Where-Object { $_ -ne '--tenant' -and $_ -ne $TenantId })
            $result = Invoke-FabCommand -Arguments $fallback -MaxRetry 1
        }
    }

    if (-not $result.Succeeded) {
        if ([string]::IsNullOrWhiteSpace($result.Output)) {
            throw "Fabric CLI sign-in failed for '$TenantKey' with exit code $($result.ExitCode). The reason was printed above."
        }

        throw "Fabric CLI sign-in failed for '$TenantKey': $($result.Output)"
    }

    $signedIn = Get-FabricSignedInAccount

    if ($Mode -eq 'Interactive' -and $Account) {
        if (-not $signedIn) {
            Write-Warn "Could not confirm the signed-in account for '$TenantKey'. Verify manually that it is '$Account'."
        }
        elseif ($signedIn -ne $Account) {
            throw "The '$TenantKey' session signed in as '$signedIn' but '$Account' was expected. Re-run with -ForceLogin and choose the correct account."
        }
    }

    Write-Ok "Signed in to the $TenantKey tenant$(if ($signedIn) { " as $signedIn" } else { '' })."
}

#endregion Fabric CLI

#region Discovery

function Get-FabricWorkspace {
    <#
    .SYNOPSIS
        Resolves a workspace by display name or GUID and returns its id and displayName.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory = $true)][string]$NameOrId
    )

    if ($NameOrId -as [guid]) {
        return Invoke-FabApi -Endpoint "workspaces/$NameOrId"
    }

    $workspaces = Invoke-FabApiCollection -Endpoint 'workspaces'
    $match = @($workspaces | Where-Object { $_.displayName -eq $NameOrId })

    if ($match.Count -eq 0) {
        throw "Workspace '$NameOrId' was not found, or the signed-in identity cannot see it."
    }
    if ($match.Count -gt 1) {
        throw "Workspace name '$NameOrId' is ambiguous ($($match.Count) matches). Use the workspace GUID instead."
    }

    return $match[0]
}

function Get-FabricFolderMap {
    <#
    .SYNOPSIS
        Returns a folder-id to slash-delimited folder path lookup for a workspace.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceId
    )

    $map = @{}

    try {
        $folders = Invoke-FabApiCollection -Endpoint "workspaces/$WorkspaceId/folders"
    }
    catch {
        Write-Warn "Could not enumerate workspace folders; treating every item as workspace root. $($_.Exception.Message)"
        return $map
    }

    $byId = @{}
    foreach ($folder in $folders) { $byId[$folder.id] = $folder }

    foreach ($folder in $folders) {
        $segments = [System.Collections.Generic.List[string]]::new()
        $cursor = $folder
        $guard = 0

        while ($null -ne $cursor -and $guard -lt 64) {
            $segments.Insert(0, $cursor.displayName)
            $parentId = $cursor.parentFolderId
            $cursor = if ($parentId -and $byId.ContainsKey($parentId)) { $byId[$parentId] } else { $null }
            $guard++
        }

        $map[$folder.id] = ($segments -join '/')
    }

    return $map
}

function Get-FabricItemInventory {
    <#
    .SYNOPSIS
        Lists every item in a workspace, annotated with its folder path.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceId,
        [Parameter(Mandatory = $true)][hashtable]$FolderMap
    )

    $items = Invoke-FabApiCollection -Endpoint "workspaces/$WorkspaceId/items"

    return @($items | ForEach-Object {
            $folderPath = ''
            if ($_.folderId -and $FolderMap.ContainsKey($_.folderId)) {
                $folderPath = $FolderMap[$_.folderId]
            }

            [pscustomobject]@{
                Id          = $_.id
                DisplayName = $_.displayName
                Type        = $_.type
                Description = $_.description
                FolderId    = $_.folderId
                FolderPath  = $folderPath
            }
        })
}

function Select-MigrationItem {
    <#
    .SYNOPSIS
        Applies the folder, name, type and exclusion filters to the workspace inventory.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Inventory,
        [Parameter(Mandatory = $true)][hashtable]$Settings
    )

    $selected = @($Inventory)

    $folderFilter = $(if ($null -ne $Settings.SourceFolder) { $Settings.SourceFolder } else { '' }).Trim('/', '\')
    if ($folderFilter) {
        $selected = @($selected | Where-Object {
                if ($Settings.Recurse) {
                    $_.FolderPath -eq $folderFilter -or $_.FolderPath -like "$folderFilter/*"
                }
                else {
                    $_.FolderPath -eq $folderFilter
                }
            })
    }

    $types = @($Settings.ItemType)
    if ($types -notcontains 'All') {
        $selected = @($selected | Where-Object {
                $current = $_.Type
                @($types | Where-Object { $_ -eq $current }).Count -gt 0
            })
    }

    if ($Settings.ItemName.Count -gt 0) {
        $selected = @($selected | Where-Object {
                $current = $_.DisplayName
                @($Settings.ItemName | Where-Object { $current -like $_ }).Count -gt 0
            })
    }

    if ($Settings.ExcludeItemName.Count -gt 0) {
        $selected = @($selected | Where-Object {
                $current = $_.DisplayName
                @($Settings.ExcludeItemName | Where-Object { $current -like $_ }).Count -eq 0
            })
    }

    return @($selected | Sort-Object FolderPath, Type, DisplayName)
}

#endregion Discovery

#region Paths

function Get-FabricItemPath {
    <#
    .SYNOPSIS
        Builds a Fabric CLI path such as /Workspace.Workspace/Folder.Folder/Item.Notebook.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Workspace,
        [Parameter(Mandatory = $false)][string]$FolderPath,
        [Parameter(Mandatory = $false)][string]$ItemDisplayName,
        [Parameter(Mandatory = $false)][string]$ItemTypeName
    )

    $segments = [System.Collections.Generic.List[string]]::new()
    $segments.Add("$Workspace.Workspace")

    if (-not [string]::IsNullOrWhiteSpace($FolderPath)) {
        foreach ($folder in $FolderPath.Trim('/').Split('/')) {
            if ($folder) { $segments.Add("$folder.Folder") }
        }
    }

    if ($ItemDisplayName) {
        $segments.Add("$ItemDisplayName.$ItemTypeName")
    }

    return '/' + ($segments -join '/')
}

function Get-TargetFolderPath {
    <#
    .SYNOPSIS
        Determines the destination folder path for an item based on the flattening strategy.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)][string]$SourceFolderPath,
        [Parameter(Mandatory = $true)][hashtable]$Settings
    )

    $target = $(if ($null -ne $Settings.TargetFolder) { $Settings.TargetFolder } else { '' }).Trim('/', '\')

    if (-not $Settings.PreserveFolderStructure) {
        return $target
    }

    $relative = $(if ($null -ne $SourceFolderPath) { $SourceFolderPath } else { '' }).Trim('/')
    $scope = $(if ($null -ne $Settings.SourceFolder) { $Settings.SourceFolder } else { '' }).Trim('/', '\')

    if ($scope -and $relative) {
        if ($relative -eq $scope) {
            $relative = ''
        }
        elseif ($relative.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase)) {
            $relative = $relative.Substring($scope.Length + 1)
        }
    }

    return (@($target, $relative) | Where-Object { $_ }) -join '/'
}

function ConvertTo-SafePathSegment {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $false)][string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) { return '_root' }

    $invalid = [System.IO.Path]::GetInvalidFileNameChars() + [char]'/' + [char]'\'
    $builder = [System.Text.StringBuilder]::new()

    foreach ($character in $Value.ToCharArray()) {
        $safeCharacter = if ($invalid -contains $character) { '_' } else { $character }
        [void]$builder.Append($safeCharacter)
    }

    return $builder.ToString()
}

#endregion Paths

#region Export

function Invoke-ExportPhase {
    <#
    .SYNOPSIS
        Exports the selected source items into the staging run folder and writes the manifest.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $true)][string]$RunPath
    )

    Write-Step "Export phase - source tenant"

    Connect-FabricTenant -TenantKey 'source' `
        -TenantId $Settings.SourceTenantId `
        -ClientId $Settings.SourceClientId `
        -ClientSecret $env:FABRIC_SOURCE_CLIENT_SECRET `
        -Account $Settings.SourceAccount `
        -Mode $Settings.SourceAuthMode `
        -TokenStoreRoot (Join-Path $RunPath '.fabconfig') `
        -Force:$Settings.ForceLogin

    $workspace = Get-FabricWorkspace -NameOrId $Settings.SourceWorkspace
    Write-Ok "Source workspace '$($workspace.displayName)' ($($workspace.id))."

    $folderMap = Get-FabricFolderMap -WorkspaceId $workspace.id
    $inventory = Get-FabricItemInventory -WorkspaceId $workspace.id -FolderMap $folderMap
    Write-Info "Workspace contains $($inventory.Count) item(s)."

    $selected = Select-MigrationItem -Inventory $inventory -Settings $Settings
    Write-Info "Filters selected $($selected.Count) item(s)."

    if ($selected.Count -eq 0) {
        throw 'No items matched the supplied filters. Review SourceFolder, ItemName and ItemType.'
    }

    $exportRoot = Join-Path $RunPath 'items'
    New-Item -Path $exportRoot -ItemType Directory -Force -WhatIf:$false | Out-Null

    $records = [System.Collections.Generic.List[object]]::new()

    foreach ($item in $selected) {
        $sourcePath = Get-FabricItemPath -Workspace $workspace.displayName `
            -FolderPath $item.FolderPath `
            -ItemDisplayName $item.DisplayName `
            -ItemTypeName $item.Type

        $record = [ordered]@{
            id               = $item.Id
            displayName      = $item.DisplayName
            type             = $item.Type
            sourceFolderPath = $item.FolderPath
            sourcePath       = $sourcePath
            targetFolderPath = Get-TargetFolderPath -SourceFolderPath $item.FolderPath -Settings $Settings
            exportPath       = $null
            exportStatus     = 'Pending'
            exportMessage    = $null
            importStatus     = 'Pending'
            importMessage    = $null
            dataSourceReferences = @()
        }

        if ($Settings.UnsupportedTypes -contains $item.Type) {
            if ($Settings.SkipUnsupportedTypes) {
                $record.exportStatus = 'Skipped'
                $record.exportMessage = "Item type '$($item.Type)' has no exportable definition."
                Write-Warn "Skipped $sourcePath - type has no exportable definition."
                $records.Add([pscustomobject]$record)
                continue
            }

            Write-Warn "$($item.Type) items usually have no exportable definition; attempting anyway."
        }

        if (-not $PSCmdlet.ShouldProcess($sourcePath, 'Export item definition')) {
            $record.exportStatus = 'WhatIf'
            $records.Add([pscustomobject]$record)
            continue
        }

        $destination = Join-Path $exportRoot (ConvertTo-SafePathSegment -Value $item.FolderPath)
        New-Item -Path $destination -ItemType Directory -Force -WhatIf:$false | Out-Null

        $result = Invoke-FabDefinitionCommand -Operation export -FabricPath $sourcePath -LocalPath $destination -MaxRetry $Settings.MaxRetry

        if ($result.Succeeded) {
            $produced = Resolve-ExportedDefinition -Destination $destination -DisplayName $item.DisplayName -TypeName $item.Type
            if ($produced) {
                $record.exportPath = [System.IO.Path]::GetRelativePath($RunPath, $produced)
                $record.exportStatus = 'Succeeded'
                if ($item.Type -eq 'SemanticModel' -and
                    ($Settings.AutoRemapReferences -or $Settings.RequireSemanticModelBindings -or $Settings.SemanticModelBindings.Count -gt 0)) {
                    try {
                        $record.dataSourceReferences = @(Invoke-FabApiCollection -Endpoint "workspaces/$($workspace.id)/items/$($item.Id)/connections")
                    }
                    catch {
                        $record.exportStatus = 'Failed'
                        $record.exportMessage = "Could not discover semantic model connections: $($_.Exception.Message)"
                        Write-Fail $record.exportMessage
                        $records.Add([pscustomobject]$record)
                        if (-not $Settings.ContinueOnError) {
                            Write-MigrationManifest -RunPath $RunPath -Settings $Settings -Workspace $workspace -Records $records | Out-Null
                            throw $record.exportMessage
                        }
                        continue
                    }
                }
                Write-Ok "Exported $sourcePath"
            }
            else {
                $record.exportStatus = 'Failed'
                $record.exportMessage = 'The Fabric CLI reported success but no definition folder was produced.'
                Write-Fail "Exported $sourcePath but no definition folder was found."
            }
        }
        else {
            $record.exportStatus = 'Failed'
            $record.exportMessage = $result.Output
            Write-Fail "Export failed for $sourcePath - $($result.Output)"

            if (-not $Settings.ContinueOnError) {
                $records.Add([pscustomobject]$record)
                Write-MigrationManifest -RunPath $RunPath -Settings $Settings -Workspace $workspace -Records $records
                throw "Export failed for '$sourcePath'. Re-run with -ContinueOnError to process the remaining items."
            }
        }

        $records.Add([pscustomobject]$record)
    }

    if ($Settings.AutoRemapReferences) {
        Export-PromotionReference -Settings $Settings -Workspace $workspace -Records @($records) -RunPath $RunPath
    }
    $manifest = Write-MigrationManifest -RunPath $RunPath -Settings $Settings -Workspace $workspace -Records $records
    Write-Ok "Manifest written to $($manifest.Path)"
    Write-Info "Exported definitions: $exportRoot"

    return $manifest
}

function Resolve-ExportedDefinition {
    <#
    .SYNOPSIS
        Finds the definition folder the Fabric CLI produced for an exported item.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][string]$DisplayName,
        [Parameter(Mandatory = $true)][string]$TypeName
    )

    $expected = Join-Path $Destination "$DisplayName.$TypeName"
    if (Test-Path -Path $expected) { return (Resolve-Path -Path $expected).Path }

    if (Test-Path -Path (Join-Path $Destination '.platform')) {
        return (Resolve-Path -Path $Destination).Path
    }

    $candidate = Get-ChildItem -Path $Destination -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "$DisplayName*" } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1

    if ($candidate) { return $candidate.FullName }
    return $null
}

function Write-MigrationManifest {
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][string]$RunPath,
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $false)][object]$Workspace,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Records
    )

    $manifest = [ordered]@{
        schemaVersion = '1.0'
        runId         = $script:RunId
        generatedUtc  = (Get-Date).ToUniversalTime().ToString('o')
        source        = [ordered]@{
            tenantId    = $Settings.SourceTenantId
            workspace   = if ($Workspace) { $Workspace.displayName } else { $Settings.SourceWorkspace }
            workspaceId = if ($Workspace) { $Workspace.id } else { $null }
            folder      = $Settings.SourceFolder
            recurse     = [bool]$Settings.Recurse
        }
        target        = [ordered]@{
            tenantId                = $Settings.TargetTenantId
            workspace               = $Settings.TargetWorkspace
            folder                  = $Settings.TargetFolder
            account                 = $Settings.TargetAccount
            preserveFolderStructure = [bool]$Settings.PreserveFolderStructure
        }
        selection     = [ordered]@{
            itemNames        = $Settings.ItemName
            itemTypes        = $Settings.ItemType
            excludeItemNames = $Settings.ExcludeItemName
        }
        items         = @($Records)
    }

    $path = Join-Path $RunPath 'manifest.json'
    $manifest | ConvertTo-Json -Depth 32 | Set-Content -Path $path -Encoding UTF8 -WhatIf:$false

    return @{ Path = $path; Manifest = $manifest }
}

#endregion Export

#region Import

function Get-PromotionWorkspaceMapping {
    <#
    .SYNOPSIS
        Returns the default promotion workspace pair plus explicit data workspace overrides.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([hashtable]$Settings)

    $mappings = @($Settings.WorkspaceMappings)
    foreach ($mapping in $mappings) {
        if (-not $mapping.sourceWorkspace -or -not $mapping.targetWorkspace) {
            throw 'Each workspaceMappings entry requires sourceWorkspace and targetWorkspace.'
        }
        foreach ($item in @($mapping.itemMappings | Where-Object { $null -ne $_ })) {
            if ($item.type -notin @('Lakehouse', 'Warehouse') -or -not $item.sourceName -or -not $item.targetName) {
                throw 'Each itemMappings entry requires type (Lakehouse or Warehouse), sourceName and targetName.'
            }
        }
    }
    if (@($mappings | Where-Object { $_.sourceWorkspace -eq $Settings.SourceWorkspace }).Count -eq 0) {
        $mappings += [pscustomobject]@{
            sourceWorkspace = $Settings.SourceWorkspace; targetWorkspace = $Settings.TargetWorkspace; itemMappings = @()
        }
    }
    foreach ($group in @($mappings | Group-Object sourceWorkspace)) {
        if ($group.Count -ne 1) { throw "Duplicate source workspace mapping '$($group.Name)'." }
    }
    return $mappings
}

function Get-FabricDataSourceInventory {
    <#
    .SYNOPSIS
        Discovers lakehouse and warehouse identities, OneLake URLs and SQL endpoints.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([object]$Workspace)

    foreach ($item in @(Get-FabricItemInventory -WorkspaceId $Workspace.id -FolderMap @{} |
            Where-Object { $_.Type -in @('Lakehouse', 'Warehouse') })) {
        $route = if ($item.Type -eq 'Lakehouse') { 'lakehouses' } else { 'warehouses' }
        $detail = Invoke-FabApi -Endpoint "workspaces/$($Workspace.id)/$route/$($item.Id)"
        $sql = $detail.properties.sqlEndpointProperties
        [pscustomobject]@{
            workspaceId = $Workspace.id; workspaceName = $Workspace.displayName
            name = $item.DisplayName; type = $item.Type; itemId = $item.Id
            sqlEndpointId = if ($sql) { $sql.id } else { $item.Id }
            sqlConnectionString = if ($sql) { $sql.connectionString } else { $detail.properties.connectionString }
            oneLakeUrl = "https://onelake.dfs.fabric.microsoft.com/$($Workspace.id)/$($item.Id)"
            namedOneLakeUrl = "https://onelake.dfs.fabric.microsoft.com/$($Workspace.displayName)/$($item.DisplayName).$($item.Type)"
        }
    }
}

function Export-PromotionReference {
    <#
    .SYNOPSIS
        Saves referenced data item identities while still authenticated to the source tenant.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param([hashtable]$Settings, [object]$Workspace, [object[]]$Records, [string]$RunPath)

    $texts = [System.Collections.Generic.List[string]]::new()
    foreach ($record in @($Records | Where-Object { $_.exportStatus -eq 'Succeeded' })) {
        $texts.Add(($record.dataSourceReferences | ConvertTo-Json -Depth 32))
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path $RunPath $record.exportPath) -File -Recurse) {
            $texts.Add([System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($file.FullName)))
        }
    }
    $references = $texts -join "`n"
    $snapshots = @()
    foreach ($mapping in @(Get-PromotionWorkspaceMapping -Settings $Settings)) {
        $dataWorkspace = if ($mapping.sourceWorkspace -in @($Workspace.id, $Workspace.displayName)) {
            $Workspace
        }
        else { Get-FabricWorkspace -NameOrId $mapping.sourceWorkspace }
        $items = @(Get-FabricDataSourceInventory -Workspace $dataWorkspace | Where-Object {
                $item = $_
                $identityMatch = @(@($item.itemId, $item.sqlEndpointId, $item.namedOneLakeUrl,
                    $item.namedOneLakeUrl.Replace(' ', '%20')) |
                    Where-Object { $_ -and $references.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0
                $sqlNameMatch = $false
                if ($item.sqlConnectionString) {
                    $sqlPattern = '(?:Sql\.Database|OneLake\.SqlAnalytics)\(\s*\\?"' +
                        [regex]::Escape($item.sqlConnectionString) + '\\?"\s*,\s*\\?"' +
                        [regex]::Escape($item.name) + '\\?"'
                    $sqlNameMatch = $references.IndexOf("$($item.sqlConnectionString);$($item.name)", [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                        [regex]::IsMatch($references, $sqlPattern, 'IgnoreCase')
                }
                $identityMatch -or $sqlNameMatch
            })
        $snapshots += [pscustomobject]@{
            sourceWorkspace = $mapping.sourceWorkspace
            workspaceId = $dataWorkspace.id; workspaceName = $dataWorkspace.displayName; items = $items
        }
    }
    @{ workspaces = $snapshots } | ConvertTo-Json -Depth 32 |
        Set-Content -LiteralPath (Join-Path $RunPath 'source-references.json') -Encoding UTF8 -WhatIf:$false
}

function Resolve-PromotionReference {
    <#
    .SYNOPSIS
        Resolves discovered source dependencies to unique target workspace/type/name matches.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [hashtable]$Settings,
        [string]$RunPath,
        [System.Collections.Generic.List[object]]$SummaryRows
    )

    $path = Join-Path $RunPath 'source-references.json'
    if (-not (Test-Path -LiteralPath $path)) {
        throw 'Automatic remapping needs source-references.json. Re-run Export with autoRemapReferences enabled.'
    }
    $snapshot = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json -Depth 32
    $mappings = @(Get-PromotionWorkspaceMapping -Settings $Settings)
    $map = @{}
    foreach ($sourceWorkspace in $snapshot.workspaces) {
        $mapping = @($mappings | Where-Object { $_.sourceWorkspace -eq $sourceWorkspace.sourceWorkspace })
        if ($mapping.Count -ne 1) {
            throw "Configure workspaceMappings for source workspace '$($sourceWorkspace.workspaceName)' before import."
        }
        $targetWorkspace = Get-FabricWorkspace -NameOrId $mapping[0].targetWorkspace
        $map[$sourceWorkspace.workspaceId] = $targetWorkspace.id
        if ($null -ne $SummaryRows) {
            $SummaryRows.Add([pscustomobject]@{
                Category = 'Workspace'; ModelName = $null; SourceWorkspace = $sourceWorkspace.workspaceName; SourceWorkspaceId = $sourceWorkspace.workspaceId
                SourceName = $sourceWorkspace.workspaceName; SourceId = $sourceWorkspace.workspaceId
                TargetWorkspace = $targetWorkspace.displayName; TargetWorkspaceId = $targetWorkspace.id
                TargetName = $targetWorkspace.displayName; TargetId = $targetWorkspace.id
                SourceValue = $sourceWorkspace.workspaceId; TargetValue = $targetWorkspace.id; Status = 'Resolved'
            })
        }
        $targets = @(Get-FabricDataSourceInventory -Workspace $targetWorkspace)
        foreach ($source in $sourceWorkspace.items) {
            $rename = @($mapping[0].itemMappings | Where-Object {
                    $_.type -eq $source.type -and $_.sourceName -ceq $source.name
                })
            if ($rename.Count -gt 1) { throw "Duplicate itemMappings for '$($source.name)' [$($source.type)]." }
            $name = if ($rename.Count -eq 1) { $rename[0].targetName } else { $source.name }
            $match = @($targets | Where-Object { $_.type -eq $source.type -and $_.name -ceq $name })
            if ($match.Count -ne 1) {
                throw "Expected one target '$name' [$($source.type)] in '$($targetWorkspace.displayName)'; found $($match.Count). Create it or correct workspaceMappings/itemMappings."
            }
            $target = $match[0]
            foreach ($property in @('itemId', 'sqlEndpointId', 'sqlConnectionString', 'namedOneLakeUrl')) {
                if (-not $source.$property) { continue }
                if (-not $target.$property) { throw "Target '$name' has no $property. Its endpoint may not be ready." }
                $key = [string]$source.$property
                $value = [string]$target.$property
                if ($Settings.ReferenceMap.ContainsKey($key)) { $value = $Settings.ReferenceMap[$key] }
                if ($map.ContainsKey($key) -and $map[$key] -cne $value) {
                    throw "Conflicting automatic mapping for '$key'. Disable autoRemapReferences and configure an explicit referenceMap instead."
                }
                $map[$key] = $value
                if ($property -eq 'namedOneLakeUrl') {
                    $map[$key.Replace(' ', '%20')] = $value.Replace(' ', '%20')
                }
            }
            if ($source.sqlConnectionString -and $target.sqlConnectionString) {
                $map["$($source.sqlConnectionString);$($source.name)"] = "$($map[$source.sqlConnectionString]);$($target.name)"
            }
            if ($null -ne $SummaryRows) {
                foreach ($property in @('itemId', 'sqlEndpointId', 'sqlConnectionString', 'namedOneLakeUrl')) {
                    if (-not $source.$property) { continue }
                    $SummaryRows.Add([pscustomobject]@{
                        Category = "$($source.type).$property"; ModelName = $null
                        SourceWorkspace = $sourceWorkspace.workspaceName; SourceWorkspaceId = $sourceWorkspace.workspaceId
                        SourceName = $source.name; SourceId = if ($property -eq 'sqlEndpointId') { $source.sqlEndpointId } else { $source.itemId }
                        TargetWorkspace = $targetWorkspace.displayName; TargetWorkspaceId = $targetWorkspace.id
                        TargetName = if ($map[$source.itemId] -eq $target.itemId) { $target.name } else { $null }
                        TargetId = if ($property -eq 'sqlEndpointId') { $map[$source.sqlEndpointId] } else { $map[$source.itemId] }
                        SourceValue = $source.$property; TargetValue = $map[$source.$property]; Status = 'Resolved'
                    })
                }
            }
            Write-Info "Resolved $($sourceWorkspace.workspaceName)/$($source.name) -> $($targetWorkspace.displayName)/$name [$($source.type)]"
        }
    }
    foreach ($key in $Settings.ReferenceMap.Keys) {
        $map[$key] = $Settings.ReferenceMap[$key]
        if ($null -ne $SummaryRows) {
            $SummaryRows.Add([pscustomobject]@{
                Category = 'ExplicitReference'; ModelName = $null; SourceWorkspace = $null; SourceWorkspaceId = $null
                SourceName = $null; SourceId = if ($key -as [guid]) { $key } else { $null }
                TargetWorkspace = $null; TargetWorkspaceId = $null; TargetName = $null
                TargetId = if ($map[$key] -as [guid]) { $map[$key] } else { $null }
                SourceValue = $key; TargetValue = $map[$key]; Status = 'Configured'
            })
        }
    }
    if ($null -ne $SummaryRows) {
        foreach ($row in $SummaryRows) {
            if ($map.ContainsKey([string]$row.SourceValue)) {
                $row.TargetValue = $map[$row.SourceValue]
                if ($row.SourceValue -eq $row.SourceId -and $row.TargetId -ne $row.TargetValue) {
                    $row.TargetId = $row.TargetValue
                    $row.TargetName = $null
                }
            }
        }
    }
    return $map
}

function ConvertTo-RemappedText {
    <#
    .SYNOPSIS
        Replaces literal references once, longest first, without cascading or interpreting dollar signs.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Text, [hashtable]$Map)

    if ($Map.Count -eq 0) { return $Text }
    $literalPattern = (@($Map.Keys | Sort-Object { $_.Length } -Descending | ForEach-Object { [regex]::Escape($_) }) -join '|')
    $literalReplacement = [System.Text.RegularExpressions.MatchEvaluator]{
            param($match)
            return [string]$Map[$match.Value]
        }
    # M expressions occur as plain TMDL or as escaped JSON strings.
    $connectorPattern = '(?:Sql\.Database|OneLake\.SqlAnalytics)\(\s*(?<quote>\\?")(?<host>[^"\\]+)\k<quote>\s*,\s*\k<quote>(?<catalog>[^"\\]+)\k<quote>'
    return [regex]::Replace($Text, "$connectorPattern|$literalPattern", [System.Text.RegularExpressions.MatchEvaluator]{
            param($match)
            if ($match.Groups['host'].Success) {
                $hostGroup = $match.Groups['host']
                $catalogGroup = $match.Groups['catalog']
                $key = "$($hostGroup.Value);$($catalogGroup.Value)"
                if ($Map.ContainsKey($key)) {
                    $parts = $Map[$key] -split ';', 2
                    $hostOffset = $hostGroup.Index - $match.Index
                    $catalogOffset = $catalogGroup.Index - $match.Index
                    return $match.Value.Substring(0, $hostOffset) + $parts[0] +
                        $match.Value.Substring($hostOffset + $hostGroup.Length, $catalogOffset - $hostOffset - $hostGroup.Length) +
                        $parts[1] + $match.Value.Substring($catalogOffset + $catalogGroup.Length)
                }
                return [regex]::Replace($match.Value, $literalPattern, $literalReplacement, 'IgnoreCase')
            }
            return [string]$Map[$match.Value]
        }, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Resolve-PromotionBinding {
    <#
    .SYNOPSIS
        Matches remapped source paths to accessible target connections, preserving explicit bindings and SSO.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([hashtable]$Settings, [object[]]$Records, [hashtable]$Map)

    $bindings = @($Settings.SemanticModelBindings)
    $connections = $null
    foreach ($model in @($Records | Where-Object { $_.type -eq 'SemanticModel' -and $_.exportStatus -eq 'Succeeded' })) {
        if (@($bindings | Where-Object { $_.modelName -ceq $model.displayName }).Count -gt 0) { continue }
        if (@($model.dataSourceReferences).Count -eq 0) {
            throw "No source connections discovered for '$($model.displayName)'. Configure semanticModelBindings explicitly."
        }
        foreach ($reference in $model.dataSourceReferences) {
            $type = $reference.connectionDetails.type
            if (-not $type -or [string]::IsNullOrWhiteSpace($reference.connectionDetails.path)) {
                throw "Source connection details are incomplete for '$($model.displayName)'. Configure semanticModelBindings explicitly."
            }
            $path = ConvertTo-RemappedText -Text $reference.connectionDetails.path -Map $Map
            if ($path -ceq $reference.connectionDetails.path -and
                $path -match '(?i)(onelake\.(dfs|blob)\.fabric\.microsoft\.com|datawarehouse\.fabric\.microsoft\.com)') {
                throw "Fabric data source for '$($model.displayName)' was not remapped. Configure its data workspace in workspaceMappings or supply referenceMap and semanticModelBindings explicitly."
            }
            $binding = [pscustomobject]@{
                modelName = $model.displayName; connectivityType = $reference.connectivityType
                connectionDetails = [pscustomobject]@{ type = $type; path = $path }
                sourceConnectionId = $reference.id; sourceConnectionName = $reference.displayName
                sourceConnectionPath = $reference.connectionDetails.path
            }
            if ($reference.connectivityType -ne 'Automatic') {
                if ($null -eq $connections) { $connections = @(Invoke-FabApiCollection -Endpoint 'connections') }
                $match = @($connections | Where-Object {
                        $_.connectionDetails.type -ceq $type -and $_.connectionDetails.path -ceq $path -and
                        $_.connectivityType -ceq $reference.connectivityType
                    })
                if ($match.Count -ne 1) {
                    throw "Expected one accessible target connection for '$($model.displayName)' ($type / $path); found $($match.Count). Configure semanticModelBindings explicitly."
                }
                $binding | Add-Member -NotePropertyName connectionId -NotePropertyValue $match[0].id
                $binding | Add-Member -NotePropertyName connectionName -NotePropertyValue $match[0].displayName
            }
            $bindings += $binding
        }
    }
    return $bindings
}

function New-FabricFolderPath {
    <#
    .SYNOPSIS
        Creates each missing level of a target workspace folder path.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)][string]$Workspace,
        [Parameter(Mandatory = $true)][string]$FolderPath,
        [Parameter(Mandatory = $true)][int]$MaxRetry
    )

    $accumulated = @()

    foreach ($segment in $FolderPath.Trim('/').Split('/')) {
        if (-not $segment) { continue }

        $accumulated += $segment
        $path = Get-FabricItemPath -Workspace $Workspace -FolderPath ($accumulated -join '/')

        if ($script:CreatedFolders -contains $path) { continue }
        $script:CreatedFolders += $path

        if (-not $PSCmdlet.ShouldProcess($path, 'Create workspace folder')) { continue }

        $result = Invoke-FabCommand -Arguments @('mkdir', $path) -MaxRetry $MaxRetry

        if ($result.Succeeded) {
            Write-Ok "Created folder $path"
        }
        elseif ($result.Output -match '(?i)already\s+exists') {
            Write-Verbose "Folder already exists: $path"
        }
        else {
            throw "Could not create target folder '$path': $($result.Output)"
        }
    }
}

#region Reference remapping

$script:GuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
$script:EmptyGuid = '00000000-0000-0000-0000-000000000000'

# JSON properties that hold a pointer to another Fabric object. Every other GUID in a definition is
# internal bookkeeping, such as semantic model lineage tags, and must not be reported or rewritten.
$script:ReferenceProperties = @(
    'connection', 'connectionId', 'notebookId', 'pipelineId', 'artifactId',
    'datasetId', 'referenceName', 'default_lakehouse', 'objectId', 'dataflowId'
)

# Warehouse and SQL endpoints are baked in as hostnames, not GUIDs, so a GUID scan never sees them.
$script:EndpointPattern = '"endpoint"\s*:\s*"([^"]+)"'

function Test-SemanticModelBindingConfiguration {
    <#
    .SYNOPSIS
        Validates explicit connection bindings before importing any items.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Records
    )

    $bindings = @($Settings.SemanticModelBindings | Where-Object { $null -ne $_ })
    foreach ($binding in $bindings) {
        if (-not $binding.modelName -or -not $binding.connectionDetails.type -or
            [string]::IsNullOrWhiteSpace($binding.connectionDetails.path)) {
            throw 'Each semanticModelBindings entry needs modelName and the post-remap connectionDetails.type and path.'
        }
        if ($binding.connectivityType -notin @('ShareableCloud', 'PersonalCloud', 'OnPremisesGateway',
                'OnPremisesGatewayPersonal', 'VirtualNetworkGateway', 'StreamingVirtualNetworkGateway', 'Automatic')) {
            throw "Unsupported connectivityType for '$($binding.modelName)'. Use an explicit supported connection type or Automatic."
        }
        if ($binding.connectivityType -ne 'Automatic' -and
            [string]$binding.connectionId -notmatch "^$($script:GuidPattern)$") {
            throw "A valid target connectionId is required for '$($binding.modelName)'."
        }
        if ($binding.connectivityType -eq 'Automatic' -and $binding.connectionId) {
            throw "Automatic binding for '$($binding.modelName)' must omit connectionId."
        }
    }

    foreach ($model in @($Records | Where-Object { $_.type -eq 'SemanticModel' -and $_.exportStatus -eq 'Succeeded' })) {
        $configured = @($bindings | Where-Object { $_.modelName -ceq $model.displayName })
        if ($Settings.RequireSemanticModelBindings -and $configured.Count -eq 0) {
            throw "No semanticModelBindings configured for '$($model.displayName)'. Discover and configure its target data sources before importing."
        }
        if ($configured.Count -gt 0) {
            $sameName = @($Records | Where-Object { $_.type -eq 'SemanticModel' -and $_.displayName -ceq $model.displayName })
            if ($sameName.Count -gt 1) {
                throw "Multiple semantic models named '$($model.displayName)' were selected. Scope the export to one source folder."
            }
            $keys = @($configured | ForEach-Object { "$($_.connectionDetails.type)`n$($_.connectionDetails.path)" })
            $unique = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($key in $keys) {
                if (-not $unique.Add($key)) {
                    throw "Duplicate data source binding for '$($model.displayName)'. Configure one entry per data source reference."
                }
            }
        }
    }
}

function Set-SemanticModelConnectionBinding {
    <#
    .SYNOPSIS
        Binds every configured data source and verifies the resulting Fabric connections.
    .DESCRIPTION
        Binding selects credentials, not a new data location. Definitions must already point to the
        target source through referenceMap. Exact path matching prevents binding a stale dev source.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([void])]
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceId,
        [Parameter(Mandatory = $true)][string]$ModelId,
        [Parameter(Mandatory = $true)][object[]]$Bindings,
        [Parameter(Mandatory = $false)][int]$MaxRetry = 3
    )

    $endpoint = "workspaces/$WorkspaceId/items/$ModelId/connections"
    $references = @(Invoke-FabApiCollection -Endpoint $endpoint)
    if ($references.Count -ne $Bindings.Count) {
        throw "Model '$ModelId' has $($references.Count) data sources but $($Bindings.Count) bindings. Configure every data source."
    }
    $connections = @()
    if (@($Bindings | Where-Object { $_.connectivityType -ne 'Automatic' }).Count -gt 0) {
        $connections = @(Invoke-FabApiCollection -Endpoint 'connections')
    }

    # Validate the entire plan before the first binding request.
    foreach ($binding in $Bindings) {
        $details = $binding.connectionDetails
        $matched = @($references | Where-Object {
                $_.connectionDetails.type -ceq $details.type -and $_.connectionDetails.path -ceq $details.path
            })
        if ($matched.Count -ne 1) {
            throw "Target model data source '$($details.type):$($details.path)' was not uniquely found. Fix referenceMap before binding."
        }
        if ($binding.connectivityType -ne 'Automatic') {
            $target = @($connections | Where-Object {
                    $_.id -eq $binding.connectionId -and $_.connectivityType -ceq $binding.connectivityType -and
                    $_.connectionDetails.type -ceq $details.type -and $_.connectionDetails.path -ceq $details.path
                })
            if ($target.Count -ne 1) {
                throw "Target connection '$($binding.connectionId)' is inaccessible or does not match the configured type, path and connectivityType."
            }
        }
    }

    $changed = $false
    foreach ($binding in $Bindings) {
        $details = $binding.connectionDetails
        $request = @{
            connectivityType = $binding.connectivityType
            connectionDetails = @{ type = $details.type; path = $details.path }
        }
        if ($binding.connectivityType -ne 'Automatic') { $request.id = $binding.connectionId }
        if ($PSCmdlet.ShouldProcess("$ModelId / $($details.path)", 'Bind semantic model connection')) {
            Invoke-FabApi -Endpoint "workspaces/$WorkspaceId/semanticModels/$ModelId/bindConnection" `
                -Method post -Body @{ connectionBinding = $request } -MaxRetry $MaxRetry | Out-Null
            $changed = $true
        }
    }
    if (-not $changed) { return }

    $verified = @(Invoke-FabApiCollection -Endpoint $endpoint)
    foreach ($binding in $Bindings) {
        $matched = @($verified | Where-Object {
                $_.connectionDetails.type -ceq $binding.connectionDetails.type -and
                $_.connectionDetails.path -ceq $binding.connectionDetails.path -and
                $_.connectivityType -ceq $binding.connectivityType -and
                ($binding.connectivityType -eq 'Automatic' -or $_.id -eq $binding.connectionId)
            })
        if ($matched.Count -ne 1) {
            throw "Connection binding verification failed for '$($binding.connectionDetails.path)' in model '$ModelId'."
        }
    }
}

function Get-DefinitionGuid {
    <#
    .SYNOPSIS
        Returns every distinct GUID embedded in an exported item definition.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($file in (Get-ChildItem -Path $Path -File -Recurse -ErrorAction SilentlyContinue)) {
        # Latin1 round-trips every byte, so a definition holding binary parts is still searchable.
        $text = [System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($file.FullName))

        foreach ($match in [regex]::Matches($text, $script:GuidPattern)) {
            $value = $match.Value.ToLowerInvariant()
            if ($value -ne $script:EmptyGuid) { [void]$found.Add($value) }
        }
    }

    return @($found)
}

function New-RemappedDefinition {
    <#
    .SYNOPSIS
        Copies an exported definition and rewrites the source-tenant GUIDs it references.
    .DESCRIPTION
        Source and target GUIDs are both canonical 36-character strings, so the substitution is
        byte-for-byte. That keeps every other byte of the definition untouched, including the binary
        parts some item types carry.
        For version 2 report bindings with a mapped model, the connection string is reduced to
        semanticmodelid so the source workspace and catalog do not survive the cross-tenant import.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [Parameter(Mandatory = $true)][hashtable]$Map
    )

    if (Test-Path -Path $DestinationPath) {
        Remove-Item -Path $DestinationPath -Recurse -Force -WhatIf:$false
    }

    Copy-Item -Path $SourcePath -Destination $DestinationPath -Recurse -Force -WhatIf:$false

    $applied = @{}

    foreach ($file in (Get-ChildItem -Path $DestinationPath -File -Recurse)) {
        $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
        $text = [System.Text.Encoding]::Latin1.GetString($bytes)
        $updated = $text

        $byteMap = @{}
        foreach ($sourceId in $Map.Keys) {
            $key = [System.Text.Encoding]::Latin1.GetString([System.Text.Encoding]::UTF8.GetBytes($sourceId))
            $byteMap[$key] = [System.Text.Encoding]::Latin1.GetString([System.Text.Encoding]::UTF8.GetBytes([string]$Map[$sourceId]))
            if ($text.IndexOf($key, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $applied[$sourceId] = $Map[$sourceId]
            }
        }
        $updated = ConvertTo-RemappedText -Text $text -Map $byteMap

        if ($file.Name -eq 'definition.pbir' -and $updated -ne $text) {
            $definition = [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json -AsHashtable
            if ($definition['$schema'] -like '*/definitionProperties/2.0.0/schema.json') {
                $connection = $definition.datasetReference.byConnection
                $binding = [regex]::Match([string]$connection.connectionString,
                    '(?i)(?:^|;)\s*semanticmodelid\s*=\s*(' + $script:GuidPattern + ')\s*(?:;|$)')
                if ($binding.Success -and $Map.ContainsKey($binding.Groups[1].Value)) {
                    $targetModelId = $Map[$binding.Groups[1].Value]
                    $remappedDefinition = [System.Text.Encoding]::UTF8.GetString(
                        [System.Text.Encoding]::Latin1.GetBytes($updated)) | ConvertFrom-Json -AsHashtable
                    $remappedDefinition.datasetReference.byConnection.connectionString = "semanticmodelid=$targetModelId"
                    [System.IO.File]::WriteAllText($file.FullName, ($remappedDefinition | ConvertTo-Json -Depth 100),
                        [System.Text.UTF8Encoding]::new($false))
                    continue
                }
            }
        }

        if ($updated -ne $text) {
            [System.IO.File]::WriteAllBytes($file.FullName, [System.Text.Encoding]::Latin1.GetBytes($updated))
        }
    }

    return $applied
}

function Get-DefinitionPath {
    <#
    .SYNOPSIS
        Resolves a record's exported definition folder, or $null when it has none.
    .DESCRIPTION
        Item types with no exportable definition carry a blank exportPath. Join-Path would turn that
        into the run root, so a caller would scan every file in the run and attribute all of it to one
        record. That fabricates dependency cycles and false 'used by' lists.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$RunPath,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyString()][string]$ExportPath
    )

    if ([string]::IsNullOrWhiteSpace($ExportPath)) { return $null }

    $path = Join-Path $RunPath $ExportPath
    if (Test-Path -Path $path) { return $path }
    return $null
}

function ConvertTo-PlainText {
    <#
    .SYNOPSIS
        Strips the Fabric CLI's markup and HTML entities from an error message.
    .DESCRIPTION
        The CLI renders errors for a console, so quotes arrive as &#x27; and colour hints as <grey> tags.
        Left alone they defeat any pattern match against the message text.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][AllowNull()][string]$Text
    )

    if ([string]::IsNullOrEmpty($Text)) { return $Text }

    $stripped = $Text -replace '</?[a-z]+>', ''
    return [System.Net.WebUtility]::HtmlDecode($stripped).Trim()
}

function Test-StaleBindingFailure {
    <#
    .SYNOPSIS
        True when an import failed on bindings the existing target item still holds.
    .DESCRIPTION
        A semantic model keeps its datasource bindings across an in-place update. When the target copy
        came from an earlier run that could not resolve every reference, saving the new definition
        re-resolves those old bindings and fails on a source-tenant GUID the new definition no longer
        contains. Nothing in the payload can clear it; the item has to be deleted and re-created.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message
    )

    return (($Message -match 'Dataset_Import_FailedToImportDataset') -or
        ($Message -match "Fabric artifact '$script:GuidPattern' is not found"))
}

function Get-RemediationHint {
    <#
    .SYNOPSIS
        Turns a Fabric import error into the specific action that clears it.
    .DESCRIPTION
        The API messages name a symptom, not a cause. A GUID in an 'invalid reference' error is a
        source-tenant ID, so resolving it against the manifest tells the operator what to create.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$AllItems
    )

    if ($Message -match 'does not have access to the connection') {
        return 'Grant the target account access to the connection in Manage connections and gateways, then map the source connection ID in behavior.referenceMap.'
    }

    if (Test-StaleBindingFailure -Message $Message) {
        return 'The existing target item still binds to source-tenant artifacts, which an in-place update cannot clear. Re-run with -Overwrite so it is deleted and re-created, or delete it in the portal first.'
    }

    if ($Message -match "invalid reference ['`"]?($script:GuidPattern)") {
        $guid = $Matches[1]
        $known = @($AllItems | Where-Object { $_.id -eq $guid }) | Select-Object -First 1

        if ($known) {
            return "References $($known.displayName) [$($known.type)], which is in this run but was not imported before this item. Re-run with -RetryFailed once that item succeeds."
        }

        return "Create the object behind $guid in the target workspace, then add `"$guid`": `"<targetId>`" to behavior.referenceMap."
    }

    if ($Message -match 'PowerBIEntityNotFound') {
        return 'The report is bound to a semantic model that does not exist yet in the target. Import the semantic model first, then retry the report.'
    }

    if ($Message -match 'RequestValidationFailed') {
        return 'The target rejected a reference inside the definition. Check the unresolved references listed above and map them in behavior.referenceMap.'
    }

    if ($Message -match 'UnknownError') {
        return 'Fabric gave no detail. This is usually an unmapped reference; run -Phase Reference and map anything reported as unresolved.'
    }

    if ($Message -match 'PrincipalDoesNotHaveRequiredPermission|Unauthorized|Forbidden') {
        return 'The target account lacks permission on the workspace. It needs at least Contributor.'
    }

    return 'Review the run folder report.json for the full API response.'
}

function Get-ImportOrder {
    <#
    .SYNOPSIS
        Orders records so an item is imported after the items it references.
    .DESCRIPTION
        A master pipeline referencing a child pipeline by ID only imports cleanly once the child
        exists in the target and its new ID is known, so dependencies have to go first.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)][object[]]$Records,
        [Parameter(Mandatory = $true)][hashtable]$GuidsById
    )

    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $Records) { [void]$ids.Add($record.id) }

    $ordered = [System.Collections.Generic.List[object]]::new()
    $placed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $remaining = [System.Collections.Generic.List[object]]::new($Records)

    while ($remaining.Count -gt 0) {
        $ready = @($remaining | Where-Object {
                $self = $_
                $dependencies = @($GuidsById[$self.id] | Where-Object { $ids.Contains($_) -and $_ -ne $self.id })
                @($dependencies | Where-Object { -not $placed.Contains($_) }).Count -eq 0
            })

        # A reference cycle cannot be ordered, so emit what is left and let the API sort it out.
        if ($ready.Count -eq 0) { $ready = @($remaining) }

        foreach ($record in $ready) {
            $ordered.Add($record)
            [void]$placed.Add($record.id)
            [void]$remaining.Remove($record)
        }
    }

    return $ordered.ToArray()
}

function Write-UnresolvedReference {
    <#
    .SYNOPSIS
        Reports cross-tenant references that no mapping can resolve, so the operator knows what to create by hand.
    .DESCRIPTION
        Definitions are full of GUIDs that are purely internal, such as semantic model lineage tags, so a
        blanket scan is meaningless. Only two classes actually break an import: a source item that is not
        part of this migration, and a connection, which is always tenant-scoped.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$GuidsById,
        [Parameter(Mandatory = $true)][hashtable]$Map,
        [Parameter(Mandatory = $true)][object[]]$Records,
        [Parameter(Mandatory = $true)][object[]]$AllItems,
        [Parameter(Mandatory = $true)][string]$RunPath
    )

    $pendingIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $Records) { [void]$pendingIds.Add($record.id) }

    $knownById = @{}
    foreach ($item in $AllItems) { $knownById[$item.id.ToLowerInvariant()] = $item }

    $unresolved = @{}
    $unresolvedHost = @{}

    function Add-Unresolved([string]$Guid, [string]$Label, [string]$User) {
        if ($Map.ContainsKey($Guid) -or $pendingIds.Contains($Guid)) { return }
        if (-not $unresolved.ContainsKey($Guid)) {
            $unresolved[$Guid] = @{ Label = $Label; Users = [System.Collections.Generic.List[string]]::new() }
        }
        if ($unresolved[$Guid].Users -notcontains $User) { $unresolved[$Guid].Users.Add($User) }
    }

    function Add-UnresolvedHost([string]$Endpoint, [string]$User) {
        if ($Map.ContainsKey($Endpoint)) { return }
        if (-not $unresolvedHost.ContainsKey($Endpoint)) {
            $unresolvedHost[$Endpoint] = [System.Collections.Generic.List[string]]::new()
        }
        if ($unresolvedHost[$Endpoint] -notcontains $User) { $unresolvedHost[$Endpoint].Add($User) }
    }

    foreach ($record in $Records) {
        # An item from the source workspace that this run is not importing, such as a skipped Lakehouse.
        foreach ($guid in $GuidsById[$record.id]) {
            if (-not $knownById.ContainsKey($guid)) { continue }
            $known = $knownById[$guid]
            Add-Unresolved $guid "$($known.displayName) [$($known.type)]" $record.displayName
        }

        # Anything sitting in a reference property is a real dependency, whether or not this run exports it.
        $path = Get-DefinitionPath -RunPath $RunPath -ExportPath $record.exportPath
        if (-not $path) { continue }

        $pattern = '"(' + ($script:ReferenceProperties -join '|') + ')"\s*:\s*"(' + $script:GuidPattern + ')"'

        foreach ($file in (Get-ChildItem -Path $path -File -Recurse -ErrorAction SilentlyContinue)) {
            $text = [System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($file.FullName))

            foreach ($match in [regex]::Matches($text, $pattern)) {
                $guid = $match.Groups[2].Value.ToLowerInvariant()
                $label = if ($knownById.ContainsKey($guid)) {
                    "$($knownById[$guid].displayName) [$($knownById[$guid].type)]"
                }
                else {
                    "$($match.Groups[1].Value) reference outside this migration"
                }
                Add-Unresolved $guid $label $record.displayName
            }

            foreach ($match in [regex]::Matches($text, $script:EndpointPattern)) {
                Add-UnresolvedHost $match.Groups[1].Value $record.displayName
            }
        }
    }

    if ($unresolvedHost.Count -gt 0) {
        Write-Warn "$($unresolvedHost.Count) endpoint hostname(s) still point at the source tenant:"

        foreach ($endpoint in ($unresolvedHost.Keys | Sort-Object)) {
            Write-Warn "  $endpoint"
            Write-Warn "      used by: $($unresolvedHost[$endpoint] -join ', ')"
        }

        Write-Warn 'Add "<sourceHost>": "<targetHost>" to behavior.referenceMap; it accepts any string, not just GUIDs.'
    }

    if ($unresolved.Count -eq 0) { return }

    Write-Warn "$($unresolved.Count) reference(s) point at objects that do not exist in the target tenant:"

    foreach ($guid in ($unresolved.Keys | Sort-Object)) {
        Write-Warn "  $guid  $($unresolved[$guid].Label)"
        Write-Warn "      used by: $($unresolved[$guid].Users -join ', ')"
    }

    Write-Warn 'Create each one in the target, add "<sourceId>": "<targetId>" to behavior.referenceMap, then re-run with -RetryFailed.'
}

#endregion Reference remapping

function Invoke-ImportPhase {
    <#
    .SYNOPSIS
        Imports every successfully exported item from the staging run folder into the target tenant.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $true)][string]$RunPath
    )

    Write-Step "Import phase - target tenant"

    $manifestPath = Join-Path $RunPath 'manifest.json'
    if (-not (Test-Path -Path $manifestPath)) {
        throw "No manifest.json found in '$RunPath'. Run the Export phase first, or point -StagingPath at a completed run folder."
    }

    $manifest = Get-Content -Path $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -Depth 32
    $records = @($manifest.items)

    # Retry reprocesses the failed subset only; every other record keeps the status it already has.
    $pending = $records

    # Import honours the same name filter as export so a retry can be aimed at a single item.
    if ($Settings.ItemName.Count -gt 0) {
        $pending = @($pending | Where-Object {
                $current = $_.displayName
                @($Settings.ItemName | Where-Object { $current -like $_ }).Count -gt 0
            })

        Write-Info "Name filter limits this phase to $($pending.Count) item(s)."
        Write-Warn 'Anything this item depends on must already exist in the target, or it will fail on an unresolved reference.'
    }

    if ($Settings.RetryFailed) {
        $pending = @($pending | Where-Object { $_.importStatus -in @('Failed', 'Blocked') })

        if ($pending.Count -eq 0) {
            Write-Ok 'No failed imports to retry.'
            return $records
        }

        Write-Info "Retrying $($pending.Count) failed import(s) from $RunPath"
        foreach ($retry in $pending) {
            $retry.importStatus = 'Pending'
            $retry.importMessage = $null
        }
    }

    if (-not $Settings.AutoRemapReferences) {
        Test-SemanticModelBindingConfiguration -Settings $Settings -Records $pending
    }

    # A standalone Import run inherits target settings from the manifest unless they were passed explicitly.
    if (-not $Settings.TargetWorkspace) { $Settings.TargetWorkspace = $manifest.target.workspace }
    if (-not $Settings.TargetTenantId) { $Settings.TargetTenantId = $manifest.target.tenantId }
    if (-not $Settings.TargetAccount) { $Settings.TargetAccount = $manifest.target.account }
    if (-not $Settings.SourceWorkspace) { $Settings.SourceWorkspace = $manifest.source.workspace }

    Test-MigrationSettings -Settings $Settings -Stage 'Import'

    Connect-FabricTenant -TenantKey 'target' `
        -TenantId $Settings.TargetTenantId `
        -ClientId $Settings.TargetClientId `
        -ClientSecret $env:FABRIC_TARGET_CLIENT_SECRET `
        -Account $Settings.TargetAccount `
        -Mode $Settings.TargetAuthMode `
        -TokenStoreRoot (Join-Path $RunPath '.fabconfig') `
        -Force:$Settings.ForceLogin

    $workspace = Get-FabricWorkspace -NameOrId $Settings.TargetWorkspace
    Write-Ok "Target workspace '$($workspace.displayName)' ($($workspace.id))."

    $manifest.target | Add-Member -NotePropertyName workspaceId -NotePropertyValue $workspace.id -Force
    $manifest.target.workspace = $workspace.displayName
    $resolvedReferences = $Settings.ReferenceMap
    $bindingSettings = $Settings.Clone()
    $bindingFailures = @{}
    if ($Settings.AutoRemapReferences) {
        $summaryRows = [System.Collections.Generic.List[object]]::new()
        $resolvedReferences = Resolve-PromotionReference -Settings $Settings -RunPath $RunPath -SummaryRows $summaryRows
        $manifest | Add-Member -NotePropertyName referenceMappings -NotePropertyValue @($summaryRows) -Force
        $bindingSettings.SemanticModelBindings = @()
        foreach ($model in @($pending | Where-Object { $_.type -eq 'SemanticModel' -and $_.exportStatus -eq 'Succeeded' })) {
            try {
                $modelSettings = $Settings.Clone()
                $modelSettings.SemanticModelBindings = @(
                    Resolve-PromotionBinding -Settings $Settings -Records @($model) -Map $resolvedReferences |
                        Where-Object { $_.modelName -ceq $model.displayName }
                )
                Test-SemanticModelBindingConfiguration -Settings $modelSettings -Records @($model)
                $bindingSettings.SemanticModelBindings += $modelSettings.SemanticModelBindings
            }
            catch {
                $model.importStatus = 'Failed'
                $model.importMessage = "Connection resolution failed: $($_.Exception.Message)"
                $model | Add-Member -NotePropertyName mappingBindings -NotePropertyValue @() -Force
                $model | Add-Member -NotePropertyName 'remediation' -NotePropertyValue 'Configure all target data source connections in semanticModelBindings, then retry failed imports.' -Force
                $bindingFailures[$model.id] = $model.importMessage
                Write-Fail "$($model.displayName) - $($model.importMessage)"
                $manifest.items = $records
                $manifest | ConvertTo-Json -Depth 32 | Set-Content -Path $manifestPath -Encoding UTF8 -WhatIf:$false
                if (-not $Settings.ContinueOnError) {
                    Write-MappingSummary -RunPath $RunPath -Manifest $manifest
                    throw
                }
            }
        }
        $ready = @($pending | Where-Object { -not $bindingFailures.ContainsKey($_.id) })
        Test-SemanticModelBindingConfiguration -Settings $bindingSettings -Records $ready
        @{
            referenceMap = $resolvedReferences
            semanticModelBindings = $bindingSettings.SemanticModelBindings
            bindingFailures = $bindingFailures
        } | ConvertTo-Json -Depth 32 |
            Set-Content -LiteralPath (Join-Path $RunPath 'resolved-promotion.json') -Encoding UTF8 -WhatIf:$false
    }

    foreach ($model in @($pending | Where-Object { $_.type -eq 'SemanticModel' })) {
        $model | Add-Member -NotePropertyName mappingBindings -NotePropertyValue @(
            $bindingSettings.SemanticModelBindings | Where-Object { $_.modelName -ceq $model.displayName }
        ) -Force
    }
    Write-MappingSummary -RunPath $RunPath -Manifest $manifest

    # fab import always runs with -f because prompting is impossible with captured output, so decide
    # the overwrite question here from the target inventory instead of letting the CLI ask.
    $existingKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $existingIds = @{}
    foreach ($existing in (Get-FabricItemInventory -WorkspaceId $workspace.id -FolderMap (Get-FabricFolderMap -WorkspaceId $workspace.id))) {
        $key = "$($existing.FolderPath)|$($existing.DisplayName)|$($existing.Type)"
        [void]$existingKeys.Add($key)
        $existingIds[$key] = $existing.Id
    }

    $script:CreatedFolders = @()

    # Definitions embed source-tenant GUIDs. They have to be rewritten to their target equivalents or
    # the API rejects the import with 'invalid reference'.
    $guidsById = @{}
    foreach ($record in $pending) {
        $path = Get-DefinitionPath -RunPath $RunPath -ExportPath $record.exportPath
        $guidsById[$record.id] = @()
        if ($path) { $guidsById[$record.id] = Get-DefinitionGuid -Path $path }
    }

    $idMap = @{}
    if ($manifest.source.workspaceId) { $idMap[$manifest.source.workspaceId.ToLowerInvariant()] = $workspace.id }
    foreach ($key in $resolvedReferences.Keys) { $idMap[$key.ToLowerInvariant()] = $resolvedReferences[$key] }

    # An earlier run may already have imported some of these, so recover those IDs from the target
    # inventory. Without this a retry cannot resolve references to items it is no longer processing.
    foreach ($record in $records) {
        $key = "$($record.targetFolderPath)|$($record.displayName)|$($record.type)"
        if ($existingIds.ContainsKey($key)) {
            $idMap[$record.id.ToLowerInvariant()] = $existingIds[$key]
            $record | Add-Member -NotePropertyName targetId -NotePropertyValue $existingIds[$key] -Force
        }
    }

    Write-UnresolvedReference -GuidsById $guidsById -Map $idMap -Records $pending -AllItems $records -RunPath $RunPath

    $pending = Get-ImportOrder -Records $pending -GuidsById $guidsById

    # An item that invokes one which failed or was blocked can never resolve, so track both as they happen.
    $unavailableIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $bindingFailures.Keys) { [void]$unavailableIds.Add($id) }

    foreach ($record in $pending) {
        if ($bindingFailures.ContainsKey($record.id)) { continue }
        if ($record.exportStatus -in @('Failed', 'Skipped', 'Pending')) {
            $record.importStatus = 'Skipped'
            $record.importMessage = "Export status was '$($record.exportStatus)'."
            continue
        }

        $blockedBy = @($guidsById[$record.id] | Where-Object { $unavailableIds.Contains($_) } | ForEach-Object {
                $blocker = $_
                ($records | Where-Object { $_.id -eq $blocker } | Select-Object -First 1).displayName
            })

        if ($blockedBy.Count -gt 0) {
            $record.importStatus = 'Blocked'
            $record.importMessage = "Depends on $($blockedBy -join ', '), which did not import in this run."
            $record | Add-Member -NotePropertyName 'remediation' -NotePropertyValue "Fix $($blockedBy -join ', ') first, then re-run with -Phase Import -RetryFailed. Nothing is wrong with this item." -Force
            [void]$unavailableIds.Add($record.id)
            Write-Warn "$($record.displayName) blocked by $($blockedBy -join ', ')"
            continue
        }

        $targetFolder = $record.targetFolderPath
        $targetPath = Get-FabricItemPath -Workspace $workspace.displayName `
            -FolderPath $targetFolder `
            -ItemDisplayName $record.displayName `
            -ItemTypeName $record.type

        $record | Add-Member -NotePropertyName 'targetPath' -NotePropertyValue $targetPath -Force

        if ($existingKeys.Contains("$targetFolder|$($record.displayName)|$($record.type)") -and -not $Settings.Overwrite) {
            $record.importStatus = 'Skipped'
            $record.importMessage = 'Item already exists in the target workspace. Re-run with -Overwrite to replace it.'
            Write-Warn "$targetPath already exists; skipped."
            continue
        }

        if ($targetFolder -and $Settings.CreateTargetFolders) {
            New-FabricFolderPath -Workspace $workspace.displayName -FolderPath $targetFolder -MaxRetry $Settings.MaxRetry
        }

        # Under -WhatIf the export produced no definition on disk, so preview and move on.
        if (-not $PSCmdlet.ShouldProcess($targetPath, 'Import item definition')) {
            $record.importStatus = 'WhatIf'
            continue
        }

        $definitionPath = Join-Path $RunPath $record.exportPath
        if (-not (Test-Path -Path $definitionPath)) {
            $record.importStatus = 'Failed'
            $record.importMessage = "Exported definition not found at '$definitionPath'."
            Write-Fail $record.importMessage
            continue
        }

        if ($Settings.RemapReferences) {
            if ($idMap.Count -gt 0) {
                $remapPath = Join-Path (Join-Path $RunPath 'remapped') (Split-Path -Path $definitionPath -Leaf)
                $applied = New-RemappedDefinition -SourcePath $definitionPath -DestinationPath $remapPath -Map $idMap
                $definitionPath = $remapPath
                Write-Info "Remapped $($applied.Count) reference(s) in $($record.displayName)"
            }
        }

        $result = Invoke-FabDefinitionCommand -Operation import -FabricPath $targetPath -LocalPath $definitionPath -MaxRetry $Settings.MaxRetry

        # -Overwrite already means replace, so escalate to a delete when the update cannot be saved.
        if (-not $result.Succeeded -and $Settings.Overwrite -and (Test-StaleBindingFailure -Message $result.Output)) {
            Write-Warn "$($record.displayName) still binds to source-tenant artifacts; deleting the target copy and re-importing."
            $removal = Invoke-FabCommand -Arguments @('rm', $targetPath, '-f') -MaxRetry 1

            if ($removal.Succeeded) {
                $result = Invoke-FabDefinitionCommand -Operation import -FabricPath $targetPath -LocalPath $definitionPath -MaxRetry $Settings.MaxRetry
            }
            else {
                Write-Warn "  Could not delete $targetPath - $(ConvertTo-PlainText -Text $removal.Output)"
            }
        }

        if ($result.Succeeded) {
            $record.importStatus = 'Succeeded'
            $record.importMessage = $null
            $record.PSObject.Properties.Remove('remediation')
            Write-Ok "Imported $targetPath"

            # Later items reference this one by its source ID, so learn the ID it was given here.
            $imported = Get-FabricItemInventory -WorkspaceId $workspace.id -FolderMap (Get-FabricFolderMap -WorkspaceId $workspace.id) |
                Where-Object { $_.DisplayName -eq $record.displayName -and $_.Type -eq $record.type -and $_.FolderPath -eq $targetFolder } |
                Select-Object -First 1

            if ($imported) {
                $idMap[$record.id.ToLowerInvariant()] = $imported.Id
                $record | Add-Member -NotePropertyName 'targetId' -NotePropertyValue $imported.Id -Force
            }
            $bindings = @($bindingSettings.SemanticModelBindings | Where-Object { $_.modelName -ceq $record.displayName })
            if ($record.type -eq 'SemanticModel' -and $bindings.Count -gt 0) {
                try {
                    if (-not $imported) { throw 'The imported semantic model could not be located for connection binding.' }
                    Set-SemanticModelConnectionBinding -WorkspaceId $workspace.id -ModelId $imported.Id `
                        -Bindings $bindings -MaxRetry $Settings.MaxRetry
                    Write-Ok "Verified connection bindings for $($record.displayName)"
                }
                catch {
                    $result = @{ Succeeded = $false; Output = "Post-import connection binding failed: $($_.Exception.Message)" }
                }
            }
        }
        if (-not $result.Succeeded) {
            $detail = ConvertTo-PlainText -Text $result.Output
            $hint = Get-RemediationHint -Message $detail -AllItems $records
            $record.importStatus = 'Failed'
            $record.importMessage = $detail
            $record | Add-Member -NotePropertyName 'remediation' -NotePropertyValue $hint -Force
            [void]$unavailableIds.Add($record.id)
            Write-Fail "Import failed for $targetPath - $detail"
            Write-Warn "  To fix: $hint"

            if (-not $Settings.ContinueOnError) {
                $manifest.items = $records
                $manifest | ConvertTo-Json -Depth 32 | Set-Content -Path $manifestPath -Encoding UTF8 -WhatIf:$false
                Write-MappingSummary -RunPath $RunPath -Manifest $manifest
                throw "Import failed for '$targetPath'. Re-run with -ContinueOnError to process the remaining items."
            }
        }
    }

    $manifest.items = $records
    $manifest | ConvertTo-Json -Depth 32 | Set-Content -Path $manifestPath -Encoding UTF8 -WhatIf:$false
    Write-MappingSummary -RunPath $RunPath -Manifest $manifest

    return $records
}

#endregion Import

#region Reporting

function Write-MappingSummary {
    <#
    .SYNOPSIS
        Writes named source/target mappings and item outcomes without claiming planned bindings succeeded.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param([string]$RunPath, [object]$Manifest)

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($row in @($Manifest.referenceMappings | Where-Object { $null -ne $_ })) { $rows.Add($row) }
    foreach ($item in $Manifest.items) {
        $rows.Add([pscustomobject]@{
            Category = $item.type; ModelName = if ($item.type -eq 'SemanticModel') { $item.displayName } else { $null }
            SourceWorkspace = $Manifest.source.workspace; SourceWorkspaceId = $Manifest.source.workspaceId
            SourceName = $item.displayName; SourceId = $item.id
            TargetWorkspace = $Manifest.target.workspace; TargetWorkspaceId = $Manifest.target.workspaceId
            TargetName = $item.displayName; TargetId = $item.targetId
            SourceValue = $item.sourceFolderPath; TargetValue = $item.targetFolderPath
            Status = $item.importStatus
        })
        foreach ($binding in @($item.mappingBindings | Where-Object { $null -ne $_ })) {
            $source = @($item.dataSourceReferences | Where-Object {
                    $_.connectionDetails.type -ceq $binding.connectionDetails.type -and
                    (-not $binding.sourceConnectionPath -or $_.connectionDetails.path -ceq $binding.sourceConnectionPath)
                })
            # Multiple sources of the same connector cannot be paired safely for explicit bindings.
            if ($source.Count -ne 1) { $source = @() }
            $rows.Add([pscustomobject]@{
                Category = "Connection.$($binding.connectionDetails.type)"; ModelName = $item.displayName
                SourceWorkspace = $Manifest.source.workspace; SourceWorkspaceId = $Manifest.source.workspaceId
                SourceName = if ($source.Count -eq 1) { $source[0].displayName } else { $null }
                SourceId = if ($source.Count -eq 1) { $source[0].id } else { $null }
                TargetWorkspace = $Manifest.target.workspace; TargetWorkspaceId = $Manifest.target.workspaceId
                TargetName = $binding.connectionName; TargetId = $binding.connectionId
                SourceValue = if ($source.Count -eq 1) { $source[0].connectionDetails.path } else { $null }
                TargetValue = $binding.connectionDetails.path
                Status = if ($item.importStatus -eq 'Succeeded') { 'Verified' } else { "Planned ($($item.importStatus))" }
            })
        }
        if ($item.importStatus -eq 'Failed' -and @($item.mappingBindings | Where-Object { $null -ne $_ }).Count -eq 0) {
            foreach ($source in @($item.dataSourceReferences | Where-Object { $null -ne $_ })) {
                $rows.Add([pscustomobject]@{
                    Category = "Connection.$($source.connectionDetails.type)"; ModelName = $item.displayName
                    SourceWorkspace = $Manifest.source.workspace; SourceWorkspaceId = $Manifest.source.workspaceId
                    SourceName = $source.displayName; SourceId = $source.id
                    TargetWorkspace = $Manifest.target.workspace; TargetWorkspaceId = $Manifest.target.workspaceId
                    TargetName = $null; TargetId = $null; SourceValue = $source.connectionDetails.path
                    TargetValue = $null; Status = 'Unresolved'
                })
            }
        }
    }
    $csvPath = Join-Path $RunPath 'mapping-summary.csv'
    $jsonPath = Join-Path $RunPath 'mapping-summary.json'
    $rows | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8 -WhatIf:$false
    ConvertTo-Json -InputObject @($rows) -Depth 32 |
        Set-Content -LiteralPath $jsonPath -Encoding UTF8 -WhatIf:$false
    Write-Info "Mapping summary (source -> target names, IDs and values): $csvPath"
    Write-Info "Mapping summary JSON: $jsonPath"
}

function Write-MigrationReport {
    <#
    .SYNOPSIS
        Prints the run summary and writes report.json and report.csv into the run folder.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)][string]$RunPath,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Records
    )

    $rows = @($Records | ForEach-Object {
            [pscustomobject]@{
                DisplayName  = $_.displayName
                Type         = $_.type
                SourceFolder = $_.sourceFolderPath
                TargetFolder = $_.targetFolderPath
                Export       = $_.exportStatus
                Import       = $_.importStatus
                Message      = $(if ($null -ne $_.exportMessage) { $_.exportMessage } else { $_.importMessage }) -replace '\s+', ' '
                Remediation  = $(if ($null -ne $_.remediation) { $_.remediation } else { '' }) -replace '\s+', ' '
            }
        })

    $rows | Export-Csv -Path (Join-Path $RunPath 'report.csv') -NoTypeInformation -Encoding UTF8 -WhatIf:$false
    $Records | ConvertTo-Json -Depth 32 | Set-Content -Path (Join-Path $RunPath 'report.json') -Encoding UTF8 -WhatIf:$false

    Write-Step 'Summary'
    $rows | Select-Object DisplayName, Type, SourceFolder, TargetFolder, Export, Import, Message |
        Format-Table -AutoSize | Out-String -Width 220 | Write-Host

    $exported = @($Records | Where-Object { $_.exportStatus -eq 'Succeeded' })
    $imported = @($Records | Where-Object { $_.importStatus -eq 'Succeeded' })
    $skipped = @($Records | Where-Object { $_.exportStatus -eq 'Skipped' -or $_.importStatus -eq 'Skipped' })
    $blocked = @($Records | Where-Object { $_.importStatus -eq 'Blocked' })
    $failed = @($Records | Where-Object { $_.exportStatus -eq 'Failed' -or $_.importStatus -eq 'Failed' })

    Write-Host ''
    Write-Host "    Exported: $($exported.Count)  Imported: $($imported.Count)  Skipped: $($skipped.Count)  Blocked: $($blocked.Count)  Failed: $($failed.Count)" -ForegroundColor White
    Write-Host "    Run folder: $RunPath" -ForegroundColor White

    # Blocked items need no work of their own, so leading with the failures keeps the list short.
    if ($failed.Count -gt 0) {
        Write-Host ''
        Write-Host '    Next steps - fix these, then re-run with -Phase Import -RetryFailed:' -ForegroundColor Yellow

        $step = 0
        foreach ($group in ($failed | Group-Object { $_.remediation })) {
            $step++
            Write-Host "      $step. $($group.Name)" -ForegroundColor Yellow
            Write-Host "         affects: $(@($group.Group | ForEach-Object { $_.displayName }) -join ', ')" -ForegroundColor DarkGray
        }

        if ($blocked.Count -gt 0) {
            Write-Host "      Clearing those also releases $($blocked.Count) blocked item(s): $(@($blocked | ForEach-Object { $_.displayName }) -join ', ')" -ForegroundColor DarkGray
        }
    }

    if (($failed.Count + $blocked.Count) -gt 0) { return 2 }
    return 0
}

#endregion Reporting

#region Main Execution

function Invoke-Migration {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([int])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$BoundParameters,
        [Parameter(Mandatory = $true)][string]$Stage
    )

    $settings = Get-MigrationSettings -BoundParameters $BoundParameters -Path $BoundParameters['ConfigPath']
    if ($BoundParameters.ContainsKey('NoRemapReferences')) { $settings.RemapReferences = -not $BoundParameters['NoRemapReferences'] }
    Initialize-FabEncoding
    $script:FabExe = Resolve-FabricCli

    if ($settings.RetryFailed -and $Stage -ne 'Import') {
        throw "-RetryFailed reprocesses failed imports in an existing run folder, so it needs -Phase Import. To re-export failed items, start a fresh run filtered with -ItemName."
    }

    $version = Invoke-FabCommand -Arguments @('--version') -Quiet
    Write-Step 'Preflight'
    if (-not $version.Succeeded) {
        throw "Fabric CLI version check failed: $($version.Output)"
    }
    $script:FabricCliVersion = Test-FabricCliVersion -Text $version.Output
    Write-Ok "Fabric CLI: $($script:FabExe) ($(($version.Output -split '\r?\n')[0]))"

    # Preflight is a dry validation of the whole pipeline, so it checks both tenants. A standalone
    # Import validates inside the phase instead, once the manifest has supplied the target settings.
    if ($Stage -ne 'Import') {
        Test-MigrationSettings -Settings $settings -Stage $(if ($Stage -eq 'Preflight') { 'All' } else { $Stage })
    }

    $fallback = if ($Stage -eq 'Import') { '<from manifest>' } else { '<not set>' }
    $sourceWorkspace = if ($settings.SourceWorkspace) { $settings.SourceWorkspace } else { $fallback }
    $targetWorkspace = if ($settings.TargetWorkspace) { $settings.TargetWorkspace } else { $fallback }
    $sourceIdentity = if ($settings.SourceAccount) { $settings.SourceAccount } elseif ($settings.SourceClientId) { $settings.SourceClientId } else { '<prompt>' }
    $targetIdentity = if ($settings.TargetAccount) { $settings.TargetAccount } elseif ($settings.TargetClientId) { $settings.TargetClientId } else { '<prompt>' }

    Write-Info "Source : $sourceWorkspace / $(if ($settings.SourceFolder) { $settings.SourceFolder } else { '<root>' }) (tenant $(if ($settings.SourceTenantId) { $settings.SourceTenantId } else { $fallback }))"
    Write-Info "Target : $targetWorkspace / $(if ($settings.TargetFolder) { $settings.TargetFolder } else { '<root>' }) (tenant $(if ($settings.TargetTenantId) { $settings.TargetTenantId } else { $fallback }))"

    if ($Stage -ne 'Import') {
        Write-Info "Types  : $($settings.ItemType -join ', ')"
        Write-Info "Names  : $(if ($settings.ItemName.Count -gt 0) { $settings.ItemName -join ', ' } else { '<all>' })"
    }

    Write-Info "Auth   : source $($settings.SourceAuthMode) as $sourceIdentity"
    Write-Info "         target $($settings.TargetAuthMode) as $targetIdentity"

    $needsConsole = 'Interactive' -in @($settings.SourceAuthMode, $settings.TargetAuthMode)
    $browserPython = if ($needsConsole) { Resolve-FabricPython } else { $null }
    if ($browserPython) {
        Write-Info "Browser sign-in Python: $browserPython"
    }
    elseif ($needsConsole) {
        Write-Warn 'No supported Python interpreter with a matching Fabric CLI version was found, so sign-in falls back to the Fabric CLI menu.'
        Write-Warn 'That menu needs a real console and a keypress. Set FAB_PYTHON to the interpreter ms-fabric-cli was installed into to avoid it.'

        if (-not (Test-InteractiveConsole)) {
            Write-Warn "This host's output is also redirected, so that fallback will fail."
            Write-Warn 'Run directly in the VS Code integrated terminal (PowerShell/pwsh profile), Windows Terminal, or a standalone PowerShell window.'
        }
    }

    if ($Stage -eq 'Preflight') {
        Write-Ok 'Preflight checks passed. Nothing was changed.'
        return 0
    }

    $runPath = Resolve-RunPath -Settings $settings -Stage $Stage
    Write-Info "Run folder: $runPath"

    if ($Stage -eq 'Reference') {
        Show-TargetReference -Settings $settings -RunPath $runPath
        return 0
    }

    $records = @()

    if ($Stage -in @('Export', 'All')) {
        $manifest = Invoke-ExportPhase -Settings $settings -RunPath $runPath
        $records = @($manifest.Manifest.items)
    }

    if ($Stage -in @('Import', 'All')) {
        $records = Invoke-ImportPhase -Settings $settings -RunPath $runPath
    }

    $exitCode = Write-MigrationReport -RunPath $runPath -Records $records

    if ($settings.CleanupExport -and $Stage -ne 'Export') {
        Remove-ExportedDefinition -RunPath $runPath -HasFailures ($exitCode -ne 0)
    }

    return $exitCode
}

function Show-TargetReference {
    <#
    .SYNOPSIS
        Lists the target-side objects needed to fill behavior.referenceMap.
    .DESCRIPTION
        Connections live in the tenant and unsupported item types are never migrated, so their target
        IDs can only come from the target itself. This gathers the candidates and prints a paste-ready
        map so the IDs do not have to be hunted down in the portal.
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $true)][string]$RunPath
    )

    Write-Step 'Target reference lookup'

    $manifestPath = Join-Path $RunPath 'manifest.json'
    if (-not (Test-Path -Path $manifestPath)) {
        throw "No manifest.json found in '$RunPath'. Run the Export phase first."
    }

    $manifest = Get-Content -Path $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -Depth 32

    if (-not $Settings.TargetWorkspace) { $Settings.TargetWorkspace = $manifest.target.workspace }
    if (-not $Settings.TargetTenantId) { $Settings.TargetTenantId = $manifest.target.tenantId }
    if (-not $Settings.TargetAccount) { $Settings.TargetAccount = $manifest.target.account }

    Connect-FabricTenant -TenantKey 'target' `
        -TenantId $Settings.TargetTenantId `
        -ClientId $Settings.TargetClientId `
        -ClientSecret $env:FABRIC_TARGET_CLIENT_SECRET `
        -Account $Settings.TargetAccount `
        -Mode $Settings.TargetAuthMode `
        -TokenStoreRoot (Join-Path $RunPath '.fabconfig') `
        -Force:$Settings.ForceLogin

    $workspace = Get-FabricWorkspace -NameOrId $Settings.TargetWorkspace
    Write-Ok "Target workspace '$($workspace.displayName)' ($($workspace.id))."

    Write-Info 'Items in the target workspace:'
    $inventory = @(Get-FabricItemInventory -WorkspaceId $workspace.id -FolderMap (Get-FabricFolderMap -WorkspaceId $workspace.id))
    $inventory |
        Sort-Object Type, DisplayName |
        ForEach-Object { Write-Info "  $($_.Id)  $($_.DisplayName) [$($_.Type)]" }

    Write-Info ''
    Write-Info 'Connections visible to the signed-in target account:'
    $connections = @(Invoke-FabApiCollection -Endpoint 'connections')
    if ($connections.Count -eq 0) {
        Write-Warn '  none - create the connections in the target tenant first.'
    }
    foreach ($connection in $connections) {
        Write-Info "  $($connection.id)  $($connection.displayName) [$($connection.connectivityType)] $($connection.connectionDetails.type):$($connection.connectionDetails.path)"
    }

    $dataSources = @()
    foreach ($item in @($inventory | Where-Object { $_.Type -in @('Lakehouse', 'Warehouse') })) {
        $route = if ($item.Type -eq 'Lakehouse') { 'lakehouses' } else { 'warehouses' }
        $detail = Invoke-FabApi -Endpoint "workspaces/$($workspace.id)/$route/$($item.Id)"
        $sql = $detail.properties.sqlEndpointProperties
        $dataSources += [pscustomobject]@{
            name = $item.DisplayName; type = $item.Type; itemId = $item.Id
            sqlEndpointId = $sql.id
            sqlConnectionString = if ($sql) { $sql.connectionString } else { $detail.properties.connectionString }
            oneLakeUrl = "https://onelake.dfs.fabric.microsoft.com/$($workspace.id)/$($item.Id)"
        }
    }
    $modelConnections = @()
    foreach ($model in @($inventory | Where-Object { $_.Type -eq 'SemanticModel' })) {
        $modelConnections += [pscustomobject]@{
            modelName = $model.DisplayName; modelId = $model.Id
            connections = @(Invoke-FabApiCollection -Endpoint "workspaces/$($workspace.id)/items/$($model.Id)/connections")
        }
    }
    $referencePath = Join-Path $RunPath 'target-references.json'
    @{
        workspace = $workspace; items = $inventory; connections = $connections
        dataSources = $dataSources; semanticModels = $modelConnections
        sourceSemanticModels = @($manifest.items | Where-Object { $_.type -eq 'SemanticModel' } |
            Select-Object id, displayName, dataSourceReferences)
    } | ConvertTo-Json -Depth 32 | Set-Content -LiteralPath $referencePath -Encoding UTF8 -WhatIf:$false
    Write-Ok "Saved target items, Direct Lake sources and connection paths to $referencePath"

    Write-Info ''
    Write-Info 'Paste the matching target IDs into behavior.referenceMap:'
    $unmapped = @($manifest.items | Where-Object { $_.importStatus -in @('Failed', 'Blocked') })
    Write-Info "  (the run folder report lists which source GUID each of the $($unmapped.Count) unfinished item(s) needs)"
}

function Remove-ExportedDefinition {
    <#
    .SYNOPSIS
        Deletes the exported definitions and cached tokens, keeping the manifest and reports.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)][string]$RunPath,
        [Parameter(Mandatory = $true)][bool]$HasFailures
    )

    if ($HasFailures) {
        Write-Warn 'Skipping export cleanup because the run had failures; the definitions are kept for a retry.'
        return
    }

    foreach ($name in @('items', '.fabconfig')) {
        $path = Join-Path $RunPath $name
        if (-not (Test-Path -Path $path)) { continue }

        if (-not $PSCmdlet.ShouldProcess($path, 'Delete exported content')) { continue }

        # The token store is released before deletion so the handle does not block removal.
        if ($name -eq '.fabconfig') { $env:FAB_CONFIG_DIR = $null }

        Remove-Item -Path $path -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -Path $path) {
            Write-Warn "Could not fully remove '$path'."
        }
        else {
            Write-Ok "Cleaned up $path"
        }
    }
}

function Resolve-ExportRoot {
    <#
    .SYNOPSIS
        Resolves the export root, accepting a path relative to the current directory or to the repo root.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings
    )

    if (-not $Settings.ExportPath) {
        return (Join-Path $script:RepoRoot '.staging')
    }

    foreach ($base in @((Get-Location).Path, $script:RepoRoot)) {
        $candidate = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($base, $Settings.ExportPath))
        if (Test-Path -Path $candidate -PathType Container) { return $candidate }
    }

    return [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($script:RepoRoot, $Settings.ExportPath))
}

function Resolve-StagingPath {
    <#
    .SYNOPSIS
        Locates the run folder an explicit -StagingPath refers to.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $true)][string]$Stage
    )

    $candidates = @(
        [System.IO.Path]::GetFullPath([System.IO.Path]::Combine((Get-Location).Path, $Settings.StagingPath))
        [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($script:RepoRoot, $Settings.StagingPath))
    ) | Select-Object -Unique
    $candidates = @($candidates)

    if ($Stage -notin @('Import', 'Reference')) {
        $path = $candidates | Where-Object { Test-Path -Path $_ -PathType Container } | Select-Object -First 1
        if (-not $path) { $path = $candidates[0] }
        New-Item -Path $path -ItemType Directory -Force -WhatIf:$false | Out-Null
        return $path
    }

    # Import needs the run folder itself, so accept any path inside one and walk up to the manifest.
    foreach ($candidate in $candidates) {        $probe = $candidate
        while ($probe -and (Test-Path -Path $probe -PathType Container)) {
            if (Test-Path -Path (Join-Path $probe 'manifest.json')) {
                if ($probe -ne $candidate) { Write-Info "Resolved -StagingPath to run folder $probe" }
                return $probe
            }

            $probe = Split-Path -Path $probe -Parent
        }
    }

    # The path may be rooted somewhere else entirely, so fall back to matching the run folder name.
    $exportRoot = Resolve-ExportRoot -Settings $Settings
    $runName = @($Settings.StagingPath -split '[\\/]+' | Where-Object { $_ -like 'run-*' }) | Select-Object -Last 1

    if ($runName) {
        $byName = Join-Path $exportRoot $runName
        if (Test-Path -Path (Join-Path $byName 'manifest.json')) {
            Write-Info "Resolved -StagingPath to run folder $byName"
            return $byName
        }
    }

    $message = "No run folder with a manifest.json found at or above '$($candidates[0])'."
    $available = Get-ChildItem -Path $exportRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -Path (Join-Path $_.FullName 'manifest.json') } |
        Sort-Object Name -Descending |
        Select-Object -First 5

    if ($available) {
        $message += " Completed runs available: $(($available.FullName) -join '; ')"
    }

    throw $message
}

function Resolve-RunPath {
    <#
    .SYNOPSIS
        Creates or locates the run folder used to hand off between the export and import phases.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings,
        [Parameter(Mandatory = $true)][string]$Stage
    )

    if ($Settings.StagingPath) {
        return Resolve-StagingPath -Settings $Settings -Stage $Stage
    }

    $exportRoot = Resolve-ExportRoot -Settings $Settings

    # These stages read an existing run rather than starting one.
    if ($Stage -in @('Import', 'Reference')) {
        $latest = Get-ChildItem -Path $exportRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -Path (Join-Path $_.FullName 'manifest.json') } |
            Sort-Object Name -Descending |
            Select-Object -First 1

        if (-not $latest) {
            throw "No completed export run found under '$exportRoot'. Pass -StagingPath explicitly."
        }

        return $latest.FullName
    }

    $path = Join-Path $exportRoot (Get-RunFolderName -Settings $Settings)
    New-Item -Path $path -ItemType Directory -Force -WhatIf:$false | Out-Null
    return $path
}

function Get-RunFolderName {
    <#
    .SYNOPSIS
        Builds a run folder name carrying the timestamp plus the source workspace and folder.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][hashtable]$Settings
    )

    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add($script:RunId)

    foreach ($detail in @($Settings.SourceWorkspace, $Settings.SourceFolder)) {
        if ([string]::IsNullOrWhiteSpace($detail)) { continue }
        $clean = ($detail -replace '[^A-Za-z0-9._-]+', '-').Trim('-')
        if ($clean) { $parts.Add($clean) }
    }

    $name = $parts -join '_'
    if ($name.Length -gt 120) { return $name.Substring(0, 120).TrimEnd('-', '_') }
    return $name
}

if ($MyInvocation.InvocationName -ne '.') {
    $originalConfigDir = $env:FAB_CONFIG_DIR

    try {
        $exitCode = Invoke-Migration -BoundParameters $PSBoundParameters -Stage $Phase
        exit $exitCode
    }
    catch {
        Write-Fail $_.Exception.Message
        Write-Error -ErrorAction Continue "Fabric item migration failed: $($_.Exception.Message)"
        exit 1
    }
    finally {
        $env:FAB_CONFIG_DIR = $originalConfigDir
        $env:HOME = $script:InitialFabricHome
        $env:USERPROFILE = $script:InitialFabricUserProfile
        Restore-FabEncoding
    }
}

#endregion Main Execution
