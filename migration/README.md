---
title: Fabric Cross-Tenant Item Migration
description: Export selected Microsoft Fabric items from a source tenant workspace and import them into a target tenant workspace using the Fabric CLI.
author: Sakthi
ms.date: 2026-09-03
ms.topic: how-to
keywords:
  - microsoft fabric
  - fabric cli
  - cross-tenant migration
  - workspace items
estimated_reading_time: 12
---

## Overview

`Invoke-FabricItemMigration.ps1` moves Microsoft Fabric items from a workspace in one tenant to a
workspace in a different tenant. It wraps the Microsoft Fabric CLI (`fab`) and adds the pieces the
CLI does not provide on its own: item discovery, name and type and folder filtering, folder
recreation in the destination, a resumable staging manifest, retries, and a run report.

The script runs in two phases that are deliberately separable, because a single `fab` session cannot
be signed in to two tenants at the same time.

```mermaid
flowchart LR
    subgraph SRC["Source tenant"]
        A[Source workspace]
    end
    subgraph LOCAL["Local staging run folder"]
        B[items/**<br/>definitions]
        C[manifest.json]
    end
    subgraph TGT["Target tenant"]
        D[Target workspace]
    end

    A -->|"Export phase<br/>fab export"| B
    A -->|"discovery + filters"| C
    B -->|"Import phase<br/>fab import"| D
    C -->|"drives import"| D
```

The staging run folder plus its `manifest.json` is the hand-off contract. Export can run today
against tenant A and import can run later, or on a different machine, against tenant B.

## Prerequisites

| Requirement | Minimum | Check |
|-------------|---------|-------|
| PowerShell runtime | 7.0 | `pwsh --version` |
| Python | 3.10-3.13; setup below uses 3.13 | `py -3.13 --version` |
| Fabric CLI | 1.7.0; pinned in [requirements-fabric-cli.txt](requirements-fabric-cli.txt) | `.\.tools\fabric-cli\Scripts\fab.exe --version` |

You can invoke the script directly from **Windows PowerShell 5.1** or PowerShell 7. When launched
from 5.1, it locates an installed PowerShell 7 runtime and starts it automatically in the same
terminal. Arguments, arrays, explicit false switches, dry-run and confirmation preferences, the
working directory, and exit codes are preserved. PowerShell 7 must still be installed; the launcher
does not install it or change execution policies. Dot-sourcing the script requires a PowerShell 7 session.

Python remains a dependency of Fabric CLI, but you do not need to activate a virtual environment
or invoke Python to run the migration.

Identity requirements:

* The source identity needs at least **Viewer** on the source workspace, plus **read** on each item definition. **Contributor** is the safe default.
* The target identity needs **Contributor** or **Member** on the target workspace.
* The tenant admin setting **Service principals can use Fabric APIs** must be enabled in both tenants when running with `AuthMode ServicePrincipal`.

## Install

Run once from the `Migration` directory. This installs a project-local CLI without changing your
default Python or requiring environment activation:

```powershell
py -3.13 -m venv .\.tools\fabric-cli
.\.tools\fabric-cli\Scripts\python.exe -m pip install -r .\requirements-fabric-cli.txt
.\.tools\fabric-cli\Scripts\fab.exe --version
```

Fabric CLI 1.7.0 requires Python below 3.14. Installing with Python 3.14 can select an obsolete
CLI such as 0.1.10, which lacks the browser helper's context and authentication APIs.
Preflight rejects unsupported versions before sign-in.

The migration script selects the project-local CLI ahead of `PATH` and uses its matching Python
interpreter for browser sign-in. You do not need to add either executable to `PATH`. If an earlier
setup left executable overrides in your terminal, clear them once:

```powershell
$env:FAB_EXE = $null
$env:FAB_PYTHON = $null
```

To deliberately use another supported installation, `FAB_EXE` remains an explicit override.
`FAB_PYTHON`, when supplied, must point to Python 3.10-3.13 with the same CLI package version:

```powershell
$env:FAB_EXE = 'C:\path\to\fab.exe'
$env:FAB_PYTHON = 'C:\path\to\python.exe'
```

## Repository layout

```text
Migration/
├── README.md                              This document
├── config/
│   ├── migration.sample.json              Template configuration
│   └── migration.<env>.json               Your working configs (git-ignored)
├── docs/
│   └── fabric-migration-runbook.md        Step-by-step repeatable execution runbook
├── scripts/
│   └── Invoke-FabricItemMigration.ps1     Migration script
└── .staging/                              Generated run folders (git-ignored)
    └── run-YYYYMMDD-HHMMSS/
        ├── manifest.json                  Item inventory and per-item status
        ├── report.csv                     Flat run summary
        ├── report.json                    Full run detail
        ├── items/                         Exported item definitions
        └── .fabconfig/                    Per-tenant Fabric CLI token stores
```

## Quick start

### Promote semantic models and reports through environments

Use the separate templates for each hop. Tenant IDs are intentionally unset;
these templates have not been verified against live workspaces.

| Promotion | Template |
|-----------|----------|
| dev -> sit | [dev-to-sit.sample.json](config/promotions/dev-to-sit.sample.json) |
| sit -> uat | [sit-to-uat.sample.json](config/promotions/sit-to-uat.sample.json) |
| uat -> prod | [uat-to-prod.sample.json](config/promotions/uat-to-prod.sample.json) |

Copy a template to `config/migration.<hop>.json` and fill both tenant IDs. The templates
select all semantic models and reports in the source workspace. Set `source.folder` or
`selection.itemNames` to narrow the selection. Lakehouses, warehouses, tables and connections
must already exist in the destination. Matching table and column schemas are required.

#### Automatic name-based remapping

The promotion templates enable `behavior.autoRemapReferences`. For dev -> sit, a
semantic model referencing lakehouse `silver` in `fabric-ws-dev` is redirected to
lakehouse `silver` in `fabric-ws-sit`. No dependency IDs need to be entered.
Resolution uses the configured promotion workspace pair, item type and exact,
case-sensitive item name, independently of the model's folder selection.

