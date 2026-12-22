"""MCP server for disk-clean.

Bridges the PowerShell CLI (disk-clean.ps1) to any MCP-capable agent using the
unified -Json envelope.
Safety: preview / audit / recycle_list are read-only; apply requires confirm=True
and a valid plan_id from preview; recycle requires confirm=True and explicit
keep IDs or keep_none=True.
"""
import json
import os
import subprocess
from typing import Any, List, Optional

try:
    from mcp.server.mcpserver import MCPServer as _Server  # mcp 2.x
    from mcp.server.mcpserver.exceptions import ToolError
except ImportError:
    try:
        from mcp.server.fastmcp import FastMCP as _Server  # mcp 1.x
        try:
            from mcp.server.fastmcp.exceptions import ToolError
        except ImportError:
            class ToolError(Exception):
                pass
    except ImportError:  # fallback to the standalone fastmcp package
        from fastmcp import FastMCP as _Server
        try:
            from fastmcp.exceptions import ToolError
        except ImportError:
            class ToolError(Exception):
                pass


def _find_ps1() -> str:
    here = os.path.dirname(os.path.abspath(__file__))
    local = os.path.join(here, "disk-clean.ps1")
    if os.path.exists(local):
        return local
    # Fallback for running from the source checkout (mcp/server.py -> ../disk-clean.ps1)
    return os.path.normpath(os.path.join(here, "..", "disk-clean.ps1"))


PS1 = os.environ.get("DISK_CLEAN_PS1", _find_ps1())

mcp = _Server("disk-clean")


def _format_cli_error(action: str, returncode: int, payload: Any, stdout: str, stderr: str) -> str:
    parts: List[str] = []
    if isinstance(payload, dict):
        err = payload.get("error")
        if isinstance(err, dict):
            code = err.get("code") or "CLI_ERROR"
            msg = err.get("message") or ""
            hint = err.get("hint") or ""
            detail = msg if msg else hint
            if hint and hint != msg:
                detail = f"{msg} (hint: {hint})" if msg else hint
            parts.append(f"{code}: {detail}" if detail else code)
        data = payload.get("data")
        if isinstance(data, dict) and data.get("failed"):
            parts.append(f"failed={json.dumps(data['failed'], ensure_ascii=False)}")
    if not parts and stdout:
        parts.append(stdout)
    if stderr and stderr not in parts:
        parts.append(f"stderr: {stderr}")
    if returncode != 0:
        parts.append(f"exit_code={returncode}")
    summary = "; ".join(p for p in parts if p)
    return summary or f"disk-clean '{action}' failed with exit code {returncode}"


def run(action: str, extra: Optional[List[str]] = None) -> str:
    cmd = ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", PS1, action]
    if extra:
        cmd += extra
    if "-Json" not in cmd:
        cmd.append("-Json")

    try:
        p = subprocess.run(
            cmd,
            capture_output=True,
            stdin=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=1800,
        )
    except subprocess.TimeoutExpired as exc:
        raise ToolError(
            "TIMEOUT: command took too long (full-drive scan/cleanup can be slow)."
        ) from exc
    except Exception as exc:
        raise ToolError(f"Execution failed: {exc}") from exc

    stdout = (p.stdout or "").strip()
    stderr = (p.stderr or "").strip()

    payload: Any = None
    parse_err: Optional[str] = None
    if stdout:
        try:
            payload = json.loads(stdout)
        except json.JSONDecodeError as exc:
            parse_err = str(exc)

    if p.returncode != 0:
        raise ToolError(_format_cli_error(action, p.returncode, payload, stdout, stderr))

    if not stdout:
        err_msg = f"disk-clean '{action}' returned empty output."
        if stderr:
            err_msg += f" stderr: {stderr}"
        raise ToolError(err_msg)

    if parse_err is not None:
        err_msg = f"disk-clean '{action}' returned invalid JSON ({parse_err}): {stdout[:500]}"
        if stderr:
            err_msg += f"; stderr: {stderr}"
        raise ToolError(err_msg)

    if not isinstance(payload, dict) or payload.get("ok") is False:
        raise ToolError(_format_cli_error(action, p.returncode, payload, stdout, stderr))

    return json.dumps(payload, ensure_ascii=False)


