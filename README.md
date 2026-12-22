# After collaborating with AI, don't forget to clean up unused caches and image files

> **disk-clean (v0.4.0)**: A simple, safe, and efficient Windows disk cleanup CLI (native PowerShell 5.1, zero external dependencies, Agent-friendly).

English | [简体中文](./README.zh-CN.md)

Clean up leftover pip/npm caches, stale `__pycache__`, and temporary files after AI coding sessions. **disk-clean** previews before touching anything, requires explicit confirmation, and moves items to quarantine instead of instant deletion. It never touches your source code.

---

## ⚡ Quick Install

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```
Installs the CLI, adds it to PATH, sets up the MCP bridge, and registers it into Claude Desktop & Claude Code CLI. Run `disk-clean setup` in a new terminal, or ask Claude to "clean up leftover disk caches".

---

## 🛠️ Usage

```bash
disk-clean preview [-Channel <name>] [-SavePlan] [-Json] # Read-only preview (saves plan_id with -Json/-SavePlan)
disk-clean apply [-Channel <name>] [-PlanId <id>] -Confirm [-RequirePlan] [-CommandTimeoutSec <sec>] [-Json]
                                                         # Actually clean (requires -Confirm)
disk-clean restore [index|last] [-Json]                  # List/restore quarantined items ('last' restores latest batch)
disk-clean recycle [-Keep <ids>|-KeepNone] [-Confirm] [-Json]
                                                         # Two-step Recycle Bin cleanup (list first, then keep/purge)
disk-clean status [-Json]                                # Check quarantine holdings & latest report
disk-clean doctor [-Json]                                # Health check (admin rights, tools, disk space)
disk-clean channels [-Json]                              # List default & optional channels (ai-cache/docker/browser/deep...)
disk-clean add <channel> / remove <channel> [-Json]      # Enable or disable a channel
disk-clean audit [-MinSizeMB <size>] [-Json]             # Audit inactive large apps (review only, never auto-deletes)
disk-clean uninstall [-DryRun] [-All] [-Confirm] [-Json] # Remove CLI, PATH, & Claude MCP registrations
```

All commands accept `-Json` for a unified JSON envelope (`schema_version`, `version`, `command`, `ok`, `error`, `data`), consumed directly by the MCP server.

---

## 🛡️ Safety Redlines & Features

1. **Read-Only Preview, `plan_id` Snapshots & Explicit Confirmation**: `preview` never modifies files; `preview -Json` (or `-SavePlan`) saves a 60-minute snapshot (`~\.disk-clean\plans\<plan_id>.json`) and returns `plan_id`. CLI `apply` accepts `-PlanId <id>` / `-RequirePlan`, while MCP `apply` requires both `confirm=True` and a valid `plan_id` from `preview` so the AI only executes what the user saw. Expired quarantine items due for cleanup are also shown in `preview` beforehand.
2. **Quarantine First & Batch Restore**: Target folders are moved to a same-drive quarantine (`<Drive>:\disk-clean-quarantine`, or `~\.disk-clean-quarantine` as the user fallback; legacy `~\.disk-clean\quarantine` items remain readable/restorable) for 7 days with metadata (`channel`, `kind`, `size_bytes`, `batch_id`). Restore a single item or undo the entire last `apply` batch with `disk-clean restore last`.
3. **Two-Step Selective Recycle Bin Cleanup**: Default `apply` never touches the Recycle Bin. Instead, use `disk-clean recycle` to list items in the current user's Recycle Bin (saving a 30-minute snapshot in `~\.disk-clean\recycle_latest.json`), then run `disk-clean recycle -Keep <ids_or_indices> -Confirm` or `-KeepNone -Confirm`. New items added after listing stay untouched, and omitting `-Keep`/`-KeepNone` is rejected. (Via MCP: `recycle_list` then `recycle`.)
4. **Scoped `node-modules` (`workspace_roots`)**: `node-modules` only scans directories configured under `workspace_roots` in `~\.disk-clean\config.json` (empty by default) and requires both `package.json` and a lockfile (`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `bun.lock`, `bun.lockb`).
5. **Optional Channels (`ai-cache`, `docker`, `browser`, `deep`)**: Off by default (run with `-Channel <name>` or enable via `disk-clean add <name>`):
   - `ai-cache`: Clears `uv` cache; reports HuggingFace (`HF_HOME` / `~\.cache\huggingface`) and PyTorch (`TORCH_HOME` / `~\.cache\torch`) model cache sizes read-only (never deleted in `apply`).
   - `docker`: Previews reclaimable stats via `docker system df`; `apply` prunes only dangling images (`docker image prune -f`) and build cache (`docker builder prune -f`), never touching volumes.
6. **External Command Timeouts & Running-Process Skips**: External commands (`pip`, `npm`/`pnpm`/`yarn`, `uv`, `docker`, `dism.exe`) close `stdin` immediately and enforce per-command timeouts (60s default, 120s `docker`, 600s `deep`, overridable via `-CommandTimeoutSec`), killing hung process trees on timeout. Active processes automatically skip their caches (`chrome`/`msedge` for `browser`; `wuauserv`/`TiWorker`/`TrustedInstaller`/`wuauclt` for Windows Update cache).
7. **Symmetric Uninstall & Concurrency Lock**: `uninstall` removes `~\.disk-clean`, cleans user `PATH`, and unregisters `disk-clean` from Claude Desktop (`claude_desktop_config.json`, backed up to `.bak`) and Claude Code CLI (`claude mcp remove` / `~\.claude.json`), while preserving `~\.disk-clean-quarantine` unless `-All -Confirm` is passed. A global mutex lock prevents concurrent `apply` / `restore` / `uninstall` / `recycle -Confirm` runs, and C# `SafeDelete` skips symlink/junction targets.
8. **System-Level Hard Blocklist**: Strictly excludes critical system paths (`C:\Windows`, `WindowsApps`, Volume Snapshots, Recovery, etc.) with early pruning and prefix-based target validation during scans/actions to ensure system stability.
9. **Inactive App Audit & Smart Low-Yield Sensing**: `audit` dynamically sets size thresholds based on available disk space to uncover long-inactive heavy apps/tools without auto-deleting, and `apply` hints at `audit` when space freed is minimal on a tight drive.

---

> It's not perfect yet, but will be continuously maintained and updated.  
> Contact: TimmyFF63@gmail.com

## License

[MIT](./LICENSE)