If the target lakehouse is named differently, configure the override:

```json
{
  "autoRemapReferences": true,
  "workspaceMappings": [
    {
      "sourceWorkspace": "fabric-ws-dev",
      "targetWorkspace": "fabric-ws-sit",
      "itemMappings": [
        {
          "type": "Lakehouse",
          "sourceName": "silver",
          "targetName": "silver_sit"
        }
      ]
    }
  ]
}
```

For data in another workspace, add its source/target workspace pair to
`workspaceMappings`. Omit `itemMappings` when item names stay the same.
No environment suffix is guessed: each hop's configuration defines its workspaces.

Export saves source lakehouse/warehouse identities and SQL endpoints in
`source-references.json` before changing tenant authentication. Import resolves
the current target identities, remaps GUID-based or name-based OneLake HTTPS
URLs and SQL hosts/catalogs (including `Sql.Database` and `OneLake.SqlAnalytics`
expressions), and saves the plan in `resolved-promotion.json`.
Run a new Export when enabling this mode or changing source workspace mappings.
Parameterized or dynamically constructed locations that discovery cannot identify
still need explicit `referenceMap` entries.

For credentials, import preserves source `Automatic` (SSO) mode, or selects a unique
accessible target connection matching the remapped connector type, path and
connectivity type. It does not create connections or copy credentials. Missing or
ambiguous workspace/item references stop the run before any items are imported.
Connection-resolution failures stop by default. With `continueOnError: true` or
`-ContinueOnError`, affected models are marked `Failed`, dependent reports are
`Blocked`, and unrelated items continue. Errors are persisted for retries.
Use explicit `semanticModelBindings` to select a connection or
change authentication mode. Existing post-import binding verification still applies.

#### Mapping summary

Import generates `mapping-summary.csv` (for Excel) and `mapping-summary.json` in
the staging run folder. The console prints both paths. No extra option is needed.
Each row includes its mapping category, model name where applicable, source and
target workspace names/IDs, object names/IDs, reference values or connection paths,
and status.

Automatic mode includes lakehouse/warehouse IDs, SQL endpoint IDs, hostnames,
named OneLake URLs and explicit reference overrides. Imported models/reports
include their discovered target IDs. Connection rows include source/target
connection IDs and names when returned by discovery; unknown names/IDs remain
blank rather than being guessed. Connections are tenant-scoped; the workspace
columns identify the model's workspace context.

`Resolved` means a dependency was found, not that an item imported successfully.
Item rows show their import status; connection rows show `Verified` only after a
successful model import and binding verification, otherwise `Planned (...)` or
`Unresolved`. Failed and blocked items remain in the summary, including on retries.
`-WhatIf` writes a local summary without claiming that previewed bindings succeeded.

#### Explicit mapping overrides

Configs without `autoRemapReferences` retain manual mapping behavior.
Explicit `referenceMap` entries override discovered replacements. Explicit bindings
for a model replace its automatic binding plan, so configure all of that model's sources.
There are three separate mappings:

* `behavior.referenceMap` repoints the model's definition to the target data location.
  For Direct Lake on OneLake (`AzureStorage.DataLake`), map the data workspace ID and
  lakehouse or warehouse item ID. For Direct Lake on SQL (`Sql.Database` or
  `OneLake.SqlAnalytics`), map the server hostname and database/catalog ID used in the
  expression. For a lakehouse this is normally its SQL endpoint ID, not its item ID.
  Use the actual expression values, including name-based URLs or M parameter values.
  External data workspaces need their own mapping in addition to the model workspace.
* `behavior.semanticModelBindings` selects the target credentials/connection after import.
  Binding alone does not change the data location. Configure one entry per data source
  using its exact, case-sensitive **post-remap** type and path. A connection ID is not a
  workspace ID, lakehouse ID, SQL endpoint ID or semantic model ID.
* Reports referencing a selected model by ID are remapped to its imported target ID.
  For reports using an existing model instead, map the source semantic model ID to the
  existing target semantic model ID in `referenceMap`.

For example, the following `behavior` fragment uses placeholders, not real IDs:

```json
{
  "remapReferences": true,
  "referenceMap": {
    "<source-data-workspace-id>": "<target-data-workspace-id>",
    "<source-lakehouse-or-warehouse-id>": "<target-lakehouse-or-warehouse-id>",
    "<source-sql-endpoint-or-catalog-id>": "<target-sql-endpoint-or-catalog-id>",
    "<source-sql-host>": "<target-sql-host>"
  },
  "requireSemanticModelBindings": true,
  "semanticModelBindings": [
    {
      "modelName": "<exact-model-display-name>",
      "connectionId": "<target-fabric-connection-id>",
      "connectivityType": "ShareableCloud",
      "connectionDetails": {
        "type": "SQL",
        "path": "<target-sql-host>;<target-sql-endpoint-or-catalog-id>"
      }
    }
  ]
}
```

Keep only mappings used by your model. For OneLake use the connector type and full path
returned by discovery, not the SQL example above. For SSO use `connectivityType: "Automatic"`
and omit `connectionId`; choose this only when supported by the model's authentication setup.
The caller must own the semantic model to bind it and have access to the target connection
and data source.

Discover without deploying:

```powershell
# Run from Migration after filling tenant IDs in the copied config.
.\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json -Phase Export
# Use the exact run folder printed by Export, not a run from a different promotion.
.\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev-to-sit.json `
    -Phase Reference -StagingPath '.\.staging\<export-run-folder>'
