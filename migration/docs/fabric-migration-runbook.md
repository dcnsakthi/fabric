---
title: Fabric Cross-Tenant Migration Runbook
description: Repeatable step-by-step procedure for migrating Microsoft Fabric items between tenant workspaces, including wave planning, verification, retry, and rollback.
author: Sakthi
ms.date: 2026-09-03
ms.topic: how-to
keywords:
  - runbook
  - microsoft fabric
  - migration
  - fabric cli
estimated_reading_time: 10
---

## Purpose

This runbook is the repeatable procedure for every execution of
[scripts/Invoke-FabricItemMigration.ps1](../scripts/Invoke-FabricItemMigration.ps1). Follow it as
written for each migration wave. Concepts and parameter reference live in the
[README](../README.md); this document is the operational checklist.

## Roles

| Role | Responsibility |
|------|----------------|
| Migration operator | Runs the script, captures run folders, reports status |
| Source workspace admin | Grants read access to the source account, confirms the item list is final |
| Target workspace admin | Grants Contributor to the target account, creates lakehouses and connections up front |
| Data owner | Signs off on post-migration validation |

The source and target accounts are normally two different identities in two different tenants.
Agree both UPNs before starting and record them in the config file.

## One-time setup

Complete once per workstation or build agent.

1. Install PowerShell 7 and the Fabric CLI.

   ```powershell
   winget install --id Microsoft.PowerShell --source winget
   py -3.13 -m venv .\.tools\fabric-cli
   .\.tools\fabric-cli\Scripts\python.exe -m pip install -r .\requirements-fabric-cli.txt
   .\.tools\fabric-cli\Scripts\fab.exe --version
   ```

   Run the CLI installation commands from the `Migration` directory. Python 3.13 must be
   installed; the pinned CLI does not support Python 3.14. Clear any old `FAB_EXE` or `FAB_PYTHON`
   overrides to let the script select the project-local installation automatically.

   The migration script can be invoked directly from Windows PowerShell 5.1; it starts the
   installed PowerShell 7 runtime automatically. Python is required by the CLI, but virtual
   environment activation is not required. Local script execution must be allowed by your
   organization's execution policy.

2. Clone or open this folder, then create a config for the migration route.

   ```powershell
   Copy-Item config/migration.sample.json config/migration.dev-to-prod.json
   ```

3. Fill in `source.tenantId`, `source.workspace`, `target.targetTenantId`, and
   `target.targetWorkspace`. Leave `selection` broad for now; each wave narrows it with parameters.

4. Set `auth.sourceAccount` and `auth.targetAccount` to the two UPNs you will sign in with. The
   script prompts for each by name and fails the run if a different account signs in. Use
   `auth.sourceAuthMode` and `auth.targetAuthMode` when the two sides use different mechanisms, for
   example an interactive source and a service principal target.

5. Validate the local configuration and CLI installation. This does not sign in or confirm tenant access.

   ```powershell
   ./scripts/Invoke-FabricItemMigration.ps1 -ConfigPath config/migration.dev-to-prod.json -Phase Preflight
   ```

6. Record the config file path and the agreed wave plan in the change log at the end of this document.

## Plan the waves

Migrate in waves rather than all at once. A wave is a set of items that can be validated together.

| Wave | Typical content | Why it is first |
|------|-----------------|-----------------|
| 0 | Lakehouses, warehouses, connections, gateways | Created by hand in the target tenant; they cannot be exported |
| 1 | Environments, VariableLibrary, notebooks with no dependencies | No downstream impact |
| 2 | Notebooks and Spark job definitions | Depend on wave 0 and 1 |
| 3 | Dataflows and data pipelines | Depend on notebooks and connections |
| 4 | Semantic models | Depend on lakehouse and warehouse tables |
| 5 | Reports and dashboards | Depend on semantic models |

Confirm wave 0 is complete in the target tenant before running the script for wave 1.

## Per-run procedure

Run these steps for every wave. Do not skip steps 2 and 3.

### Step 1 - open a clean session

```powershell
Set-Location '<repo>/Migration/scripts'
$config = '../config/migration.dev-to-prod.json'
$wave   = 'wave-02-notebooks'
```

Using a fixed `-StagingPath` per wave keeps run folders self-describing and makes retries obvious.

### Step 2 - preflight

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath $config -Phase Preflight
```

**Expected**: the resolved source, target, types, names, and auth mode are echoed and
`Preflight checks passed` is printed. Nothing in either tenant is touched.

**Stop if**: any setting is wrong. Fix the config or add an override parameter; do not proceed.

### Step 3 - dry run

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath $config `
    -ItemType Notebook, SparkJobDefinition `
    -SourceFolder 'Bronze' -Recurse `
    -TargetFolder 'Bronze' -PreserveFolderStructure -CreateTargetFolders `
    -StagingPath "../.staging/$wave" `
    -WhatIf
```

**Expected**: a table listing every item, its source folder, and its computed target folder, with
status `WhatIf`.

`-WhatIf` signs in to both tenants read-only so it can list the real inventory and resolve the target
workspace. It writes nothing to either tenant.

**Stop if**: the item count or the target folders are not what the wave plan says. Adjust
`-ItemName`, `-ItemType`, `-SourceFolder`, `-Recurse`, or `-ExcludeItemName` until the list is exact.

### Step 4 - execute

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath $config `
    -ItemType Notebook, SparkJobDefinition `
    -SourceFolder 'Bronze' -Recurse `
    -TargetFolder 'Bronze' -PreserveFolderStructure -CreateTargetFolders `
    -StagingPath "../.staging/$wave" `
    -ContinueOnError
