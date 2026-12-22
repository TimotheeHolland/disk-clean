---
name: disk-clean
description: Safely free disk space on Windows by cleaning leftover caches (pip/npm caches, orphaned or stale node_modules, __pycache__, temp files) and auditing long-inactive large apps. Preview first, then apply only with explicit user confirmation. Use when the user asks to free up disk space or clean leftover caches.
---

# disk-clean (v0.4.0)

A fast, preview-first Windows disk-cleanup tool. It never touches source code or critical system directories, and quarantines recoverable folders for 7 days instead of deleting them outright.

## Install

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```

Installs the `disk-clean` CLI into PATH and registers it as an MCP server for Claude Desktop and Claude Code CLI.

## Safe workflow

1. **Preview first** — read-only report (saves a 60-minute `plan_id` snapshot under `~\.disk-clean\plans\<plan_id>.json` when run with `-Json` or `-SavePlan`, or via MCP `preview`):
   `disk-clean preview`
2. **Apply only with explicit confirmation** (and pass `plan_id` from `preview` when using MCP `apply`, or `-PlanId <id>` on CLI):
   `disk-clean apply -Confirm`
3. **Audit heavy inactive apps (optional, read-only)**:
   `disk-clean audit` (uses adaptive size threshold based on free disk space; never auto-deletes)

## Commands

```text
disk-clean preview [-Channel <name>] [-SavePlan] [-Json] Scan and report only (never deletes; -Json/-SavePlan saves plan_id)
disk-clean apply [-Channel <name>] [-PlanId <id>] -Confirm [-RequirePlan] [-CommandTimeoutSec <sec>] [-Json]
                                                         Actually clean (requires -Confirm)
disk-clean restore [N|last] [-Json]                      List / restore quarantined items ('last' restores latest batch)
disk-clean recycle [-Keep <ids>|-KeepNone] [-Confirm] [-Json]
                                                         List current user's Recycle Bin, then keep/purge with -Confirm
disk-clean status [-Json]                                Quarantine + latest report
disk-clean doctor [-Json]                                Health check (admin status, tools, free space)
disk-clean channels [-Json]                              List default & optional channels (ai-cache, docker, browser, deep)
disk-clean add <channel> / remove <channel> [-Json]      Enable / disable a channel
disk-clean audit [-MinSizeMB N] [-Json]                  Audit inactive large apps (review only)
disk-clean uninstall [-DryRun] [-All] [-Confirm] [-Json] Remove CLI, PATH, & Claude MCP registrations
```

All commands support `-Json` returning a unified envelope (`schema_version`, `version`, `command`, `ok`, `error`, `data`).

## Safety

- `preview`, `audit`, and `recycle` (without `-Confirm`) are read-only; `apply` and `recycle` execution refuse to run without `-Confirm`. MCP `apply` also enforces `plan_id` (`-PlanId <id> -RequirePlan`) so only the exact previewed operations execute. Any expired quarantine items due for removal are listed in `preview` first.
- Default `apply` does NOT empty the Windows Recycle Bin. Use the two-step `recycle` flow (`recycle` / MCP `recycle_list` -> `recycle -Keep <ids> -Confirm` or `-KeepNone -Confirm`), which saves a 30-minute snapshot (`~\.disk-clean\recycle_latest.json`), leaves post-snapshot items untouched, and rejects empty `-Keep`/`-KeepNone`.
- Optional channels (`ai-cache`, `docker`, `browser`, `deep`) are off by default: `ai-cache` clears `uv` cache while reporting HuggingFace (`HF_HOME` / `~\.cache\huggingface`) and PyTorch (`TORCH_HOME` / `~\.cache\torch`) caches read-only; `docker` reports reclaimable stats via `docker system df` and prunes only dangling images (`docker image prune -f`) and build cache (`docker builder prune -f`), never volumes.
- External commands close `stdin` and enforce timeouts (60s default, 120s `docker`, 600s `deep`, overridable via `-CommandTimeoutSec`), killing hung process trees on timeout. Active processes automatically skip their caches (`chrome`/`msedge` for `browser`; `wuauserv`/`TiWorker`/`TrustedInstaller`/`wuauclt` for Windows Update cache).
- `node-modules` only scans `workspace_roots` configured in `~\.disk-clean\config.json` (empty by default) and requires both `package.json` and a lockfile (`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `bun.lock`, `bun.lockb`).
- Critical system directories (`C:\Windows`, `WindowsApps`, `$Recycle.Bin`, `System Volume Information`, `Recovery`, `Boot`, `EFI`) and symlinks/junctions are hard-excluded and guarded by prefix-based target checks; directory deletions use C# `SafeDelete` to preserve symlink/junction targets.
- A global mutex lock prevents concurrent `apply` / `restore` / `uninstall` / `recycle -Confirm` runs. `uninstall` symmetrically removes Claude Desktop and Claude Code MCP registrations (with `.bak` backups) while preserving `~\.disk-clean-quarantine` unless `-All -Confirm` is passed.
- Temp folders keep files modified within the last 24 hours to protect active apps.
- Folder targets (`node_modules`, `__pycache__`) move to quarantine (`<Drive>:\disk-clean-quarantine` or `~\.disk-clean-quarantine`; legacy `~\.disk-clean\quarantine` remains readable/restorable) for 7 days and are recoverable via `restore` (or `restore last` for the latest batch).