```

Export records source model data source references in `manifest.json` when automatic remapping
or explicit binding is enabled. Reference saves `target-references.json` in that run folder with target items,
lakehouse/warehouse IDs, SQL endpoints, OneLake URLs, accessible connection IDs and exact
connection paths. Existing target models' data source references are included too.
Discovery requires read/write permissions on semantic models for List Item Connections.
If there is no matching shareable connection, create one in Fabric first.

For manual mode, populate the two mapping sections from that inventory. Automatic mode
resolves them during import. Each configured model must cover all
its data sources; a mismatched model path or inaccessible connection fails binding and
blocks dependent reports rather than reporting a successful migration. Duplicate model names
must be scoped to one source folder. The original generic config keeps binding opt-in.

After review, explicitly run Import with the same config and staging folder. Add `-Overwrite`
only when replacing existing items is intended, including retries of an item already imported
whose binding failed. Binding status is checked by re-listing item connections. No refresh
is triggered: refresh and test report visuals in the destination before promoting the next hop.
Refresh credential errors require fixing credentials in Fabric; do not retry them blindly.
No live migration is performed by preparing these configurations.

Run the offline promotion regression checks with:

```powershell
pwsh -NoProfile -File .\tests\Test-FabricSemanticModelBindings.ps1
pwsh -NoProfile -File .\tests\Test-FabricPromotionRemapping.ps1
```

### Run the migration script

From the `Migration` directory, an existing configuration can be validated directly in either
Windows PowerShell 5.1 or PowerShell 7:

```powershell
.\scripts\Invoke-FabricItemMigration.ps1 -ConfigPath .\config\migration.dev.json -Phase Preflight
```

Replace `migration.dev.json` with your configuration file. `-ConfigPath` is still required unless
you supply the source and target settings as parameters; no environment configuration is selected
automatically. Preflight validates local settings and CLI availability without signing in.
Use `-WhatIf` instead of `-Phase Preflight` to sign in and preview the migration, then omit both
options to execute it.

For a new configuration:

```powershell
cd scripts

# 1. Copy and edit the configuration
Copy-Item ../config/migration.sample.json ../config/migration.dev-to-prod.json

# 2. Validate settings and the CLI install without touching either tenant
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json -Phase Preflight

# 3. See exactly what would move, still without changing anything
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json -WhatIf

# 4. Run the migration
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json
```

`-WhatIf` still signs in to both tenants, because it reads the real item inventory to build the
plan. It performs no writes: nothing is exported, no folders are created, and no items are imported.

## Configuration reference

Every configuration key has a matching parameter. **Explicit parameters always override the
configuration file**, which is what makes one config reusable across many runs.

### source

| Key | Type | Description |
|-----|------|-------------|
| `tenantId` | string | Entra tenant ID that owns the source workspace |
| `workspace` | string | Source workspace display name or GUID |
| `folder` | string | Workspace folder to scope the export, for example `Bronze/Ingest`. Empty means the whole workspace |
| `recurse` | bool | Include subfolders of `folder` |

### target

| Key | Type | Description |
|-----|------|-------------|
| `targetTenantId` | string | Entra tenant ID that owns the target workspace |
| `targetWorkspace` | string | Target workspace display name or GUID |
| `targetFolder` | string | Destination folder. Empty means the workspace root |
| `preserveFolderStructure` | bool | Rebuild the source folder tree under `targetFolder` instead of flattening |
| `createTargetFolders` | bool | Create missing destination folders |

### selection

| Key | Type | Description |
|-----|------|-------------|
| `itemNames` | string[] | Display names to include. Wildcards supported. Empty means all |
| `itemTypes` | string[] | Fabric item types, or `["All"]` |
| `excludeItemNames` | string[] | Display names to skip. Wildcards supported |

### behavior

| Key | Type | Description |
|-----|------|-------------|
| `exportPath` | string | Base directory holding run folders. Each run creates a uniquely named subfolder |
| `cleanupExport` | bool | Delete exported definitions and cached tokens after a clean run. Manifest and reports are kept |
| `retryFailed` | bool | Reprocess only the failed imports in an existing run folder. Requires `-Phase Import` |
| `remapReferences` | bool | Rewrite source-tenant object IDs to their target equivalents on import. Default `true` |
| `autoRemapReferences` | bool | Discover lakehouse/warehouse dependencies during export and resolve target items and model connections by name/path before import. Default `false`; enabled in promotion templates |
| `workspaceMappings` | object[] | Source/target data workspace pairs with optional `itemMappings` entries containing `type`, `sourceName` and `targetName`. The promotion workspace pair is included by default |
| `referenceMap` | object | Source value to target value for objects the tool cannot migrate, such as Lakehouses, Warehouses, and connections. Accepts any string, so embedded SQL endpoint hostnames can be mapped too. Blank values are ignored |
| `requireSemanticModelBindings` | bool | Require each selected model to have an explicit or automatically resolved binding plan |
| `semanticModelBindings` | object[] | Explicit per-model post-remap data source paths and target connection IDs, or `Automatic` for supported SSO |
| `stagingPath` | string | Pin one exact run folder. `null` auto-creates a uniquely named folder under `exportPath` |
| `overwrite` | bool | Replace items that already exist in the target |
| `skipUnsupportedTypes` | bool | Skip item types with no exportable definition instead of failing them |
| `continueOnError` | bool | Keep going after an item-level failure |
| `maxRetry` | int | Attempts per CLI call, 1 to 10 |
| `unsupportedTypes` | string[] | Types treated as non-exportable. Override when Fabric adds definition support |

### auth

| Key | Type | Description |
|-----|------|-------------|
| `mode` | string | Default sign-in mode for both sides: `Interactive`, `ServicePrincipal`, `ManagedIdentity`, or `Current` |
| `sourceAuthMode` | string | Sign-in mode for the source tenant. Defaults to `mode` |
| `targetAuthMode` | string | Sign-in mode for the target tenant. Defaults to `mode` |
| `sourceAccount` | string | Expected sign-in UPN for the source tenant |
| `targetAccount` | string | Expected sign-in UPN for the target tenant |
| `sourceClientId` | string | Service principal or managed identity client ID for the source tenant |
| `targetClientId` | string | Service principal or managed identity client ID for the target tenant |
| `forceLogin` | bool | Sign the stored sessions out first, forcing a fresh account prompt on both sides |

Secrets are never read from the configuration file. Supply them as environment variables:

```powershell
$env:FABRIC_SOURCE_CLIENT_SECRET = (Get-Secret -Name fabric-src-spn -AsPlainText)
$env:FABRIC_TARGET_CLIENT_SECRET = (Get-Secret -Name fabric-tgt-spn -AsPlainText)
```

## Using different accounts for source and target

Cross-tenant migration normally means two identities: one that can read the source workspace and a
different one that can write to the target. The script keeps them apart in three ways.

* **Isolated token stores.** For new sign-ins, the script scopes the process's `HOME` and `USERPROFILE` to `.fabconfig/source` or `.fabconfig/target` inside the run folder. Fabric CLI stores its files in `.config/fab` beneath that home; it does not honor `FAB_CONFIG_DIR` directly. The original process environment is restored when the script exits, including on failure. `Current` mode intentionally reuses the original user session instead.
* **Expected accounts.** `-SourceAccount` and `-TargetAccount` declare which UPN each side must use. The script names the account in the sign-in prompt and fails the run if a different account ends up signed in.
* **Independent modes.** `-SourceAuthMode` and `-TargetAuthMode` let one side be interactive while the other uses a service principal.

### Two interactive accounts

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -SourceAccount 'alice@sourcetenant.onmicrosoft.com' `
    -TargetAccount 'bob@targettenant.onmicrosoft.com'
