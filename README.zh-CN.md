# 和 AI 协作后，别忘了清理掉不用的缓存和镜像文件

> **disk-clean (v0.4.0)**：简单 · 安全 · 高效的 Windows 磁盘清理 CLI（原生 PowerShell 5.1，零外部依赖，Agent 友好）。

[English](./README.md) | 简体中文

与 AI 协作后留下的 pip/npm 缓存、过期 `__pycache__` 或旧临时文件，交给 **disk-clean** 一键释放。先预览、显式确认才执行、重要项先进隔离区，绝不碰源代码。

---

## ⚡ 快速安装

```powershell
powershell -ExecutionPolicy Bypass -File setup.ps1
```
一键完成三件事：安装 CLI 并加入 PATH、安装 MCP 桥接组件、自动注册进 Claude Desktop 与 Claude Code CLI。安装后在终端运行 `disk-clean setup` 或直接对 AI 说“帮我清理磁盘缓存”。

---

## 🛠️ 常用命令

```bash
disk-clean preview [-Channel <渠道>] [-SavePlan] [-Json] # 只读预览（加 -Json/-SavePlan 生成 plan_id 快照）
disk-clean apply [-Channel <渠道>] [-PlanId <id>] -Confirm [-RequirePlan] [-CommandTimeoutSec <秒>] [-Json]
                                                         # 真正执行清理（必须显式加上 -Confirm）
disk-clean restore [序号|last] [-Json]                   # 列出隔离区文件、按序号还原或用 last 恢复最近一批
disk-clean recycle [-Keep <列表>|-KeepNone] [-Confirm] [-Json]
                                                         # 回收站两步精选清理（先列出，再指定保留或全清）
disk-clean status [-Json]                                # 查看隔离区占用与最近清理报告
disk-clean doctor [-Json]                                # 环境体检（管理员权限、工具链、磁盘剩余）
disk-clean channels [-Json]                              # 查看默认与可选渠道（ai-cache / docker / browser / deep 等）
disk-clean add <渠道> / remove <渠道> [-Json]            # 启用或停用指定清理渠道
disk-clean audit [-MinSizeMB <体积>] [-Json]             # 沉睡应用与大文件自主排查（仅审计，绝不强删）
disk-clean uninstall [-DryRun] [-All] [-Confirm] [-Json] # 卸载 CLI、清理 PATH 并移除 Claude MCP 注册
```

所有命令均支持 `-Json`，输出统一的 JSON 信封（`schema_version`、`version`、`command`、`ok`、`error`、`data`），MCP 服务直接基于该契约与非零退出码向 AI 反馈结果和错误。

---

## 🛡️ 安全红线与核心特性

1. **预览只读、`plan_id` 快照与显式确认**：`preview` 永不触碰文件（包含即将永久清理的过期隔离项也会在预览中列出）；`preview -Json`（或 `-SavePlan`）会保存 60 分钟有效的预览快照（`~\.disk-clean\plans\<plan_id>.json`）并返回 `plan_id`。CLI `apply` 支持 `-PlanId <id>` / `-RequirePlan`，MCP `apply` 强制要求同时传入 `confirm=True` 与来自 `preview` 的有效 `plan_id`，确保 AI 只执行用户实际确认过的清单。
2. **隔离区与按批次恢复**：文件夹目标同盘移动至隔离区（`<盘符>:\disk-clean-quarantine`，无权限时降级到 `~\.disk-clean-quarantine`，旧版 `~\.disk-clean\quarantine` 仍可读取和还原）保留 7 天，元数据记录 `channel`、`kind`、`size_bytes`、`batch_id`，可通过 `restore <序号>` 单项恢复或 `restore last` 一键撤销上一次 `apply` 批次。
3. **回收站两步挑选保留**：默认 `apply -Confirm` 不再清空回收站。需要清理时，先运行 `disk-clean recycle` 只读列出当前用户回收站条目并生成 30 分钟快照（`~\.disk-clean\recycle_latest.json`），再执行 `disk-clean recycle -Keep <序号或$R开头ID> -Confirm` 或 `-KeepNone -Confirm`；未表态（缺 `-Keep`/`-KeepNone`）直接拒绝，列出后新增的条目保持不动。（MCP 对应 `recycle_list` 与 `recycle` 工具。）
4. **`node_modules` 工作区白名单（`workspace_roots`）**：仅扫描用户在 `~\.disk-clean\config.json` 的 `workspace_roots` 中配置的开发目录（默认为空，绝不扫工作区外），且项目目录必须同时包含 `package.json` 与锁文件（`package-lock.json`、`pnpm-lock.yaml`、`yarn.lock`、`bun.lock`、`bun.lockb`）。
5. **可选清理渠道（`ai-cache` / `docker` / `browser` / `deep`，默认关闭）**：可通过 `-Channel <渠道>` 单次指定或用 `disk-clean add <渠道>` 启用：
   - `ai-cache`：清理 `uv` 缓存；HuggingFace（`HF_HOME` / `~\.cache\huggingface`）与 PyTorch（`TORCH_HOME` / `~\.cache\torch`）模型缓存默认仅只读统计体积，不在 `apply` 中删除。
   - `docker`：`preview` 调用 `docker system df` 统计可回收体积；`apply` 仅清理悬空镜像（`docker image prune -f`）与构建缓存（`docker builder prune -f`），绝不碰数据卷。
6. **外部命令超时控制与进程占用跳过**：外部命令（`pip`、`npm`/`pnpm`/`yarn`、`uv`、`docker`、`dism.exe`）启动时立即关闭标准输入防交互卡死并设超时（默认 60 秒、`docker` 120 秒、DISM 600 秒，可用 `-CommandTimeoutSec` 覆盖），超时自动终止进程树。检测到对应进程/服务运行中时自动跳过缓存（`browser` 跳过运行中的 `chrome` / `msedge`；`windows` 在 `wuauserv` / `TiWorker` / `TrustedInstaller` / `wuauclt` 运行时跳过 Windows Update 缓存）。
7. **对称卸载、并发锁与安全删除**：`uninstall` 会删除 `~\.disk-clean`、清理用户 `PATH`，并备份后移除 Claude Desktop（`claude_desktop_config.json.bak`）与 Claude Code CLI（`claude mcp remove` / `~\.claude.json`）中的 `disk-clean` 注册，同时默认保留 `~\.disk-clean-quarantine`（除非传入 `-All -Confirm`）。`apply` / `restore` / `uninstall` / `recycle -Confirm` 持有全局互斥锁防并发，目录删除经 C# `SafeDelete` 跳过符号链接/联接点目标。
8. **系统底层绝对硬黑名单**：严格硬排除引导与系统关键组件（`C:\Windows`、卷恢复快照、`WindowsApps`、系统恢复等），扫描剪枝配合路径前缀护栏，系统稳定性零风险。
9. **沉睡应用排查与收益感知**：`audit` 根据磁盘剩余空间自适应设定阈值列出长期未活跃的大应用（只读不删）；常规清理释放微薄且磁盘吃紧时温和提示运行 `audit`。

---

> 现在并不完美，还会持续维护更新。  
> 联系方式：TimmyFF63@gmail.com

## 许可证

[MIT](./LICENSE)
