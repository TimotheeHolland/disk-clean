# 和 AI 协作后，别忘了清理掉不用的缓存和镜像文件

> **disk-clean (v0.4.0)**：简单 · 安全 · 高效的 Windows 磁盘清理 CLI 与 MCP 服务（原生 PowerShell 5.1 + 内嵌 C#，零外部运行时依赖，Agent 友好）。

[English](./README.md) | 简体中文

与 AI 协作后留下的 pip/npm/uv 缓存、Docker 悬空镜像与构建缓存、过期 `__pycache__` 或旧临时文件，交给 **disk-clean** 安全释放。先只读预览、AI 调用强制校验 `plan_id` 快照、可恢复目录先进隔离区，绝不碰源代码。

---

## ⚡ 快速安装

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```

一键完成三件事：将 CLI 安装到 `~\.disk-clean` 并加入用户 `PATH`、安装 Python `mcp` SDK 桥接服务（`mcp/server.py`）、自动注册进 **Claude Desktop** 与 **Claude Code CLI**。安装后在新终端运行 `disk-clean setup`，或直接对 Claude 说“帮我清理多余的缓存”。

---

## 🛠️ 常用命令

```bash
disk-clean preview [-Channel <渠道>] [-SavePlan] [-Json]
                                                # 只读预览（加 -Json 或 -SavePlan 生成 60 分钟有效的 plan_id 快照）
disk-clean apply [-Channel <渠道>] [-PlanId <id>] -Confirm [-RequirePlan] [-CommandTimeoutSec <秒>] [-Json]
                                                # 真正执行清理（必须显式加上 -Confirm）
disk-clean restore [序号|路径|last] [-Json]      # 列出或还原隔离区项目（last 一键恢复最近一次 apply 批次）
disk-clean recycle [-Keep <列表>|-KeepNone] [-Confirm] [-Json]
                                                # 回收站两步精选清理（先列出，再指定 -Keep 或 -KeepNone）
disk-clean status [-Json]                       # 查看隔离区占用、启用渠道与最近清理报告
disk-clean doctor [-Json]                       # 环境体检（版本、PowerShell、管理员权限、工具链、磁盘剩余）
disk-clean channels [-Json]                     # 查看默认与可选渠道及当前启用状态
disk-clean add <渠道> / remove <渠道> [-Json]    # 在 config.json 中启用或停用指定清理渠道
disk-clean audit [-MinSizeMB <N>] [-StaleDays <90>] [-Json]
                                                # 沉睡应用自主排查（自适应阈值，仅审计绝不删）
disk-clean setup [-Json]                        # 生成默认 config.json、日志目录并运行体检
disk-clean update [-Json]                       # 查看当前版本与升级指引
disk-clean uninstall [-DryRun] [-All] [-Confirm] [-Json]
                                                # 卸载 CLI、清理 PATH 并移除 Claude MCP 注册（-All 才删隔离区）