```

The run stops with a clear error if the browser signs you in as the wrong account:

```text
The 'target' session signed in as 'alice@sourcetenant.onmicrosoft.com' but
'bob@targettenant.onmicrosoft.com' was expected. Re-run with -ForceLogin and choose the correct account.
```

Browser single sign-on is the usual cause. Either sign out of the other account in the browser, or
run with `-ForceLogin` and pick the account from the prompt.

### Interactive source, service principal target

```powershell
$env:FABRIC_TARGET_CLIENT_SECRET = (Get-Secret -Name fabric-tgt-spn -AsPlainText)

./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -SourceAuthMode Interactive -SourceAccount 'alice@sourcetenant.onmicrosoft.com' `
    -TargetAuthMode ServicePrincipal -TargetClientId <tgt-app-id>
```

Account verification applies to interactive sign-in only. Service principal and managed identity
sign-ins are already unambiguous, so no check is needed.

### Switching accounts between runs

If a run folder already holds a session for a different account, the script signs that session out
and prompts for the expected one automatically. Use `-ForceLogin` to force a fresh prompt on both
sides regardless of what is cached.

### Where to run interactive sign-in

The Fabric CLI draws its sign-in prompts with `prompt_toolkit`, which needs the session's standard
output to be a real console. The script hands the sign-in step the console directly, so it works in
any normal terminal, but it still fails if the surrounding session has its output redirected.

Run the script directly:

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json
```

Do not pipe or capture the whole script when signing in interactively, for example
`./Invoke-FabricItemMigration.ps1 ... | Tee-Object run.log` or `$out = ./Invoke-FabricItemMigration.ps1 ...`.
That redirects the session output and breaks the sign-in prompt.

Preflight probes for this and warns before a real run, so run
`-Phase Preflight` from the terminal you intend to use. If the warning appears, switch to a plain
PowerShell terminal, or switch that side to a service principal with `-SourceAuthMode` or
`-TargetAuthMode`, which needs no console at all.

## Parameter reference

Every parameter is optional. Anything you pass explicitly overrides the matching key in
`-ConfigPath`, so one config file can serve many runs with small per-run overrides.

### Phase and configuration

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-Phase` | string | `Preflight`, `Export`, `Import`, `Reference`, `All` | `All` | Which stage to run |
| `-ConfigPath` | string | path | none | JSON configuration file |

`Preflight` validates the CLI version, the resolved settings, and the browser helper's interpreter
without signing in or moving anything.
`Reference` signs in to the target only and lists its items, connections, and warehouse SQL
endpoints so you can fill in `behavior.referenceMap`.

```powershell
# Validate everything before a real run
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json -Phase Preflight

# List target IDs to map cross-tenant references
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json -Phase Reference
```

### Source

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-SourceTenantId` | string | GUID | from config | Entra tenant that owns the source workspace |
| `-SourceWorkspace` | string | name or GUID | from config | Source workspace |
| `-SourceFolder` | string | folder path | whole workspace | Scope the export, for example `Bronze/Ingest` |
| `-Recurse` | switch | present / absent | absent | Include subfolders of `-SourceFolder` |

Folder paths are workspace folders, not disk paths, and are case-sensitive. Nested folders use `/`.

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -SourceFolder 'Dataplatform_Development/Final' -Recurse
```

### Target

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-TargetTenantId` | string | GUID | from config | Entra tenant that owns the target workspace |
| `-TargetWorkspace` | string | name or GUID | from config | Target workspace |
| `-TargetFolder` | string | folder path | workspace root | Destination folder |
| `-PreserveFolderStructure` | switch | present / absent | absent | Rebuild the source tree under `-TargetFolder` instead of flattening |
| `-CreateTargetFolders` | switch | present / absent | absent | Create missing destination folders instead of failing |

```powershell
# Keep the same shape
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -SourceFolder 'Bronze' -Recurse `
    -TargetFolder 'Bronze' -PreserveFolderStructure -CreateTargetFolders

# Flatten everything into one destination folder
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -SourceFolder 'Bronze' -Recurse -TargetFolder 'Landing' -CreateTargetFolders
```