```

Sign in to the **source** tenant when the first browser prompt appears, and to the **target** tenant
when the second appears. The prompt names the account it expects. The script isolates the two token
stores so a source session and a target session can belong to different accounts at the same time.

If browser single sign-on picks the wrong account, the run stops with a mismatch error. Sign out of
that account in the browser, or re-run the step with `-ForceLogin` and choose from the prompt.

**Expected**: an `Exported / Imported / Skipped / Failed` summary and exit code 0.

### Step 5 - capture the result

```powershell
$LASTEXITCODE
Import-Csv "../.staging/$wave/report.csv" | Format-Table -AutoSize
```

| Exit code | Action |
|-----------|--------|
| 0 | Continue to step 6 |
| 2 | One or more items failed. Go to [Retry failures](#retry-failures) |
| 1 | Fatal error. Read the message, fix, then rerun from step 2 |

Archive the run folder. It contains the manifest, the exported definitions, and the CLI error text
for every failure, and it is the evidence for sign-off.

### Step 6 - verify in the target workspace

* Every item in `report.csv` with `Import = Succeeded` exists in the target workspace, in the expected folder.
* Item counts per type match the dry-run list.
* Open one notebook, one pipeline, and one report and confirm they load without a definition error.

### Step 7 - rebind

Definitions move, bindings do not. For this wave:

* Set the default lakehouse on each migrated notebook.
* Repoint pipeline activities at target-tenant connections.
* Rebind semantic models and reports, then set credentials.
* Recreate schedules.

### Step 8 - sign off

Record the wave in the change log with the run folder path, exit code, item counts, and the data
owner sign-off.

## Retry failures

The report gives you the exact retry list.

```powershell
$failed = Import-Csv "../.staging/$wave/report.csv" |
    Where-Object { $_.Export -eq 'Failed' -or $_.Import -eq 'Failed' }

$failed | Format-Table DisplayName, Type, Export, Import, Message -AutoSize

./Invoke-FabricItemMigration.ps1 -ConfigPath $config `
    -ItemName $failed.DisplayName `
    -SourceFolder 'Bronze' -Recurse `
    -TargetFolder 'Bronze' -PreserveFolderStructure -CreateTargetFolders `
    -StagingPath "../.staging/$wave-retry" `
    -Overwrite -ContinueOnError
```

If only the import failed and the definitions already exported cleanly, rerun the import alone
against the original run folder:

```powershell
./Invoke-FabricItemMigration.ps1 -ConfigPath $config `
    -Phase Import -StagingPath "../.staging/$wave" -Overwrite -ContinueOnError
```

## Re-running a completed wave

Re-running is safe and is the normal way to promote an updated definition.

* Without `-Overwrite`, items that already exist in the target are reported as `Skipped`.
* With `-Overwrite`, existing items are replaced with the newly exported definition.
* Rebinding from step 7 must be re-checked after any overwrite, because replacing a definition can reset a default lakehouse reference.

## Rollback

There is no automated rollback, because the script only ever creates or replaces items in the target
tenant. Source items are never modified.

| Situation | Rollback |
|-----------|----------|
| Wave imported items that should not exist | Delete them in the target workspace; `report.csv` is the exact list |
| Overwrite replaced a good definition | Re-import the previous run folder for those items with `-Phase Import -Overwrite` |
| Target workspace is unusable | Restore from the target tenant's own backup or deployment pipeline stage |

Keep the previous wave's run folder until the next wave is signed off; it is the only local copy of
the prior definitions.

## Scheduled and pipeline execution

For unattended runs, use service principals and pass secrets from a secret store, never from the
config file.

```powershell
$env:FABRIC_SOURCE_CLIENT_SECRET = $env:SRC_SPN_SECRET
$env:FABRIC_TARGET_CLIENT_SECRET = $env:TGT_SPN_SECRET

./Invoke-FabricItemMigration.ps1 `
    -ConfigPath ./config/migration.dev-to-prod.json `
    -AuthMode ServicePrincipal `
    -SourceClientId $env:SRC_SPN_APPID `
    -TargetClientId $env:TGT_SPN_APPID `
    -StagingPath "./.staging/$env:BUILD_BUILDNUMBER" `
    -Overwrite -ContinueOnError

if ($LASTEXITCODE -eq 1) { throw 'Fabric migration failed' }
if ($LASTEXITCODE -eq 2) { Write-Warning 'Fabric migration completed with item failures' }
```

Pipeline guidance:

* Install the committed `requirements-fabric-cli.txt` using a supported Python runtime so the CLI version stays reproducible.
* Publish the run folder as a build artifact.
* Fail the build on exit code 1 and raise a warning on exit code 2.
* Enable **Service principals can use Fabric APIs** in both tenants before the first automated run.

## Change log

| Date | Wave | Config | Run folder | Items | Exit code | Operator | Sign-off |
|------|------|--------|------------|-------|-----------|----------|----------|
| | | | | | | | |
