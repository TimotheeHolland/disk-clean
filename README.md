# After collaborating with AI, don't forget to clean up unused caches and image files

> **disk-clean (v0.4.0)**: A simple, safe, and efficient Windows disk cleanup CLI & MCP server (native PowerShell 5.1 + embedded C#, zero external runtime dependencies, Agent-friendly).

English | [简体中文](./README.zh-CN.md)

Clean up leftover pip/npm/uv caches, Docker dangling images/build cache, stale `__pycache__`, and old temporary files after AI coding sessions. **disk-clean** previews before touching anything, enforces `plan_id` snapshots for AI calls, moves recoverable folders to quarantine instead of instant deletion, and never touches your source code.

---

## ⚡ Quick Install

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```

Installs the `disk-clean` CLI into `~\.disk-clean` and user `PATH`, installs the Python `mcp` SDK bridge (`mcp/server.py`), and registers it into **Claude Desktop** and **Claude Code CLI**. Run `disk-clean setup` in a new terminal, or ask Claude to "clean up leftover disk caches".

---

## 🛠️ CLI Usage

```bash
disk-clean preview [-Channel <name>] [-SavePlan] [-Json]
                                                # Read-only scan (saves a 60-min plan_id with -Json/-SavePlan)
disk-clean apply [-Channel <name>] [-PlanId <id>] -Confirm [-RequirePlan] [-CommandTimeoutSec <sec>] [-Json]
                                                # Execute cleanup (requires -Confirm)
disk-clean restore [index|path|last] [-Json]    # List or restore quarantined items ('last' restores latest batch)
disk-clean recycle [-Keep <ids>|-KeepNone] [-Confirm] [-Json]
                                                # Two-step Recycle Bin cleanup (list first, then -Keep/-KeepNone)
disk-clean status [-Json]                       # Show quarantine holdings, enabled channels, & latest report
disk-clean doctor [-Json]                       # Health check (version, PS, admin rights, tools, free space)
disk-clean channels [-Json]                     # List default & optional channels and enabled state
disk-clean add <channel> / remove <channel> [-Json]
                                                # Enable or disable a cleanup channel in config.json
disk-clean audit [-MinSizeMB <N>] [-StaleDays <90>] [-Json]
                                                # Audit inactive large apps (adaptive threshold, read-only)
disk-clean setup [-Json]                        # Initialize default config.json, logs dir, & run doctor
disk-clean update [-Json]                       # Show current version & upgrade instructions
disk-clean uninstall [-DryRun] [-All] [-Confirm] [-Json]
                                                # Remove CLI, PATH, & Claude MCP registrations (-All deletes quarantine)
disk-clean skill-link <dir>                     # Export disk-clean.ps1 + SKILL.md for another AI agent
```

All commands (except `help` and `skill-link`) accept `-Json` to emit a unified UTF-8 JSON envelope (`schema_version`, `version`, `command`, `ok`, `error`, `data`) with non-zero exit codes on failure.

---

## 📦 Cleanup Channels

| Channel | Level | Default | What it cleans / reports |
|---|---|---|---|
| `windows` | default | On | User/system Temp (keeps files < 24h), Windows Update download cache (skipped if `wuauserv`/`TiWorker`/`TrustedInstaller`/`wuauclt` is running), Explorer `thumbcache_*.db`/`iconcache_*.db`, CrashDumps/Minidumps. **Never** touches Recycle Bin. |
| `pip` | default | On | `pip` cache directories + `python -m pip cache purge`. |
| `npm` | default | On | `npm-cache`, `Yarn\Cache` / `Berry\cache`, `npm cache clean --force`, `pnpm store prune`, `yarn cache clean`. |
| `node-modules` | default | On | Stale `node_modules` (> 120 days) **only** inside user-configured `workspace_roots` where both `package.json` and a lockfile (`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `bun.lock`, `bun.lockb`) exist. Moved to quarantine. |
| `python-cache` | default | On | `__pycache__` and `.pytest_cache` across `scan_roots` (pruning `.git`, `.venv`, `venv`, `site-packages`, `python.exe`/`pyvenv.cfg`, and system dirs). Moved to quarantine. |
| `browser` | optional | Off | Chrome & Edge `Cache` / `Code Cache` (automatically skipped per browser if `chrome` or `msedge` is running). |
| `deep` | optional | Off | `dism.exe /Online /Cleanup-Image /StartComponentCleanup /NoRestart` (requires admin, 600s timeout). |
| `ai-cache` | optional | Off | Clears `uv` cache (`uv\cache` + `uv cache clean`); reports HuggingFace (`HF_HOME` / `~\.cache\huggingface`) and PyTorch (`TORCH_HOME` / `~\.cache\torch`) sizes **read-only** (never deleted in `apply`). |
| `docker` | optional | Off | Previews reclaimable space via `docker system df`; `apply` runs `docker image prune -f` and `docker builder prune -f` only (Local Volumes reported read-only, **never** pruned). |

Run an optional channel once with `disk-clean preview -Channel <name>`, or enable it persistently with `disk-clean add <name>`.

---