### Selection

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-ItemName` | string[] | names, `*` wildcards | all items | Include list |
| `-ItemType` | string[] | see [Item type support](#item-type-support), or `All` | `All` | Type filter |
| `-ExcludeItemName` | string[] | names, `*` wildcards | none | Exclusion list, applied after `-ItemName` |

Filters combine with AND: an item must match the folder, `-ItemName`, and `-ItemType`, and must not
match `-ExcludeItemName`. `-ItemName` also narrows `-Phase Import`, which lets a retry target one item.

```powershell
# Everything whose name starts with pl_, except scratch copies
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -ItemName 'pl_*' -ExcludeItemName '*_scratch','tmp-*'

# Only notebooks and pipelines
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -ItemType Notebook,DataPipeline

# Retry a single item in an existing run folder
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -Phase Import -RetryFailed -ItemName 'pl_fabric_dpm_for_landing_DataEntity'
```

### Staging, rerun, and recovery

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-ExportPath` | string | directory | `.staging` | Base directory holding run folders |
| `-StagingPath` | string | run folder | newest run with a manifest | Pin one exact run folder |
| `-RetryFailed` | switch | present / absent | absent | Reprocess only `Failed` and `Blocked` items. Requires `-Phase Import` |
| `-CleanupExport` | switch | present / absent | absent | Delete `items/` and cached tokens after a clean run. Skipped when the run had failures |
| `-Overwrite` | switch | present / absent | absent | Replace items that already exist in the target |

Without `-Overwrite`, an item that already exists is reported as `Skipped` rather than replaced.

```powershell
# Export today, import later from that exact folder
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json -Phase Export -ExportPath D:\waves
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json -Phase Import `
    -StagingPath D:\waves\run-20260903-195426_fabric-AI-and-Data_Dataplatform_Development-Final

# Retry what failed, then tidy up when it all lands
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -Phase Import -RetryFailed -ContinueOnError -CleanupExport
```

### Reference remapping

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-NoRemapReferences` | switch | present / absent | absent (remapping on) | Import definitions byte-for-byte, without rewriting object IDs |