disk-clean skill-link <目录>                    # 为其他 AI 导出 disk-clean.ps1 与 SKILL.md
```

除 `help` 和 `skill-link` 外，所有命令均支持 `-Json`，输出统一的 UTF-8 JSON 信封（`schema_version`、`version`、`command`、`ok`、`error`、`data`），失败时返回非零退出码。

---

## 📦 清理渠道一览

| 渠道 | 级别 | 默认启用 | 清理 / 统计内容 |
|---|---|---|---|
| `windows` | default | 是 | 用户/系统临时目录（保留 24 小时内活跃文件）、Windows Update 下载缓存（`wuauserv`/`TiWorker`/`TrustedInstaller`/`wuauclt` 运行时自动跳过）、资源管理器 `thumbcache_*.db`/`iconcache_*.db`、用户与系统崩溃转储。**绝不**自动清空回收站。 |
| `pip` | default | 是 | `pip` 缓存目录及 `python -m pip cache purge`。 |
| `npm` | default | 是 | `npm-cache`、`Yarn\Cache` / `Berry\cache`，以及 `npm cache clean --force`、`pnpm store prune`、`yarn cache clean`。 |
| `node-modules` | default | 是 | **仅扫描**用户在 `workspace_roots` 中配置的开发目录，且项目必须同时含 `package.json` 与锁文件（`package-lock.json`、`pnpm-lock.yaml`、`yarn.lock`、`bun.lock`、`bun.lockb`），过期（> 120 天）项移入隔离区。 |
| `python-cache` | default | 是 | 扫描 `scan_roots` 下的 `__pycache__` 与 `.pytest_cache`（自动剪枝跳过 `.git`、`.venv`、`venv`、`site-packages`、含 `python.exe`/`pyvenv.cfg` 的环境及系统目录），移入隔离区。 |
| `browser` | optional | 否 | Chrome 与 Edge 的 `Cache` / `Code Cache`（检测到 `chrome` 或 `msedge` 运行时按浏览器自动跳过）。 |
| `deep` | optional | 否 | `dism.exe /Online /Cleanup-Image /StartComponentCleanup /NoRestart`（需管理员权限，600 秒超时）。 |
| `ai-cache` | optional | 否 | 清理 `uv` 缓存（`uv\cache` 与 `uv cache clean`）；HuggingFace（`HF_HOME` / `~\.cache\huggingface`）与 PyTorch（`TORCH_HOME` / `~\.cache\torch`）模型缓存**只读统计体积**，`apply` 绝不删除。 |
| `docker` | optional | 否 | `preview` 调用 `docker system df` 统计可回收空间；`apply` 仅执行 `docker image prune -f` 与 `docker builder prune -f`（Local Volumes 仅只读展示，**绝不**清理数据卷）。 |

可选渠道可用 `disk-clean preview -Channel <渠道>` 单次预览，或通过 `disk-clean add <渠道>` 长期启用。

---

## 🤖 MCP 服务工具（`mcp/server.py`）

`setup.ps1` 会将 `disk-clean` 注册到 Claude Desktop 与 Claude Code CLI。所有工具均以 `-Json` 且关闭 `stdin` 的方式调用 `disk-clean.ps1`，非零退出码或失败状态都会转为 MCP `ToolError` 返回给 AI：

- `preview(channel="")`：只读扫描，返回 `data.plan_id`（60 分钟快照保存在 `~\.disk-clean\plans\<plan_id>.json`）。
- `apply(confirm, plan_id="", channel="")`：必须同时传入 `confirm=True` 与 `preview` 返回的有效 `plan_id`（底层透传 `-Confirm -PlanId <id> -RequirePlan`），确保 AI 只能执行用户确认过的清单。
- `restore(index="")`：列出隔离区条目，或按序号、原路径、`"last"`（最近一次 `apply` 批次）还原。
- `recycle_list()`：只读列出当前用户回收站（`$Recycle.Bin\<SID>`）并生成 30 分钟快照（`~\.disk-clean\recycle_latest.json`）。
- `recycle(keep=None, keep_none=False, confirm=False)`：永久删除未保留的回收站条目。必须传入 `confirm=True`，且必须明确指定 `keep`（如 `keep=["$R1234"]`）或 `keep_none=True` 二选一（空参数或同时传入均被拒绝）。
- `status()`、`doctor()`、`channels()`、`audit(min_size_mb=0, stale_days=90)`：只读状态检查与沉睡应用排查。

---

## ⚙️ 配置文件（`~\.disk-clean\config.json`）

首次运行 `disk-clean setup` 自动生成：
- `workspace_roots`（默认 `[]`）：在此填入你的代码工作区路径（如 `["D:\\projects"]`）才会扫描 `node_modules`；工作区外一律不碰。
- 其余常用项：`quarantine_days`（7）、`temp_keep_hours`（24）、`stale_node_modules_days`（120）、`scan_roots`（`["C:\\", "D:\\", "E:\\"]`）、`exclude_dirs`、`enabled_channels`。

---

## 🛡️ 安全红线与核心特性

1. **预览只读、`plan_id` 快照与显式确认**：普通 `preview` 绝不写入磁盘；`preview -Json` / `-SavePlan` 保存 60 分钟 `plan_id` 快照，`apply` 缺少 `-Confirm`（及 MCP 下缺少 `-PlanId`）直接拒绝。过期隔离项的清理也会提前在 `preview` 中列出。
2. **隔离区与按批次恢复**：文件夹目标（`node_modules`、`__pycache__`）同盘移动至 `<盘符>:\disk-clean-quarantine`（系统盘无权限时降级至 `~\.disk-clean-quarantine`，旧版 `~\.disk-clean\quarantine` 仍可读取和还原）保留 7 天，元数据记录 `channel`、`kind`、`size_bytes`、`batch_id`，支持单项恢复或 `restore last` 整批撤销。缺少时间戳的隔离项永不自动删除；目标位置已存在时拒绝覆盖或嵌套。
3. **回收站两步挑选保留**：默认 `apply` 不触碰回收站。`recycle` 先列出当前用户回收站的 `$R`/`$I` 配对条目，执行时必须显式给出 `-Keep` 或 `-KeepNone` 与 `-Confirm`，列出后新增的条目保持不动，快照超过 30 分钟自动失效拒绝执行。
4. **外部命令超时控制与进程占用跳过**：外部命令（`pip`、`npm`/`pnpm`/`yarn`、`uv`、`docker`、`dism.exe`）启动即关闭 `stdin` 并强制超时（默认 60 秒、`docker` 120 秒、`deep` 600 秒，可通过 `-CommandTimeoutSec` 覆盖），超时立即终止进程树。检测到对应程序/服务运行中时自动跳过缓存（`chrome`/`msedge` 与 Windows Update）。
5. **前缀安全护栏、C# 安全删除与并发锁**：`Test-SafeTarget` 拒绝 UNC/设备路径、盘符根目录、系统目录前缀及符号链接/联接点，仅通过按动作限定的窄白名单放行已知系统缓存。内嵌 C# `DiskCleanFast.SafeDelete` 删除目录时绝不穿透符号链接/联接点目标。全局互斥锁防止多个 `apply` / `restore` / `uninstall` / `recycle -Confirm` 并发冲突。
6. **对称卸载**：`uninstall` 会删除 `~\.disk-clean`、清理用户 `PATH`，并备份后移除 Claude Desktop（`claude_desktop_config.json.bak`）与 Claude Code CLI（`claude mcp remove` / `~\.claude.json`）中的 `disk-clean` 注册；默认保留 `~\.disk-clean-quarantine`（并自动迁移旧版隔离项），仅在传入 `-All -Confirm` 时一并清理。
7. **沉睡应用自适应排查与收益感知**：`audit` 按磁盘剩余空间自适应设定阈值（<= 15 GB 为 1024 MB、<= 30 GB 为 768 MB、其余 500 MB），只读不删；常规清理释放不足 500 MB 且存在剩余 < 15 GB 的磁盘时温和提示运行 `audit`。

---

> 现在并不完美，还会持续维护更新。  
> 联系方式：TimmyFF63@gmail.com

## 许可证

[MIT](./LICENSE)