## 🤖 MCP Server Tools (`mcp/server.py`)

`setup.ps1` registers `disk-clean` as an MCP server for Claude Desktop and Claude Code CLI. Every tool invokes `disk-clean.ps1 -Json` with `stdin` closed and surfaces CLI failures or non-zero exit codes as MCP `ToolError`:

- `preview(channel="")`: Read-only scan; returns `data.plan_id` (60-minute snapshot in `~\.disk-clean\plans\<plan_id>.json`).
- `apply(confirm, plan_id="", channel="")`: Requires `confirm=True` **and** a valid `plan_id` from `preview` (passes `-Confirm -PlanId <id> -RequirePlan`), guaranteeing the AI only executes what was previewed.
- `restore(index="")`: List quarantined items, or restore by index, original path, or `"last"` (most recent `apply` batch).
- `recycle_list()`: Read-only list of items in the current user's Recycle Bin (`$Recycle.Bin\<SID>`), saving a 30-minute snapshot (`~\.disk-clean\recycle_latest.json`).
- `recycle(keep=None, keep_none=False, confirm=False)`: Permanently deletes unkept Recycle Bin items. Requires `confirm=True` and **either** explicit `keep` IDs/indices (e.g. `keep=["$R1234"]`) **or** `keep_none=True` (empty or conflicting arguments are rejected).
- `status()`, `doctor()`, `channels()`, `audit(min_size_mb=0, stale_days=90)`: Read-only inspection and adaptive inactive-app audit.

---

## ⚙️ Configuration (`~\.disk-clean\config.json`)

Created on first `disk-clean setup`:
- `workspace_roots` (`[]` by default): Add your development folders (e.g. `["D:\\projects"]`) to enable `node-modules` scanning; directories outside `workspace_roots` are never scanned for `node_modules`.
- `quarantine_days` (`7`), `temp_keep_hours` (`24`), `stale_node_modules_days` (`120`), `scan_roots` (`["C:\\", "D:\\", "E:\\"]`), `exclude_dirs`, `enabled_channels`.

---

## 🛡️ Safety Redlines & Features

1. **Read-Only Preview, `plan_id` Snapshots & Explicit Confirmation**: Plain `preview` is strictly disk read-only; `preview -Json` / `-SavePlan` persists a 60-minute `plan_id` snapshot, and `apply` refuses to run without `-Confirm` (and `-PlanId` via MCP). Expired quarantine items due for purge are listed in `preview` beforehand.
2. **Quarantine First & Batch Restore**: Folder targets (`node_modules`, `__pycache__`) move to `<Drive>:\disk-clean-quarantine` (falling back to `~\.disk-clean-quarantine` on the system drive; legacy `~\.disk-clean\quarantine` items remain readable/restorable) for 7 days with metadata (`channel`, `kind`, `size_bytes`, `batch_id`). Restore one item or undo the entire last batch with `disk-clean restore last`. Items without a valid timestamp are never auto-purged, and restore conflicts are rejected without nesting.
3. **Two-Step Selective Recycle Bin Cleanup**: Default `apply` never empties the Recycle Bin. `recycle` lists current-user `$R`/`$I` pairs first, requires explicit `-Keep` or `-KeepNone` with `-Confirm`, leaves post-snapshot items untouched, and rejects expired (> 30 min) snapshots.
4. **External Command Timeouts & Busy-Process Skips**: External commands (`pip`, `npm`/`pnpm`/`yarn`, `uv`, `docker`, `dism.exe`) close `stdin` immediately and enforce timeouts (60s default, 120s `docker`, 600s `deep`, overridable via `-CommandTimeoutSec`), killing hung process trees on timeout. Active browsers (`chrome`/`msedge`) and Windows Update services/processes skip their caches automatically.
5. **Prefix Guardrails, C# Safe Delete & Concurrency Lock**: `Test-SafeTarget` denies UNC/device paths, drive roots, system directory prefixes, and symlinks/junctions, permitting system cache targets only via an action-scoped whitelist. Embedded C# `DiskCleanFast.SafeDelete` never traverses into symlink/junction targets. A per-user global mutex prevents concurrent `apply` / `restore` / `uninstall` / `recycle -Confirm` runs.
6. **Symmetric Uninstall**: `uninstall` removes `~\.disk-clean`, cleans user `PATH`, and unregisters `disk-clean` from Claude Desktop (`claude_desktop_config.json`, backed up to `.bak`) and Claude Code CLI (`claude mcp remove` / `~\.claude.json`), while preserving `~\.disk-clean-quarantine` (and migrating any legacy items) unless `-All -Confirm` is passed.
7. **Adaptive Inactive App Audit & Low-Yield Hint**: `audit` uses an adaptive size threshold based on free disk space (1024 MB when <= 15 GB free, 768 MB when <= 30 GB, else 500 MB) without auto-deleting; `apply` suggests `audit` when space freed is < 500 MB on a tight drive (< 15 GB free).

---

> It's not perfect yet, but will be continuously maintained and updated.  
> Contact: TimmyFF63@gmail.com

## License

[MIT](./LICENSE)