Remapping is on by default because Fabric rejects a definition that references an object ID from
another tenant. Turn it off only when migrating within a single tenant and automatic remapping
is disabled. Lakehouses and warehouses can be resolved by workspace/type/name with
`behavior.autoRemapReferences`, or mapped manually in `behavior.referenceMap`.
The explicit map accepts any string, not just GUIDs, including SQL endpoint hostnames.
See [Cross-tenant references](#cross-tenant-references).

### Error handling

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-SkipUnsupportedTypes` | switch | present / absent | absent | Report types with no exportable definition as `Skipped` instead of `Failed` |
| `-ContinueOnError` | switch | present / absent | absent | Keep processing after an item-level failure |
| `-MaxRetry` | int | `1`–`10` | `3` | Attempts per Fabric CLI call before a step is treated as failed |

### Authentication

| Parameter | Type | Values | Default | Description |
|-----------|------|--------|---------|-------------|
| `-AuthMode` | string | `Interactive`, `ServicePrincipal`, `ManagedIdentity`, `Current` | `Interactive` | Default sign-in mode for both sides |
| `-SourceAuthMode` | string | same as `-AuthMode` | `-AuthMode` | Source-side override |
| `-TargetAuthMode` | string | same as `-AuthMode` | `-AuthMode` | Target-side override |
| `-SourceAccount` | string | UPN | none | Expected source sign-in, enforced for interactive mode |
| `-TargetAccount` | string | UPN | none | Expected target sign-in, enforced for interactive mode |
| `-SourceClientId` | string | GUID | none | Service principal or managed identity for the source |
| `-TargetClientId` | string | GUID | none | Service principal or managed identity for the target |
| `-ForceLogin` | switch | present / absent | absent | Sign stored sessions out first, forcing a fresh prompt on both sides |

`Current` reuses whatever `fab` session already exists and skips sign-in entirely — useful for a
single-tenant run, but it cannot serve two tenants at once. Secrets come from
`FABRIC_SOURCE_CLIENT_SECRET` and `FABRIC_TARGET_CLIENT_SECRET`, never from the config file.

```powershell
# Interactive source, service principal target
$env:FABRIC_TARGET_CLIENT_SECRET = (Get-Secret -Name fabric-tgt-spn -AsPlainText)
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -SourceAuthMode Interactive -SourceAccount 'alice@sourcetenant.onmicrosoft.com' `
    -TargetAuthMode ServicePrincipal -TargetClientId <tgt-app-id>

# Fully unattended
$env:FABRIC_SOURCE_CLIENT_SECRET = (Get-Secret -Name fabric-src-spn -AsPlainText)
$env:FABRIC_TARGET_CLIENT_SECRET = (Get-Secret -Name fabric-tgt-spn -AsPlainText)
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json `
    -AuthMode ServicePrincipal -SourceClientId <src-app-id> -TargetClientId <tgt-app-id> `
    -ContinueOnError
```

### Common PowerShell parameters

| Parameter | Description |
|-----------|-------------|
| `-WhatIf` | Show planned actions without changing either tenant |
| `-Verbose` | Echo every underlying `fab` invocation |
| `-ErrorAction` | Standard PowerShell error handling |

`-WhatIf` still signs in and reads the source, because it has to resolve the real item list to tell
you what would move. It never writes to the target.

### Environment variables

| Variable | Purpose |
|----------|---------|
| `FABRIC_SOURCE_CLIENT_SECRET` | Source service principal secret |
| `FABRIC_TARGET_CLIENT_SECRET` | Target service principal secret |
| `FAB_EXE` | Explicit path to `fab.exe` when it is not on `PATH` |

## Usage scenarios

### Migrate specific items by name

```powershell
./Invoke-FabricItemMigration.ps1 `
    -SourceTenantId <src-guid> -SourceWorkspace 'fabric-Dev' `
    -TargetTenantId <tgt-guid> -TargetWorkspace 'fabric-Prod' `
    -ItemName 'nb_ingest_incidents', 'pl_daily_load'
```

### Migrate every item of a given type

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -ItemType Notebook, DataPipeline, SemanticModel
```

### Migrate one source folder into a different target folder, flattened

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -SourceFolder 'Bronze/Ingest' -TargetFolder 'Landing' -CreateTargetFolders
```

### Migrate a folder tree and keep the same shape

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -SourceFolder 'Bronze' -Recurse `
    -TargetFolder 'Bronze' -PreserveFolderStructure -CreateTargetFolders
```

### Migrate into the target workspace root, no folders

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -SourceFolder 'Bronze' -Recurse -TargetFolder ''
```

### Split the phases across sessions or machines

```powershell
# Session 1, source tenant credentials
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -Phase Export -StagingPath ../.staging/wave-01

# Session 2, target tenant credentials. Copy ../.staging/wave-01 across first if needed.
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -Phase Import -StagingPath ../.staging/wave-01 -Overwrite
```

### Unattended run with service principals

```powershell
$env:FABRIC_SOURCE_CLIENT_SECRET = $srcSecret
$env:FABRIC_TARGET_CLIENT_SECRET = $tgtSecret

./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -AuthMode ServicePrincipal `
    -SourceClientId <src-app-id> -TargetClientId <tgt-app-id> `
    -ContinueOnError
```

## Item type support

Migration works through the Fabric item definition APIs, so an item can only move if Fabric can
serialise its definition.

| Supported | Not supported through definitions |
|-----------|-----------------------------------|
| Notebook, DataPipeline, Dataflow, Report, SemanticModel, SparkJobDefinition, Environment, Eventhouse, Eventstream, KQLDatabase, KQLQueryset, KQLDashboard, Reflex, GraphQLApi, CopyJob, VariableLibrary, UserDataFunction, MirroredDatabase | Lakehouse, Warehouse, SQLDatabase, SQL analytics endpoint, MLModel, MLExperiment, Dashboard, Datamart, PaginatedReport |

Unsupported types are reported as `Skipped` when `skipUnsupportedTypes` is on. Create them in the
target workspace first, then migrate the items that depend on them. Adjust the
`behavior.unsupportedTypes` list when Fabric adds definition support for a type.

## Run outputs

Each run writes to its own folder under `exportPath` (default `.staging`). The folder name carries the
timestamp plus the source workspace and folder, so concurrent and repeated runs never collide:

```text
.staging/run-20260903-195426_fabric-AI-and-Data_Dataplatform_Development-Final/
```

Use `-ExportPath` to move the base directory, or `-StagingPath` to pin one exact folder.

The export phase prints the definitions folder so you can inspect what was pulled before it is
imported. To discard it afterwards, set `-CleanupExport` (or `behavior.cleanupExport`). Cleanup
removes `items/` and the cached tokens in `.fabconfig/`, keeps `manifest.json` and both reports, and
is skipped entirely when the run had failures so a retry still has the definitions.

| File | Purpose |
|------|---------|
| `manifest.json` | Per-item source path, target path, export status, import status. Drives the import phase |
| `report.csv` | Flat summary for sharing or tracking, including the remediation for each failure |
| `report.json` | Full detail including CLI error text |
| `items/` | Exported item definitions, grouped by source folder |
| `remapped/` | Copies rewritten with target-tenant IDs, which are what actually get imported |
| `.fabconfig/` | Per-tenant CLI token stores, so the source and target sessions do not collide |

Each item ends in one of these states:

| Status | Meaning |
|--------|---------|
| `Succeeded` | Imported into the target |
| `Skipped` | Already exists without `-Overwrite`, or the type has no exportable definition |
| `Failed` | The API rejected it. The summary prints the specific fix |
| `Blocked` | Depends on something that failed or was blocked. Nothing is wrong with the item itself |

Failures are grouped into a **Next steps** list at the end of the run, deduplicated by remediation,
so repeated causes appear once with the affected items beside them.

Exit codes:

| Code | Meaning |
|------|---------|
| 0 | Everything succeeded |
| 1 | Fatal error, for example sign-in or workspace resolution failed |
| 2 | Run completed but items were left `Failed` or `Blocked`. Check `report.csv` |

## Repeatable execution

The runbook in [docs/fabric-migration-runbook.md](docs/fabric-migration-runbook.md) covers the full
repeatable procedure. The short version:

1. Keep one config file per migration route, for example `migration.dev-to-prod.json`.
2. Always run `-Phase Preflight` then `-WhatIf` before a real run.
3. Keep the run folder. It is the audit trail and the retry source.
4. To retry only the failures, filter `report.csv` for `Failed`, then re-run with `-ItemName` limited to those names.
5. Re-running the same migration is safe: without `-Overwrite` existing items are skipped, with `-Overwrite` they are replaced.

## Rerun and recovery

The run folder is resumable, so you never have to redo work that already succeeded.

### Run one phase at a time

```powershell
# Export only - reads the source tenant, writes definitions to disk, touches nothing in the target
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json -Phase Export

# Import only - signs in to the target tenant and imports from the newest completed run folder
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json -Phase Import
```

### Import from a specific earlier export

An import with no `-StagingPath` picks the newest run folder that holds a `manifest.json`. Point at
an older export by naming its folder:

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -Phase Import -StagingPath ../.staging/run-20260903-195426_fabric-AI-and-Data_Dataplatform_Development-Final
```

### Retry only what failed

After a run that exits with code 2, retry just the failed imports. Items that already succeeded are
left alone, so nothing is re-imported or overwritten:

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json `
    -Phase Import -RetryFailed -ContinueOnError
```

```text
Retrying 1 failed import(s) from ...\run-20260903-200914_SrcWS_Bronze
[OK]   Imported /TgtWS.Workspace/pl_daily.DataPipeline
Exported: 3  Imported: 3  Skipped: 0  Failed: 0
```

Running it again when nothing is left reports `No failed imports to retry` and exits 0, so it is safe
to repeat.

`-RetryFailed` covers import failures. If the **export** failed for some items, start a fresh run
narrowed to those names:

```powershell
$failed = Import-Csv ../.staging/<run>/report.csv | Where-Object Export -eq 'Failed'
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.dev-to-prod.json -ItemName $failed.DisplayName
```

## Cross-tenant references

A Fabric item definition embeds the GUIDs of everything it points at: the workspace it lived in, the
pipelines it invokes, the Lakehouse a notebook is bound to, the connection a copy activity uses. Those
GUIDs mean nothing in another tenant, so an unmodified import is rejected:

```text
[BadRequest] The document creation or update failed because of invalid reference 'd1dd8c1a-...'
```

Remapping is on by default. Turn it off with `-NoRemapReferences` only for a same-tenant move.

### What counts as a reference

A definition is full of GUIDs, and most of them are internal bookkeeping — a single semantic model can
carry hundreds of lineage tags. Scanning all of them produces noise, so only these JSON properties are
treated as pointers to another object:

```text
connection   connectionId   notebookId    pipelineId   artifactId
datasetId    referenceName  dataflowId    objectId     default_lakehouse
```

Warehouse and SQL analytics endpoints are the exception: they appear as an `"endpoint"` **hostname**
rather than a GUID, so they are detected and reported separately.

### 1. Automatic remapping

These are rewritten for you, with no configuration:

| Reference | Resolved from |
|-----------|---------------|
| Source workspace ID | The target workspace resolved at sign-in |
| An item imported earlier in the same run | The ID Fabric assigned it, read back after import |
| An item imported by a previous run | The target workspace inventory, matched on folder, name and type |

The rewrite is a literal string substitution, so the surrounding bytes are untouched and binary parts
survive intact. Remapped copies are written to `<run>/remapped/` and the original export is never
modified, which keeps `-RetryFailed` reproducible and lets you diff the two.

### 2. Dependency ordering

Items are sorted so anything referenced by another item is imported first. A master pipeline that
invokes three child pipelines lands last, once all three have real target IDs:

```text
1. pl_fabric_dpm_cft_to_landing
2. pl_fabric_dpm_file_ingestion_CFTToFabric
...
10. pl_master_v1
11. pl_master_v1_sharyn
```

When an item fails, everything downstream of it is marked `Blocked` rather than attempted, and
blocking propagates transitively — if A fails, B depends on A, and C depends on B, then both B and C
are blocked. Blocked items need no work of their own; fix the root failure and retry.

Reference cycles cannot be ordered. Those items are emitted in export order and may need a second pass.

### 3. Discovering what needs mapping

Run the read-only `Reference` phase against the target tenant:

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath ../config/migration.json -Phase Reference
```

It lists the target workspace items with their IDs, every connection the signed-in account can see
with its type, and the SQL endpoint hostname of each warehouse. The import phase reports the other
half — what is still unresolved and which items need it:

```text
5 reference(s) point at objects that do not exist in the target tenant:
  37dd93b9-ead6-47a9-bcf1-90466a13850d  connection reference outside this migration
      used by: pl_fabric_dpm_for_landing_DataEntity
1 endpoint hostname(s) still point at the source tenant:
  2gwsblg277aullofc2qnwfmbb4-...datawarehouse.fabric.microsoft.com
      used by: pl_master_v1, pl_fabric_dpm_bronzetogold, ...
```

### 4. Manual mapping

Lakehouses, Warehouses, SQL endpoints and connections cannot be migrated by this tool, so their IDs can
never be discovered automatically. Create each object in the target, then record the pairing in
`behavior.referenceMap`:

```json
"referenceMap": {
  "5dd85736-5fed-413f-9692-ce11f694eef0": "<target lakehouse id>",
  "c4c361ff-52b3-421d-bcf0-5425209e3640": "<target connection id>",
  "2gwsblg277aullofc2qnwfmbb4-....datawarehouse.fabric.microsoft.com": "<target endpoint hostname>"
}
```

The map is a plain string substitution, so **keys do not have to be GUIDs** — that last line is how an
embedded warehouse hostname gets rewritten. Blank values are ignored, so the map can be filled in
progressively. Re-run with `-Phase Import -RetryFailed` after each batch.

### Match the connection type, not the name

A connection is only valid if its type matches what the activity expects. Names are a poor guide, and a
plausible-sounding mismatch either fails validation or silently binds to the wrong store. Check the
activity in the exported definition and map to the same type:

| What the definition shows | Connection type required |
|---------------------------|--------------------------|
| Script activity with a `datawarehouse.fabric.microsoft.com` endpoint | Warehouse |
| `"location": { "type": "AzureBlobStorageLocation" }` with `storeSettings` | Azure Blob Storage |
| `"type": "WebActivity"` with `relativeUrl` | WebForPipeline |
| Copy activity with a REST source | RestService |
| Notebook or pipeline bound to a Lakehouse | Lakehouse |

A Fabric Lakehouse connection is not an Azure Blob Storage connection, even when both point at the same
data. Grep the definition for the GUID and read the JSON around it if the right type is not obvious.

### Prefer widening the export over mapping by hand

Every manual entry is a value that can drift. If an unresolved reference is an item the tool *could*
migrate — a notebook or pipeline that simply sits outside the exported folder — it is usually cheaper
to bring it into scope and let automatic remapping handle it:

```jsonc
"source": {
  "folder": "Dataplatform_Development",  // was Dataplatform_Development/Final
  "recurse": true
}
```

Only connections genuinely require manual mapping, because they are tenant-scoped and have no
definition to export.

### Permissions

A correctly mapped connection still fails if the target account cannot use it:

```text
[RequestValidationFailed] User does not have access to the connection used in the Pipeline.
```

Grant the target identity access in **Manage connections and gateways**. This is a permission grant,
not a mapping problem, and no configuration change will work around it.

## Post-migration tasks

Item definitions move, but tenant-scoped bindings do not. After every migration:

* Repoint notebooks and pipelines at the target lakehouse or warehouse. Default lakehouse references are stored by workspace and item GUID.
* Recreate connections and gateways in the target tenant, then rebind pipeline activities and dataflows.
* Rebind semantic models and reports to the target semantic model, and set credentials.
* Recreate shortcuts, since OneLake shortcuts do not cross tenants.
* Recreate schedules, since definition export does not carry job schedules.
* Reapply workspace access, sensitivity labels, and deployment pipeline stages.

## Troubleshooting

| Symptom | Cause and fix |
|---------|---------------|
| PowerShell 7 cannot be found | Install it with `winget install --id Microsoft.PowerShell --source winget`. The script checks `PATH` and standard Windows install locations |
| Windows PowerShell says running scripts is disabled | Follow your organization's execution-policy requirements. To allow local scripts for your user, if permitted: `Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned`. The launcher does not change policy and preserves the caller's effective policy in the child |
| `Missing required settings` | Supply `-ConfigPath .\config\migration.dev.json` (or your configuration path), or pass the source/target settings explicitly |
| `Fabric CLI (fab) was not found` | Follow the project-local installation in [Install](#install), or set `$env:FAB_EXE` to a supported installation |
| `'Context' object has no attribute 'cleanup_context_files'` | The helper was run with an obsolete CLI such as 0.1.10. Install the pinned CLI using Python 3.13 and clear old `FAB_EXE` / `FAB_PYTHON` overrides |
| `FAB_PYTHON must use Python 3.10-3.13` | The browser helper and selected CLI have incompatible runtimes or versions. Clear `$env:FAB_PYTHON` to use the interpreter alongside the CLI |
| `fab` works in the script but not in the terminal | The project-local executable is intentionally outside `PATH`. Use `.\.tools\fabric-cli\Scripts\fab.exe`, or run the migration script directly |
| `Workspace '<name>' was not found` | Wrong tenant signed in, no access, or the name differs. Use the workspace GUID |
| `Workspace name is ambiguous` | Two workspaces share the display name. Use the GUID |
| `No items matched the supplied filters` | Check `SourceFolder` spelling and casing, add `-Recurse`, or widen `ItemType` |
| `session signed in as X but Y was expected` | Browser single sign-on used the wrong account. Sign out of X in the browser, or re-run with `-ForceLogin` |
| `No Windows console found` or `output is redirected` | The session's output is redirected, so the CLI cannot draw its sign-in prompt. Run the script directly without piping or capturing it, in a plain PowerShell terminal. See [Where to run interactive sign-in](#where-to-run-interactive-sign-in) |
| `Could not confirm the signed-in account` | The CLI reported no UPN. Check manually with `fab auth status` |
| Sign-in opens the wrong tenant | Sign out with `fab auth logout`, then rerun; or use a private browser profile |
| `already exists` on import | Expected without `-Overwrite`. Add `-Overwrite` to replace |
| Export succeeds, import fails with a definition error | The target tenant is on an older Fabric release, or the type is not supported there. Check `report.json` for the CLI message |
| Report import fails with `PowerBIEntityNotFound` | The report may still reference its source semantic model. Add the source model ID and existing target model ID to `behavior.referenceMap`, then retry the import. For version 2 report bindings, remapping uses a `semanticmodelid`-only connection string, removing the source workspace and catalog. The target account needs access to the target model, whose schema must support the report |
| Export fails writing a nested report resource with `No such file or directory` | Long Windows paths can exceed the CLI's file I/O limit. The script now stages CLI exports and imports in a short temporary directory, copies definitions to or from the configured run folder, and removes temporary files. Re-export failed items with `-Phase Export`; failed exports cannot be retried with `-RetryFailed` |
| Everything fails after a long idle period | Token expired. Rerun; the script re-authenticates each phase |

Add `-Verbose` to echo every underlying `fab` command, which is the fastest way to reproduce a
failure by hand.

## Launcher regression checks

On Windows with PowerShell 5.1 and PowerShell 7 installed:

```powershell
pwsh -NoProfile -File .\tests\Test-FabricItemMigrationLauncher.ps1
```

These checks exercise both shells, parameter forwarding, inherited dry-run settings, exit codes,
temporary-file cleanup, CLI version rejection, and tenant home isolation. They use a local CLI stub.

To check Windows long-path export and import with the installed CLI's storage utilities:

```powershell
pwsh -NoProfile -File .\tests\Test-FabricItemMigrationPaths.ps1
```

These offline checks cover nested report resources beyond 300 characters, binary and hidden files,
report model remapping, failure propagation, and temporary-file cleanup. Windows transfers need temporary disk space for
one item definition at a time. If your temporary directory is itself deeply nested, use a shorter
`TEMP` and `TMP` directory before starting PowerShell.

To check the browser helper against the installed, pinned CLI:

```powershell
.\.tools\fabric-cli\Scripts\python.exe -m unittest discover -s .\tests -p test_fab_browser_login.py -v
```

These Python tests use isolated temporary homes and mock token requests while blocking network
access. Neither test suite signs in to Fabric or migrates items.

## Limitations

* Cross-tenant migration is a copy, not a move. Source items are never modified or deleted.
* Item GUIDs change in the target tenant, so any hard-coded GUID references need updating.
* Data is not migrated. Only item definitions move. Lakehouse and warehouse contents need a separate data movement path.
* Workspace-level settings, capacity assignment, and permissions are not migrated.
* The script depends on Fabric CLI behaviour. Pin the CLI version in CI to keep runs reproducible.

## References

* [Microsoft Fabric CLI](https://learn.microsoft.com/en-us/rest/api/fabric/articles/fabric-command-line-interface)
* [Fabric REST API - Items](https://learn.microsoft.com/en-us/rest/api/fabric/core/items)
* [Fabric item definitions](https://learn.microsoft.com/en-us/rest/api/fabric/articles/item-management/definitions/notebook-definition)
* [Workspace folders](https://learn.microsoft.com/en-us/fabric/fundamentals/workspaces-folders)