def _normalize_keep_ids(keep: Optional[List[str]]) -> List[str]:
    if not keep:
        return []
    tokens: List[str] = []
    for item in keep:
        if item is None:
            continue
        for part in str(item).split(","):
            tok = part.strip()
            if tok:
                tokens.append(tok)
    return tokens


@mcp.tool()
def preview(channel: str = "") -> str:
    """Read-only preview of what would be cleaned. Never deletes anything.
    Returns a plan_id snapshot (data.plan_id) required by apply.
    Leave channel empty to preview all enabled channels, or pass a specific
    channel (including optional channels like 'ai-cache', 'docker', 'browser', 'deep')."""
    return run("preview", ["-Channel", channel] if channel else [])


@mcp.tool()
def apply(confirm: bool, plan_id: str = "", channel: str = "") -> str:
    """Actually clean the disk using an exact preview snapshot.
    confirm MUST be True and plan_id MUST be a valid plan_id returned by preview.
    Run preview first and get explicit user approval before calling this."""
    if not confirm:
        raise ToolError("Refused: apply requires confirm=True. Run preview and get the user's approval first.")
    plan = (plan_id or "").strip()
    if not plan:
        raise ToolError(
            "Refused: apply requires plan_id from a recent preview. "
            "Run preview first and pass data.plan_id."
        )
    args = ["-Confirm", "-PlanId", plan, "-RequirePlan"]
    if channel:
        args += ["-Channel", channel]
    return run("apply", args)


@mcp.tool()
def restore(index: str = "") -> str:
    """List quarantined items, or restore by index, original path, or 'last' (most recent batch).
    Leave index empty to list."""
    return run("restore", [index] if index else [])


@mcp.tool()
def recycle_list() -> str:
    """Read-only list of items in the current user's Recycle Bin and save a 30-minute snapshot.
    Never deletes anything. Run this before calling recycle."""
    return run("recycle")


@mcp.tool()
def recycle(
    keep: Optional[List[str]] = None,
    keep_none: bool = False,
    confirm: bool = False,
) -> str:
    """Permanently delete unkept items from the current user's Recycle Bin.
    Safety: run recycle_list first, get explicit user approval (confirm=True), and pass
    EITHER explicit keep IDs/indices (e.g. keep=['$R1234']) OR keep_none=True.
    Empty arguments are rejected."""
    keep_ids = _normalize_keep_ids(keep)
    if not keep_ids and not keep_none:
        raise ToolError(
            "Refused: recycle requires explicit keep IDs (e.g. keep=['$R...']) or keep_none=True. "
            "Empty arguments are rejected; run recycle_list first."
        )
    if keep_ids and keep_none:
        raise ToolError("Refused: cannot specify both keep and keep_none=True.")
    if not confirm:
        raise ToolError(
            "Refused: recycle requires confirm=True. Run recycle_list and get explicit user approval first."
        )
    if keep_none:
        return run("recycle", ["-KeepNone", "-Confirm"])
    return run("recycle", ["-Keep", ",".join(keep_ids), "-Confirm"])


@mcp.tool()
def status() -> str:
    """Show quarantine holdings and the most recent report."""
    return run("status")


@mcp.tool()
def doctor() -> str:
    """Health check: version, admin status, tools, free disk space."""
    return run("doctor")


@mcp.tool()
def channels() -> str:
    """List cleanup channels (default and optional such as ai-cache, docker) and their enabled state."""
    return run("channels")


@mcp.tool()
def audit(min_size_mb: int = 0, stale_days: int = 90) -> str:
    """Audit inactive large applications and portable tools for user review. Never deletes anything.
    min_size_mb defaults to 0 (adaptive threshold based on free disk space)."""
    args: List[str] = []
    if min_size_mb > 0:
        args += ["-MinSizeMB", str(min_size_mb)]
    if stale_days != 90:
        args += ["-StaleDays", str(stale_days)]
    return run("audit", args)


if __name__ == "__main__":
    mcp.run()
