# =====================================================================
#  disk-clean  —  简单 · 易用 · 高效 · 安全 的 Windows 磁盘清理 CLI
#  纯 PowerShell 5.1 + 内嵌 .NET 原生加速器，零外部依赖，Agent 友好。
#
#  安全红线：
#    1. preview / audit 永远只读；apply 必须显式传入 -Confirm
#    2. 操作系统底层核心目录/文件硬黑名单无条件生效，绝不进入或触碰
#    3. 临时文件保留最近 24 小时活跃文件，不干扰正在运行的程序
#    4. 文件夹目标一律先移入同盘隔离区，保留 7 天可恢复
# =====================================================================

#requires -Version 5.1

param(
    [Parameter(Position=0)][string]$Action = "",
    [Parameter(Position=1)][string]$Target = "",
    [string]$Channel = "",
    [switch]$Confirm,
    [switch]$DryRun,
    [switch]$Json,
    [switch]$All,
    [int]$MinSizeMB = 0,
    [int]$StaleDays = 90,
    [string[]]$Keep = @(),
    [switch]$KeepNone,
    [string]$PlanId = "",
    [switch]$SavePlan,
    [switch]$RequirePlan,
    [int]$CommandTimeoutSec = 0
)

$ErrorActionPreference = "Continue"
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8; $OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$script:Version = "0.4.0"

# ------------------------------ 原生 .NET 加速器 ------------------------------
# 使用 C# 5 兼容语法，在内存中一次性编译，实现多线程遍历与零管道开销统计；
# 严格检查 ReparsePoint (符号链接/联接点)，绝不跨链接误算或误删共享目录。
if (-not ([System.Management.Automation.PSTypeName]'DiskCleanFast').Type) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Threading.Tasks;

public class DiskCleanCacheEntry {
    public string FullPath;
    public string Name;
    public DateTime LastWriteTime;
}

public class DiskCleanAuditEntry {
    public string Path;
    public long Size;
    public DateTime LastModified;
    public int DaysAgo;
}

public class DiskCleanDeleteResult {
    public bool Ok;
    public long DeletedBytes;
    public List<string> Errors;
}

public class DiskCleanRecycleMeta {
    public bool Ok;
    public long OriginalSize;
    public long DeletedAtFileTime;
    public string Origin;
}

public static class DiskCleanFast {
    private static bool IsReparse(FileSystemInfo fsi) {
        return (fsi.Attributes & FileAttributes.ReparsePoint) != 0;
    }

    public static long GetDirSize(string path, int minAgeHours) {
        if (string.IsNullOrEmpty(path) || !Directory.Exists(path)) return 0L;
        DirectoryInfo root = new DirectoryInfo(path);
        if (IsReparse(root)) return 0L;

        DateTime cutoff = minAgeHours > 0 ? DateTime.Now.AddHours(-minAgeHours) : DateTime.MaxValue;
        long total = 0L;
        Stack<DirectoryInfo> stack = new Stack<DirectoryInfo>();
        stack.Push(root);

        while (stack.Count > 0) {
            DirectoryInfo cur = stack.Pop();
            try {
                FileInfo[] files = cur.GetFiles();
                for (int i = 0; i < files.Length; i++) {
                    if (minAgeHours > 0 && files[i].LastWriteTime >= cutoff) continue;
                    total += files[i].Length;
                }
            } catch {}

            try {
                DirectoryInfo[] subs = cur.GetDirectories();
                for (int i = 0; i < subs.Length; i++) {
                    if (IsReparse(subs[i])) continue;
                    stack.Push(subs[i]);
                }
            } catch {}
        }
        return total;
    }

    public static long[] GetDirSizes(string[] paths, int minAgeHours) {
        long[] sizes = new long[paths.Length];
        if (paths.Length == 0) return sizes;
        if (paths.Length == 1) {
            sizes[0] = GetDirSize(paths[0], minAgeHours);
            return sizes;
        }
        Parallel.For(0, paths.Length, i => {
            sizes[i] = GetDirSize(paths[i], minAgeHours);
        });
        return sizes;
    }

    public static List<DiskCleanCacheEntry> FindCacheDirs(
        string[] roots,
        string[] excludePrefixes,
        string[] criticalNames,
        string[] pruneNames
    ) {
        HashSet<string> criticalSet = new HashSet<string>(criticalNames, StringComparer.OrdinalIgnoreCase);
        HashSet<string> pruneSet = new HashSet<string>(pruneNames, StringComparer.OrdinalIgnoreCase);
        ConcurrentBag<DiskCleanCacheEntry> bag = new ConcurrentBag<DiskCleanCacheEntry>();

        Parallel.ForEach(roots, root => {
            if (string.IsNullOrEmpty(root) || !Directory.Exists(root)) return;
            Stack<string> stack = new Stack<string>();
            stack.Push(root);

            while (stack.Count > 0) {
                string cur = stack.Pop();
                DirectoryInfo[] dirs = null;
                try { dirs = new DirectoryInfo(cur).GetDirectories(); } catch {}
                if (dirs == null) continue;

                for (int i = 0; i < dirs.Length; i++) {
                    DirectoryInfo d = dirs[i];
                    if ((d.Attributes & (FileAttributes.ReparsePoint | FileAttributes.System)) != 0) continue;
                    if (criticalSet.Contains(d.Name) || pruneSet.Contains(d.Name)) continue;

                    string fullLower = d.FullName.ToLowerInvariant();
                    if (fullLower.Contains("disk-clean")) continue;

                    string norm = fullLower.TrimEnd('\\') + "\\";
                    bool excluded = false;
                    for (int j = 0; j < excludePrefixes.Length; j++) {
                        if (norm.StartsWith(excludePrefixes[j], StringComparison.Ordinal)) {
                            excluded = true;
                            break;
                        }
                    }
                    if (excluded) continue;

                    // 保护 Python 运行时与虚拟环境（含 python.exe / pyvenv.cfg 的目录），不进入其内部 Stdlib/site-packages
                    try {
                        if (File.Exists(Path.Combine(d.FullName, "python.exe")) ||
                            File.Exists(Path.Combine(d.FullName, "pyvenv.cfg"))) {
                            continue;
                        }
                    } catch {}

                    if (d.Name.Equals("node_modules", StringComparison.OrdinalIgnoreCase) ||
                        d.Name.Equals("__pycache__", StringComparison.OrdinalIgnoreCase) ||
                        d.Name.Equals(".pytest_cache", StringComparison.OrdinalIgnoreCase)) {
                        bag.Add(new DiskCleanCacheEntry {
                            FullPath = d.FullName,
                            Name = d.Name,
                            LastWriteTime = d.LastWriteTime
                        });
                        continue;
                    }
                    stack.Push(d.FullName);
                }
            }
        });

        List<DiskCleanCacheEntry> list = new List<DiskCleanCacheEntry>(bag);
        list.Sort((a, b) => string.Compare(a.FullPath, b.FullPath, StringComparison.OrdinalIgnoreCase));
        return list;
    }

    public static long ClearDir(string path, int minAgeHours, string[] criticalFiles) {
        if (string.IsNullOrEmpty(path) || !Directory.Exists(path)) return 0L;
        DirectoryInfo root = new DirectoryInfo(path);
        if (IsReparse(root)) return 0L;

        HashSet<string> criticalSet = new HashSet<string>(criticalFiles, StringComparer.OrdinalIgnoreCase);
        DateTime cutoff = minAgeHours > 0 ? DateTime.Now.AddHours(-minAgeHours) : DateTime.MaxValue;
        return ClearDirRecursive(root, true, minAgeHours, cutoff, criticalSet);
    }

    private static long ClearDirRecursive(
        DirectoryInfo dir,
        bool isRoot,
        int minAgeHours,
        DateTime cutoff,
        HashSet<string> criticalSet
    ) {
        if (IsReparse(dir)) return 0L;
        long freed = 0L;

        try {
            FileInfo[] files = dir.GetFiles();
            for (int i = 0; i < files.Length; i++) {
                FileInfo f = files[i];
                string fn = f.Name.ToLowerInvariant();
                if (criticalSet.Contains(fn) || fn.StartsWith("ntuser.dat", StringComparison.Ordinal)) continue;
                if (minAgeHours > 0 && f.LastWriteTime >= cutoff) continue;

                long len = f.Length;
                try {
                    if ((f.Attributes & FileAttributes.ReadOnly) != 0) {
                        f.Attributes = f.Attributes & ~FileAttributes.ReadOnly;
                    }
                    f.Delete();
                    freed += len;
                } catch {}
            }
        } catch {}

        try {
            DirectoryInfo[] subs = dir.GetDirectories();
            for (int i = 0; i < subs.Length; i++) {
                DirectoryInfo sub = subs[i];
                if (IsReparse(sub)) continue;
                freed += ClearDirRecursive(sub, false, minAgeHours, cutoff, criticalSet);
            }
        } catch {}

        if (!isRoot) {
            try {
                if (minAgeHours <= 0 || dir.LastWriteTime < cutoff) {
                    if (dir.GetFileSystemInfos().Length == 0) {
                        if ((dir.Attributes & FileAttributes.ReadOnly) != 0) {
                            dir.Attributes = dir.Attributes & ~FileAttributes.ReadOnly;
                        }
                        dir.Delete(false);
                    }
                }
            } catch {}
        }
        return freed;
    }

    public static List<DiskCleanAuditEntry> AuditApps(
        string[] roots,
        string[] excludePrefixes,
        string[] criticalNames,
        string[] sysKeywords,
        int minMB,
        int staleDays
    ) {
        HashSet<string> criticalSet = new HashSet<string>(criticalNames, StringComparer.OrdinalIgnoreCase);
        DateTime cutoff = DateTime.Now.AddDays(-staleDays);
        List<DirectoryInfo> candidates = new List<DirectoryInfo>();

        for (int r = 0; r < roots.Length; r++) {
            string root = roots[r];
            if (string.IsNullOrEmpty(root) || !Directory.Exists(root)) continue;
            DirectoryInfo[] subs = null;
            try { subs = new DirectoryInfo(root).GetDirectories(); } catch {}
            if (subs == null) continue;

            for (int i = 0; i < subs.Length; i++) {
                DirectoryInfo d = subs[i];
                if ((d.Attributes & (FileAttributes.ReparsePoint | FileAttributes.System)) != 0) continue;
                if (criticalSet.Contains(d.Name)) continue;

                string nameLower = d.Name.ToLowerInvariant();
                if (nameLower.Contains("disk-clean")) continue;

                string norm = d.FullName.ToLowerInvariant().TrimEnd('\\') + "\\";
                bool excluded = false;
                for (int j = 0; j < excludePrefixes.Length; j++) {
                    if (norm.StartsWith(excludePrefixes[j], StringComparison.Ordinal)) { excluded = true; break; }
                }
                if (excluded) continue;

                bool isSys = false;
                for (int k = 0; k < sysKeywords.Length; k++) {
                    if (nameLower.Contains(sysKeywords[k])) { isSys = true; break; }
                }
                if (isSys) continue;
                if (d.LastWriteTime >= cutoff) continue;

                candidates.Add(d);
            }
        }

        long minBytes = (long)minMB * 1024L * 1024L;
        ConcurrentBag<DiskCleanAuditEntry> found = new ConcurrentBag<DiskCleanAuditEntry>();
        DateTime now = DateTime.Now;

        Parallel.ForEach(candidates, d => {
            long sz = GetDirSize(d.FullName, 0);
            if (sz >= minBytes) {
                found.Add(new DiskCleanAuditEntry {
                    Path = d.FullName,
                    Size = sz,
                    LastModified = d.LastWriteTime,
                    DaysAgo = (int)(now - d.LastWriteTime).TotalDays
                });
            }
        });

        List<DiskCleanAuditEntry> result = new List<DiskCleanAuditEntry>(found);
        result.Sort((a, b) => b.Size.CompareTo(a.Size));
        return result;
    }

    public static DiskCleanDeleteResult SafeDelete(string path) {
        DiskCleanDeleteResult res = new DiskCleanDeleteResult {
            Ok = false,
            DeletedBytes = 0L,
            Errors = new List<string>()
        };
        if (string.IsNullOrEmpty(path)) {
            res.Errors.Add("EMPTY_PATH");
            return res;
        }
        try {
            FileAttributes attr;
            try {
                attr = File.GetAttributes(path);
            } catch (FileNotFoundException) {
                res.Ok = true;
                return res;
            } catch (DirectoryNotFoundException) {
                res.Ok = true;
                return res;
            }

            if ((attr & FileAttributes.Directory) == 0) {
                FileInfo fi = new FileInfo(path);
                long len = 0L;
                if ((attr & FileAttributes.ReparsePoint) == 0) {
                    try { len = fi.Length; } catch {}
                }
                if ((attr & FileAttributes.ReadOnly) != 0) {
                    try { File.SetAttributes(path, attr & ~FileAttributes.ReadOnly); } catch {}
                }
                File.Delete(path);
                res.DeletedBytes += len;
                res.Ok = true;
                return res;
            }

            DirectoryInfo dir = new DirectoryInfo(path);
            SafeDeleteDirRecursive(dir, res);
            res.Ok = (res.Errors.Count == 0) && !Directory.Exists(path);
        } catch (Exception ex) {
            res.Errors.Add(path + ": " + ex.Message);
            res.Ok = false;
        }
        return res;
    }

    private static void SafeDeleteDirRecursive(DirectoryInfo dir, DiskCleanDeleteResult res) {
        if (IsReparse(dir)) {
            // 只删除符号链接/联接点本身，绝不进入目标目录
            try {
                if ((dir.Attributes & FileAttributes.ReadOnly) != 0) {
                    dir.Attributes = dir.Attributes & ~FileAttributes.ReadOnly;
                }
                dir.Delete(false);
            } catch (Exception ex) {
                res.Errors.Add(dir.FullName + ": " + ex.Message);
            }
            return;
        }

        try {
            FileInfo[] files = dir.GetFiles();
            for (int i = 0; i < files.Length; i++) {
                FileInfo f = files[i];
                try {
                    long len = IsReparse(f) ? 0L : f.Length;
                    if ((f.Attributes & FileAttributes.ReadOnly) != 0) {
                        f.Attributes = f.Attributes & ~FileAttributes.ReadOnly;
                    }
                    f.Delete();
                    res.DeletedBytes += len;
                } catch (Exception ex) {
                    res.Errors.Add(f.FullName + ": " + ex.Message);
                }
            }
        } catch (Exception ex) {
            res.Errors.Add(dir.FullName + ": " + ex.Message);
        }

        try {
            DirectoryInfo[] subs = dir.GetDirectories();
            for (int i = 0; i < subs.Length; i++) {
                SafeDeleteDirRecursive(subs[i], res);
            }
        } catch (Exception ex) {
            res.Errors.Add(dir.FullName + ": " + ex.Message);
        }

        try {
            if ((dir.Attributes & FileAttributes.ReadOnly) != 0) {
                dir.Attributes = dir.Attributes & ~FileAttributes.ReadOnly;
            }
            dir.Delete(false);
        } catch (Exception ex) {
            res.Errors.Add(dir.FullName + ": " + ex.Message);
        }
    }

    public static DiskCleanRecycleMeta ParseRecycleInfo(string iFilePath) {
        DiskCleanRecycleMeta meta = new DiskCleanRecycleMeta {
            Ok = false,
            OriginalSize = 0L,
            DeletedAtFileTime = 0L,
            Origin = ""
        };
        try {
            byte[] bytes = File.ReadAllBytes(iFilePath);
            if (bytes == null || bytes.Length < 28) return meta;
            long ver = BitConverter.ToInt64(bytes, 0);
            long origSize = BitConverter.ToInt64(bytes, 8);
            long ft = BitConverter.ToInt64(bytes, 16);
            string origin = "";
            if (ver == 2) {
                int charCount = BitConverter.ToInt32(bytes, 24);
                if (charCount > 0 && bytes.Length >= 28) {
                    int byteCount = Math.Min(charCount * 2, bytes.Length - 28);
                    origin = System.Text.Encoding.Unicode.GetString(bytes, 28, byteCount).TrimEnd('\0');
                }
            } else if (ver == 1 && bytes.Length > 24) {
                int byteCount = Math.Min(520, bytes.Length - 24);
                string raw = System.Text.Encoding.Unicode.GetString(bytes, 24, byteCount);
                int nul = raw.IndexOf('\0');
                origin = nul >= 0 ? raw.Substring(0, nul) : raw;
            } else {
                return meta;
            }
            meta.Ok = true;
            meta.OriginalSize = origSize;
            meta.DeletedAtFileTime = ft;
            meta.Origin = origin;
        } catch {}
        return meta;
    }
}
'@
}

# ------------------------------ 基础工具 ------------------------------
function Write-Con {
    param([string]$Msg)
    if (-not $Json) { Write-Host $Msg }
}

function Write-JsonEnvelope {
    param(
        [string]$Command,
        [bool]$Ok,
        $Data = $null,
        $ErrorObj = $null
    )
    $envObj = [ordered]@{
        schema_version = 1
        version        = $script:Version
        command        = $Command
        ok             = $Ok
        error          = $ErrorObj
        data           = $Data
    }
    $json = $envObj | ConvertTo-Json -Depth 10
    [Console]::Out.WriteLine($json)
}

function Format-Bytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return "{0:N2} KB" -f ($Bytes / 1KB) }
    return "{0:N0} B" -f $Bytes
}

function Get-DirSize {
    param([string]$Path, [int]$MinAgeHours = 0)
    return [double][DiskCleanFast]::GetDirSize($Path, $MinAgeHours)
}

function Exit-Err {
    param([string]$Code, [string]$Hint, [string]$Command = "")
    if (-not $Command) { $Command = if ($Action) { $Action.ToLower() } else { "unknown" } }
    if ($Json) {
        $errObj = [ordered]@{
            code    = $Code
            message = $Hint
            hint    = $Hint
        }
        Write-JsonEnvelope -Command $Command -Ok $false -Data $null -ErrorObj $errObj
        [Console]::Error.WriteLine("$Code`: $Hint")
    } else {
        Write-Host ("error: " + $Code) -ForegroundColor Red
        if ($Hint) { Write-Host ("  hint: " + $Hint) -ForegroundColor Yellow }
    }
    exit 1
}

function Get-DiskCleanMutexName {
    $rawKey = if ($env:USERPROFILE) { $env:USERPROFILE.TrimEnd('\').ToLowerInvariant() } else { "default" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($rawKey)
        $hash = ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString("x2") }) -join ""
        return "Local\disk-clean-lock-" + $hash.Substring(0, 12)
    } finally {
        $sha.Dispose()
    }
}

function Acquire-DiskCleanLock {
    $mutexName = Get-DiskCleanMutexName
    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$createdNew)
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne(0, $false)
    } catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
    }
    if (-not $acquired) {
        $mutex.Dispose()
        return $null
    }
    return $mutex
}

function Release-DiskCleanLock {
    param($Mutex)
    if ($null -ne $Mutex) {
        try { $Mutex.ReleaseMutex() } catch {}
        try { $Mutex.Dispose() } catch {}
    }
}

# ------------------------------ 操作系统底层硬黑名单 & 剪枝规则 ------------------------------
$script:SystemCriticalDirNames = @(
    '$recycle.bin', 'system volume information', 'recovery', 'boot', 'efi', 'windowsapps'
)
$script:ScanPruneDirNames = @(
    '.git', '.svn', '.hg', '.pnpm-store', '.yarn', '.venv', 'venv', 'site-packages', 'dist-packages', '.conda'
)
$script:SystemCriticalFiles = @(
    'pagefile.sys', 'swapfile.sys', 'hiberfil.sys', 'dumpstack.log', 'dumpstack.log.tmp', 'bootmgr', 'bootnxt'
)

function Get-SystemHardExcludes {
    return @(
        "$env:windir",
        "$env:ProgramData\Microsoft\Windows",
        "$env:SystemDrive\Recovery",
        "$env:SystemDrive\Boot",
        "$env:SystemDrive\EFI",
        "$env:ProgramFiles\WindowsApps",
        "${env:ProgramFiles(x86)}\WindowsApps",
        (Join-Path $env:USERPROFILE "AppData\Local\Microsoft\WindowsApps"),
        (Join-Path $env:USERPROFILE "AppData\Local\Packages"),
        (Join-Path $env:USERPROFILE "AppData\Local\Microsoft\Windows"),
        (Join-Path $env:USERPROFILE "AppData\Roaming\Microsoft\Windows"),
        "$env:SystemDrive\Users\Default",
        "$env:SystemDrive\Users\All Users"
    )
}

function Get-NormalizedPrefixes {
    param([string[]]$Paths)
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($p in $Paths) {
        if ($p) {
            $norm = $p.TrimEnd('\').ToLowerInvariant() + '\'
            if (-not $list.Contains($norm)) { $list.Add($norm) }
        }
    }
    return $list.ToArray()
}

function Get-SystemDenyPrefixes {
    $list = New-Object System.Collections.Generic.List[string]
    $raw = @(
        $env:windir,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        (Join-Path $env:SystemDrive "Recovery"),
        (Join-Path $env:SystemDrive "Boot"),
        (Join-Path $env:SystemDrive "EFI"),
        (Join-Path $env:SystemDrive "System Volume Information"),
        (Join-Path $env:SystemDrive "Users\Default"),
        (Join-Path $env:SystemDrive "Users\All Users"),
        (Join-Path $env:USERPROFILE "AppData\Local\Microsoft\WindowsApps"),
        (Join-Path $env:USERPROFILE "AppData\Local\Packages"),
        (Join-Path $env:USERPROFILE "AppData\Local\Microsoft\Windows"),
        (Join-Path $env:USERPROFILE "AppData\Roaming\Microsoft\Windows")
    )
    if ($env:LOCALAPPDATA) {
        $raw += @(
            (Join-Path $env:LOCALAPPDATA "Microsoft\WindowsApps"),
            (Join-Path $env:LOCALAPPDATA "Packages"),
            (Join-Path $env:LOCALAPPDATA "Microsoft\Windows")
        )
    }
    if ($env:APPDATA) {
        $raw += (Join-Path $env:APPDATA "Microsoft\Windows")
    }
    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        $dRoot = $drive.Name.TrimEnd('\')
        $raw += @(
            "$dRoot\`$Recycle.Bin",
            "$dRoot\System Volume Information",
            "$dRoot\Recovery",
            "$dRoot\Boot",
            "$dRoot\EFI"
        )
    }
    if ($env:DISK_CLEAN_SANDBOX -eq "1") {
        $sbRb = if ($env:DISK_CLEAN_RECYCLE_DIR) { $env:DISK_CLEAN_RECYCLE_DIR } else { Join-Path $env:USERPROFILE '$Recycle.Bin' }
        if ($sbRb) { $raw += $sbRb }
    }
    foreach ($p in $raw) {
        if (-not [string]::IsNullOrWhiteSpace($p)) {
            try {
                $norm = [System.IO.Path]::GetFullPath($p).TrimEnd('\').ToLowerInvariant() + '\'
                if (-not $list.Contains($norm)) { $list.Add($norm) }
            } catch {}
        }
    }
    return $list.ToArray()
}

# 路径安全护栏（唯一破坏性操作入口）：系统目录前缀默认拒绝 + 窄动作白名单 + UNC/设备路径拒绝
function Test-SafeTarget {
    param(
        [string]$Path,
        [string]$Action
    )
    if ([string]::IsNullOrWhiteSpace($Path)) {
        return @{ ok = $false; reason = "EMPTY_PATH" }
    }
    $validActions = @("clear", "delete", "quarantine", "restore", "purge", "recycle-item")
    if ($validActions -notcontains $Action) {
        return @{ ok = $false; reason = "INVALID_ACTION" }
    }
    if ($Path.StartsWith("\\") -or $Path.StartsWith("//")) {
        return @{ ok = $false; reason = "UNC_OR_DEVICE_PATH" }
    }
    if (-not [System.IO.Path]::IsPathRooted($Path)) {
        return @{ ok = $false; reason = "NOT_ROOTED" }
    }
    try {
        $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    } catch {
        return @{ ok = $false; reason = "INVALID_PATH" }
    }
    if ($full.StartsWith("\\")) {
        return @{ ok = $false; reason = "UNC_OR_DEVICE_PATH" }
    }
    $root = ([System.IO.Path]::GetPathRoot($full)).TrimEnd('\')
    if ($full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return @{ ok = $false; reason = "DRIVE_ROOT" }
    }

    $protectedRoots = @(
        $env:USERPROFILE,
        $env:windir,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        (Join-Path $env:USERPROFILE "AppData"),
        (Join-Path $env:USERPROFILE "AppData\Local"),
        (Join-Path $env:USERPROFILE "AppData\Roaming"),
        (Join-Path $env:USERPROFILE "AppData\LocalLow"),
        $env:LOCALAPPDATA,
        $env:APPDATA,
        (Join-Path $env:SystemDrive "Users"),
        (Join-Path $env:SystemDrive "Users\Default"),
        (Join-Path $env:SystemDrive "Users\Public"),
        (Join-Path $env:SystemDrive "Users\All Users")
    ) | Where-Object { $_ } | ForEach-Object {
        try { [System.IO.Path]::GetFullPath($_).TrimEnd('\') } catch {}
    }
    foreach ($pr in $protectedRoots) {
        if ($pr -and $full.Equals($pr, [System.StringComparison]::OrdinalIgnoreCase)) {
            return @{ ok = $false; reason = "PROTECTED_ROOT" }
        }
    }

    $fn = [System.IO.Path]::GetFileName($full).ToLowerInvariant()
    if (($fn -in $script:SystemCriticalFiles) -or ($fn -like "ntuser.dat*")) {
        return @{ ok = $false; reason = "SYSTEM_CRITICAL_FILE" }
    }

    if (Test-Path -LiteralPath $full) {
        try {
            $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                return @{ ok = $false; reason = "REPARSE_POINT" }
            }
        } catch {
            return @{ ok = $false; reason = "ACCESS_CHECK_FAILED" }
        }
    }

    # 窄动作白名单（仅针对已知系统内缓存/转储路径及当前用户回收站条目）
    $fullLower = $full.ToLowerInvariant()
    $winLower = if ($env:windir) { [System.IO.Path]::GetFullPath($env:windir).TrimEnd('\').ToLowerInvariant() } else { "" }
    $localLower = if ($env:LOCALAPPDATA) { [System.IO.Path]::GetFullPath($env:LOCALAPPDATA).TrimEnd('\').ToLowerInvariant() } else { "" }

    if ($Action -eq "recycle-item") {
        $sid = ([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value).ToLowerInvariant()
        $parent = [System.IO.Path]::GetDirectoryName($full)
        if ($parent) {
            $parentName = [System.IO.Path]::GetFileName($parent).ToLowerInvariant()
            $grandParent = [System.IO.Path]::GetDirectoryName($parent)
            if ($parentName -eq $sid -and $grandParent -and ($fn.StartsWith('$r') -or $fn.StartsWith('$i'))) {
                $gpName = [System.IO.Path]::GetFileName($grandParent).ToLowerInvariant()
                $gpParent = [System.IO.Path]::GetDirectoryName($grandParent)
                $driveRoot = ([System.IO.Path]::GetPathRoot($full)).TrimEnd('\')
                if ($gpName -eq '$recycle.bin' -and $gpParent -and $gpParent.TrimEnd('\').Equals($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                    return @{ ok = $true; reason = "WHITELIST_RECYCLE_ITEM" }
                }
                if ($env:DISK_CLEAN_SANDBOX -eq "1") {
                    $sbRb = if ($env:DISK_CLEAN_RECYCLE_DIR) { $env:DISK_CLEAN_RECYCLE_DIR } else { Join-Path $env:USERPROFILE '$Recycle.Bin' }
                    try {
                        $sbRbNorm = ([System.IO.Path]::GetFullPath($sbRb)).TrimEnd('\').ToLowerInvariant()
                        if ($grandParent.TrimEnd('\').ToLowerInvariant() -eq $sbRbNorm) {
                            return @{ ok = $true; reason = "WHITELIST_RECYCLE_ITEM" }
                        }
                    } catch {}
                }
            }
        }
        return @{ ok = $false; reason = "ACTION_NOT_ALLOWED_ON_TARGET" }
    }

    if ($winLower) {
        if ($fullLower -eq ($winLower + "\temp") -or $fullLower -eq ($winLower + "\softwaredistribution\download")) {
            if ($Action -eq "clear") { return @{ ok = $true; reason = "WHITELIST_CLEAR" } }
            return @{ ok = $false; reason = "ACTION_NOT_ALLOWED_ON_WHITELIST" }
        }
        if ($fullLower -eq ($winLower + "\memory.dmp")) {
            if ($Action -eq "delete") { return @{ ok = $true; reason = "WHITELIST_DELETE" } }
            return @{ ok = $false; reason = "ACTION_NOT_ALLOWED_ON_WHITELIST" }
        }
        $parentLower = ([System.IO.Path]::GetDirectoryName($full)).ToLowerInvariant()
        if ($parentLower -eq ($winLower + "\minidump") -and $fn -like "*.dmp") {
            if ($Action -eq "delete") { return @{ ok = $true; reason = "WHITELIST_DELETE" } }
            return @{ ok = $false; reason = "ACTION_NOT_ALLOWED_ON_WHITELIST" }
        }
    }
    if ($localLower) {
        $parentLower = ([System.IO.Path]::GetDirectoryName($full)).ToLowerInvariant()
        if ($parentLower -eq ($localLower + "\microsoft\windows\explorer") -and ($fn -like "thumbcache_*.db" -or $fn -like "iconcache_*.db")) {
            if ($Action -eq "delete") { return @{ ok = $true; reason = "WHITELIST_DELETE" } }
            return @{ ok = $false; reason = "ACTION_NOT_ALLOWED_ON_WHITELIST" }
        }
    }

    # 系统目录前缀默认拒绝
    $normWithSlash = $fullLower + "\"
    foreach ($prefix in (Get-SystemDenyPrefixes)) {
        if ($normWithSlash.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
            return @{ ok = $false; reason = "SYSTEM_PREFIX" }
        }
    }

    return @{ ok = $true; reason = "OK" }
}

# ------------------------------ 配置 ------------------------------
function Get-ConfigDir  { return (Join-Path $env:USERPROFILE ".disk-clean") }
function Get-ConfigPath { return (Join-Path (Get-ConfigDir) "config.json") }
function Get-LogDir     { return (Join-Path (Get-ConfigDir) "logs") }

function Get-DefaultConfig {
    [PSCustomObject]@{
        quarantine_days               = 7
        force_quarantine_system_drive = $true
        temp_keep_hours               = 24
        stale_node_modules_days       = 120
        delete_orphan_node_modules    = $false
        delete_stale_node_modules     = $true
        scan_roots                    = @("C:\", "D:\", "E:\")
        workspace_roots               = @()
        exclude_dirs                  = @(
            "$env:windir",
            "$env:ProgramFiles",
            "${env:ProgramFiles(x86)}",
            "$env:ProgramData",
            (Join-Path $env:USERPROFILE "AppData")
        )
        enabled_channels              = @("windows", "pip", "npm", "node-modules", "python-cache")
    }
}

function Read-Config {
    $def = Get-DefaultConfig
    $path = Get-ConfigPath
    if (Test-Path -LiteralPath $path) {
        try {
            $c = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            if ($c) {
                foreach ($prop in $def.PSObject.Properties) {
                    if (-not ($c.PSObject.Properties.Name -contains $prop.Name)) {
                        $c | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value
                    }
                }
                return $c
            }
        } catch {}
    }
    return $def
}

function Save-Config {
    param($Cfg)
    $dir = Get-ConfigDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $Cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Get-ConfigPath) -Encoding UTF8
}

# ------------------------------ 声明式渠道注册表（T3.1） ------------------------------
$script:ChannelRegistry = [ordered]@{
    "windows" = @{
        level          = "default"
        admin          = $true
        desc           = "临时文件 / Windows Update 缓存 / 缩略图 / 崩溃转储"
        busy_processes = @()
        timeout_sec    = 60
        rules          = @(
            @{ type = "clear_dir"; kind = "用户临时文件"; min_age_mode = "temp_keep_hours"; paths = { @($env:TEMP) } },
            @{ type = "clear_dir"; kind = "系统临时文件"; min_age_mode = "temp_keep_hours"; paths = { @((Join-Path $env:windir "Temp")) } },
            @{ type = "clear_dir"; kind = "Windows Update 缓存"; min_age_hours = 0; busy_processes = @("wuauserv", "TiWorker", "TrustedInstaller", "wuauclt"); paths = { @((Join-Path $env:windir "SoftwareDistribution\Download")) } },
            @{ type = "delete_glob"; kind = "缩略图/图标缓存"; dir = { Join-Path $env:LOCALAPPDATA "Microsoft\Windows\Explorer" }; patterns = @("thumbcache_*.db", "iconcache_*.db") },
            @{ type = "clear_dir"; kind = "崩溃转储(用户)"; min_age_hours = 0; paths = { @((Join-Path $env:LOCALAPPDATA "CrashDumps")) } },
            @{ type = "delete_path_glob"; kind = "系统崩溃转储"; patterns = { @((Join-Path $env:windir "Minidump\*.dmp"), (Join-Path $env:windir "MEMORY.DMP")) } }
        )
    }
    "pip" = @{
        level          = "default"
        admin          = $false
        desc           = "pip 下载缓存"
        busy_processes = @()
        timeout_sec    = 60
        rules          = @(
            @{ type = "clear_dir"; kind = "pip 缓存"; min_age_hours = 0; paths = { @((Join-Path $env:LOCALAPPDATA "pip\Cache"), (Join-Path $env:LOCALAPPDATA "pip\cache"), (Join-Path $env:USERPROFILE ".cache\pip")) } },
            @{ type = "command"; kind = "pip cache purge"; exe_names = @("python", "py", "python3"); args = @("-m", "pip", "cache", "purge"); timeout_sec = 60 }
        )
    }
    "npm" = @{
        level          = "default"
        admin          = $false
        desc           = "npm / pnpm / yarn 缓存"
        busy_processes = @()
        timeout_sec    = 60
        rules          = @(
            @{ type = "clear_dir"; kind = "npm 缓存"; min_age_hours = 0; paths = { @((Join-Path $env:LOCALAPPDATA "npm-cache"), (Join-Path $env:APPDATA "npm-cache")) } },
            @{ type = "clear_dir"; kind = "yarn 缓存"; min_age_hours = 0; paths = { @((Join-Path $env:LOCALAPPDATA "Yarn\Cache"), (Join-Path $env:LOCALAPPDATA "yarn\Berry\cache")) } },
            @{ type = "command"; kind = "npm cache clean"; exe_names = @("npm.cmd", "npm"); args = @("cache", "clean", "--force"); timeout_sec = 60 },
            @{ type = "command"; kind = "pnpm store prune"; exe_names = @("pnpm.cmd", "pnpm"); args = @("store", "prune"); timeout_sec = 60 },
            @{ type = "command"; kind = "yarn cache clean"; exe_names = @("yarn.cmd", "yarn"); args = @("cache", "clean"); timeout_sec = 60 }
        )
    }
    "node-modules" = @{
        level          = "default"
        admin          = $false
        desc           = "工作区内长期未用的 node_modules（需含 package.json 与锁文件）"
        busy_processes = @()
        timeout_sec    = 60
        rules          = @(
            @{ type = "handler"; handler = "Resolve-NodeModulesOps" }
        )
    }
    "python-cache" = @{
        level          = "default"
        admin          = $false
        desc           = "__pycache__ / .pytest_cache"
        busy_processes = @()
        timeout_sec    = 60
        rules          = @(
            @{ type = "handler"; handler = "Resolve-PythonCacheOps" }
        )
    }
    "browser" = @{
        level          = "optional"
        admin          = $false
        desc           = "Chrome / Edge 浏览器缓存(运行中自动跳过, 默认关闭)"
        busy_processes = @("chrome", "msedge")
        timeout_sec    = 60
        rules          = @(
            @{ type = "clear_dir"; kind = "Chrome 浏览器缓存"; min_age_hours = 0; busy_processes = @("chrome"); paths = { @((Join-Path $env:LOCALAPPDATA "Google\Chrome\User Data\Default\Cache"), (Join-Path $env:LOCALAPPDATA "Google\Chrome\User Data\Default\Code Cache")) } },
            @{ type = "clear_dir"; kind = "Edge 浏览器缓存"; min_age_hours = 0; busy_processes = @("msedge"); paths = { @((Join-Path $env:LOCALAPPDATA "Microsoft\Edge\User Data\Default\Cache"), (Join-Path $env:LOCALAPPDATA "Microsoft\Edge\User Data\Default\Code Cache")) } }
        )
    }
    "deep" = @{
        level          = "optional"
        admin          = $true
        desc           = "DISM 组件清理(慢, 彻底)"
        busy_processes = @()
        timeout_sec    = 600
        rules          = @(
            @{ type = "command"; kind = "DISM 组件清理"; exe_path = "dism.exe"; args = @("/Online", "/Cleanup-Image", "/StartComponentCleanup", "/NoRestart"); timeout_sec = 600 }
        )
    }
    "ai-cache" = @{
        level          = "optional"
        admin          = $false
        desc           = "uv 缓存清理; HuggingFace / PyTorch 模型缓存只读统计(默认关闭)"
        busy_processes = @()
        timeout_sec    = 60
        rules          = @(
            @{ type = "clear_dir"; kind = "uv 缓存"; min_age_hours = 0; paths = { @((Join-Path $env:LOCALAPPDATA "uv\cache"), (Join-Path $env:USERPROFILE ".cache\uv")) } },
            @{ type = "command"; kind = "uv cache clean"; exe_names = @("uv.exe", "uv"); args = @("cache", "clean"); timeout_sec = 60 },
            @{ type = "report_dir"; kind = "HuggingFace 模型缓存(只读)"; paths = { @(if ($env:HF_HOME) { $env:HF_HOME } else { Join-Path $env:USERPROFILE ".cache\huggingface" }) } },
            @{ type = "report_dir"; kind = "PyTorch 模型缓存(只读)"; paths = { @(if ($env:TORCH_HOME) { $env:TORCH_HOME } else { Join-Path $env:USERPROFILE ".cache\torch" }) } }
        )
    }
    "docker" = @{
        level          = "optional"
        admin          = $false
        desc           = "Docker 悬空镜像与构建缓存(绝不碰数据卷, 默认关闭)"
        busy_processes = @()
        timeout_sec    = 120
        rules          = @(
            @{ type = "handler"; handler = "Resolve-DockerOps" }
        )
    }
}
$script:ChannelDefs = $script:ChannelRegistry

function Test-ChannelName { param([string]$Name) return ($script:ChannelRegistry.Contains($Name)) }

function Resolve-TargetChannels {
    param([string]$Chan, $Cfg)
    if ($Chan) {
        if (-not (Test-ChannelName $Chan)) { Exit-Err "BAD_INPUT" ("未知渠道 '" + $Chan + "'，运行 disk-clean channels 查看") }
        return @($Chan)
    }
    return @($Cfg.enabled_channels)
}

# ------------------------------ 隔离区 ------------------------------
function Get-UserFallbackQuarantine {
    return (Join-Path $env:USERPROFILE ".disk-clean-quarantine")
}

function Get-LegacyFallbackQuarantine {
    return (Join-Path (Get-ConfigDir) "quarantine")
}

function Get-QuarantineRoot {
    param([string]$TargetPath)
    if ($env:DISK_CLEAN_SANDBOX -eq "1") {
        $fb = Get-UserFallbackQuarantine
        if (-not (Test-Path -LiteralPath $fb)) { New-Item -ItemType Directory -Path $fb -Force | Out-Null }
        return $fb
    }
    $root = [System.IO.Path]::GetPathRoot($TargetPath)
    if (-not $root) { $root = "$env:SystemDrive\" }
    $driveQ = Join-Path $root "disk-clean-quarantine"
    try {
        if (-not (Test-Path -LiteralPath $driveQ)) {
            New-Item -ItemType Directory -Path $driveQ -Force -ErrorAction Stop | Out-Null
        }
        return $driveQ
    } catch {
        # 非管理员无权写入系统盘根目录时，平滑降级到用户目录下的同盘隔离区，保证 O(1) 移动
        $sysRoot = ([System.IO.Path]::GetPathRoot($env:USERPROFILE)).TrimEnd('\')
        if ($root.TrimEnd('\').Equals($sysRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            $fb = Get-UserFallbackQuarantine
            if (-not (Test-Path -LiteralPath $fb)) { New-Item -ItemType Directory -Path $fb -Force | Out-Null }
            return $fb
        }
        return $driveQ
    }
}

function Get-AllQuarantineFolders {
    $result = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if ($env:DISK_CLEAN_SANDBOX -ne "1") {
        foreach ($drive in [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady }) {
            $q = Join-Path $drive.Name "disk-clean-quarantine"
            if ((Test-Path -LiteralPath $q) -and $seen.Add($q)) { $result.Add($q) }
        }
    }
    foreach ($fb in @((Get-UserFallbackQuarantine), (Get-LegacyFallbackQuarantine))) {
        if ((Test-Path -LiteralPath $fb) -and $seen.Add($fb)) { $result.Add($fb) }
    }
    return $result.ToArray()
}

function Parse-QuarantineTimestamp {
    param($Val)
    if ($null -eq $Val) { return $null }
    if ($Val -is [DateTime]) {
        if ($Val.Kind -eq [DateTimeKind]::Utc) { return $Val.ToLocalTime() }
        return $Val
    }
    if ($Val -is [DateTimeOffset]) { return $Val.LocalDateTime }
    if ($Val -is [string] -and -not [string]::IsNullOrWhiteSpace($Val)) {
        $dto = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($Val.Trim(), [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$dto)) {
            return $dto.LocalDateTime
        }
    }
    return $null
}

function Get-QuarantineExpiry {
    param($Item, [int]$Days = 7)
    if ($null -eq $Item) { return $null }
    if ($Days -le 0) { $Days = 7 }
    $baseTime = $null
    if ($Item.PSObject.Properties.Name -contains "QuarantinedAt" -and $null -ne $Item.QuarantinedAt) {
        $baseTime = Parse-QuarantineTimestamp $Item.QuarantinedAt
    }
    if ($null -eq $baseTime) {
        $originTxt = if ($Item.PSObject.Properties.Name -contains "OriginTxtPath" -and $Item.OriginTxtPath) { $Item.OriginTxtPath } else { $Item.Path + ".origin.txt" }
        if (Test-Path -LiteralPath $originTxt) {
            try {
                $fi = Get-Item -LiteralPath $originTxt -Force -ErrorAction Stop
                $baseTime = $fi.CreationTime
            } catch { $baseTime = $null }
        }
    }
    if ($null -eq $baseTime) { return $null }
    return $baseTime.AddDays($Days)
}

function Get-QuarantineItems {
    param([switch]$IncludeSize)
    $items = New-Object System.Collections.Generic.List[object]
    $dirs = New-Object System.Collections.Generic.List[System.IO.DirectoryInfo]
    foreach ($q in (Get-AllQuarantineFolders)) {
        try {
            foreach ($d in ([System.IO.DirectoryInfo]::new($q)).GetDirectories()) { $dirs.Add($d) }
        } catch {}
    }

    $records = New-Object System.Collections.Generic.List[object]
    $needSizeIndices = New-Object System.Collections.Generic.List[int]
    $needSizePaths = New-Object System.Collections.Generic.List[string]

    for ($i = 0; $i -lt $dirs.Count; $i++) {
        $d = $dirs[$i]
        $metaPath = $d.FullName + ".meta.json"
        $originTxtPath = $d.FullName + ".origin.txt"
        $origin = ""
        $quarantinedAt = $null
        $channel = ""
        $kind = ""
        $batchId = ""
        $hasMetaSize = $false
        $sz = 0.0

        if (Test-Path -LiteralPath $metaPath) {
            try {
                $meta = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
                if ($meta) {
                    $props = $meta.PSObject.Properties.Name
                    if ($props -contains "origin" -and $meta.origin) { $origin = [string]$meta.origin }
                    if ($props -contains "quarantined_at") { $quarantinedAt = Parse-QuarantineTimestamp $meta.quarantined_at }
                    if ($props -contains "channel" -and $meta.channel) { $channel = [string]$meta.channel }
                    if ($props -contains "kind" -and $meta.kind) { $kind = [string]$meta.kind }
                    if ($props -contains "batch_id" -and $meta.batch_id) { $batchId = [string]$meta.batch_id }
                    if ($props -contains "size_bytes" -and $null -ne $meta.size_bytes) {
                        $parsedSz = 0.0
                        if ([double]::TryParse([string]$meta.size_bytes, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedSz) -and $parsedSz -ge 0) {
                            $sz = $parsedSz
                            $hasMetaSize = $true
                        }
                    }
                }
            } catch {}
        }
        if (-not $origin -and (Test-Path -LiteralPath $originTxtPath)) {
            try { $origin = (Get-Content -LiteralPath $originTxtPath -Raw -Encoding UTF8 -ErrorAction Stop).Trim() } catch {}
        }

        if ($IncludeSize -and (-not $hasMetaSize)) {
            $needSizeIndices.Add($i)
            $needSizePaths.Add($d.FullName)
        }

        $records.Add([PSCustomObject]@{
            Path          = $d.FullName
            Origin        = $origin
            QuarantinedAt = $quarantinedAt
            Channel       = $channel
            Kind          = $kind
            BatchId       = $batchId
            HasMetaSize   = $hasMetaSize
            MetaPath      = $metaPath
            OriginTxtPath = $originTxtPath
            LastWriteTime = $d.LastWriteTime
            Size          = $sz
        })
    }

    if ($IncludeSize -and $needSizePaths.Count -gt 0) {
        $computed = [DiskCleanFast]::GetDirSizes($needSizePaths.ToArray(), 0)
        for ($j = 0; $j -lt $needSizeIndices.Count; $j++) {
            $idx = $needSizeIndices[$j]
            $records[$idx].Size = [double]$computed[$j]
        }
    }

    return $records.ToArray()
}

function Invoke-Quarantine {
    param(
        [string]$Path,
        [string]$Kind = "",
        [string]$Channel = "",
        [double]$SizeBytes = -1,
        [string]$BatchId = ""
    )
    $check = Test-SafeTarget -Path $Path -Action "quarantine"
    if (-not $check.ok) {
        return @{ ok = $false; from = $Path; to = ""; reason = $check.reason; is_safety = $true }
    }
    $actualSize = if ($SizeBytes -ge 0) { [long][math]::Round($SizeBytes) } else { [long][DiskCleanFast]::GetDirSize($Path, 0) }
    $qRoot = Get-QuarantineRoot $Path
    $name  = [System.IO.Path]::GetFileName($Path)
    $stamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $base  = Join-Path $qRoot ("{0}__{1}" -f $stamp, $name)
    $dest  = $base
    $i = 0
    while (Test-Path -LiteralPath $dest) { $i++; $dest = "{0}_{1}" -f $base, $i }
    try {
        Move-Item -LiteralPath $Path -Destination $dest -Force -ErrorAction Stop
        try { (Get-Item -LiteralPath $dest -Force -ErrorAction Stop).LastWriteTime = Get-Date } catch {}
        $meta = [ordered]@{
            schema_version = 1
            origin         = $Path
            quarantined_at = (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz")
            channel        = $Channel
            kind           = $Kind
            size_bytes     = $actualSize
            batch_id       = $BatchId
        }
        $metaJson = $meta | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText("$dest.meta.json", $metaJson, (New-Object System.Text.UTF8Encoding($false)))
        return @{ ok = $true; from = $Path; to = $dest; size_bytes = $actualSize; batch_id = $BatchId; is_safety = $false }
    } catch {
        return @{ ok = $false; from = $Path; to = ""; reason = $_.Exception.Message; is_safety = $false }
    }
}

# ------------------------------ 扫描 ------------------------------
$script:_DirCache     = @()
$script:_DirCacheKey  = ""
$script:_DirCacheDone = $false
$script:_WsCache      = @()
$script:_WsCacheKey   = ""
$script:_WsCacheDone  = $false

$script:NodeLockFiles = @(
    "package-lock.json",
    "pnpm-lock.yaml",
    "yarn.lock",
    "bun.lock",
    "bun.lockb"
)

function Find-CacheDirsForRoots {
    param([string[]]$RawRoots, $Cfg)
    $roots = @($RawRoots | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | ForEach-Object { (Resolve-Path -LiteralPath $_).Path })
    if ($roots.Count -eq 0) { return @() }
    $allExcludes = @()
    if ($Cfg.exclude_dirs) { $allExcludes += $Cfg.exclude_dirs }
    $allExcludes += (Get-SystemHardExcludes)
    $prefixes = Get-NormalizedPrefixes $allExcludes
    return @([DiskCleanFast]::FindCacheDirs($roots, $prefixes, $script:SystemCriticalDirNames, $script:ScanPruneDirNames))
}

function Get-CachedDirs {
    param($Cfg)
    $key = ($Cfg.scan_roots -join "|")
    if ($script:_DirCacheDone -and $script:_DirCacheKey -eq $key) { return $script:_DirCache }
    $script:_DirCache = Find-CacheDirsForRoots -RawRoots $Cfg.scan_roots -Cfg $Cfg
    $script:_DirCacheKey = $key
    $script:_DirCacheDone = $true
    return $script:_DirCache
}

function Get-WorkspaceDirs {
    param($Cfg)
    $ws = if ($Cfg.PSObject.Properties.Name -contains "workspace_roots" -and $Cfg.workspace_roots) { @($Cfg.workspace_roots) } else { @() }
    if ($ws.Count -eq 0) { return @() }
    $key = ($ws -join "|")
    if ($script:_WsCacheDone -and $script:_WsCacheKey -eq $key) { return $script:_WsCache }
    $script:_WsCache = Find-CacheDirsForRoots -RawRoots $ws -Cfg $Cfg
    $script:_WsCacheKey = $key
    $script:_WsCacheDone = $true
    return $script:_WsCache
}

function Test-HasNodeLockFile {
    param([string]$ProjectDir)
    foreach ($lf in $script:NodeLockFiles) {
        if (Test-Path -LiteralPath (Join-Path $ProjectDir $lf)) { return $true }
    }
    return $false
}

# ------------------------------ 外部命令超时与进程占用检测（T3.2） ------------------------------
function Format-WinProcessArgs {
    param([string[]]$ArgList)
    if (-not $ArgList -or $ArgList.Count -eq 0) { return "" }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($a in $ArgList) {
        if ($null -eq $a -or $a -eq "") { $parts.Add('""'); continue }
        if ($a -match '[\s"]') {
            $parts.Add('"' + ($a -replace '"', '\"') + '"')
        } else {
            $parts.Add($a)
        }
    }
    return ($parts -join " ")
}

function Invoke-ExternalCommand {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int]$TimeoutSec = 60
    )
    if ($CommandTimeoutSec -gt 0) { $TimeoutSec = $CommandTimeoutSec }
    if ($TimeoutSec -le 0) { $TimeoutSec = 60 }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = Format-WinProcessArgs -ArgList $ArgumentList
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        # 立即关闭标准输入，防止交互提示无限等待
        try { $proc.StandardInput.Close() } catch {}
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $finished = $proc.WaitForExit($TimeoutSec * 1000)
        if (-not $finished) {
            try { & taskkill.exe /PID $proc.Id /T /F *> $null } catch {}
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            try { [void]$proc.WaitForExit(1000) } catch {}
            return [PSCustomObject]@{
                ok        = $false
                timed_out = $true
                exit_code = -1
                stdout    = ""
                stderr    = ""
                error     = ("TIMEOUT after " + $TimeoutSec + "s")
            }
        }
        $stdout = $outTask.GetAwaiter().GetResult()
        $stderr = $errTask.GetAwaiter().GetResult()
        $ec = $proc.ExitCode
        $combinedErr = ($stderr + "`n" + $stdout).Trim()
        return [PSCustomObject]@{
            ok        = ($ec -eq 0)
            timed_out = $false
            exit_code = $ec
            stdout    = $stdout
            stderr    = $stderr
            error     = if ($ec -eq 0) { "" } else { ("exit " + $ec + $(if ($combinedErr) { ": " + $combinedErr } else { "" })) }
        }
    } catch {
        return [PSCustomObject]@{
            ok        = $false
            timed_out = $false
            exit_code = -1
            stdout    = ""
            stderr    = ""
            error     = $_.Exception.Message
        }
    } finally {
        try { $proc.Dispose() } catch {}
    }
}

function Test-BusyProcess {
    param([string[]]$ProcessNames)
    if (-not $ProcessNames -or $ProcessNames.Count -eq 0) { return @() }
    if ($env:DISK_CLEAN_SANDBOX -eq "1" -and ($null -ne $env:DISK_CLEAN_MOCK_PROCESSES)) {
        if ($env:DISK_CLEAN_MOCK_PROCESSES -eq "NONE" -or [string]::IsNullOrWhiteSpace($env:DISK_CLEAN_MOCK_PROCESSES)) {
            return @()
        }
        $mockSet = @($env:DISK_CLEAN_MOCK_PROCESSES -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $hits = New-Object System.Collections.Generic.List[string]
        foreach ($pn in $ProcessNames) {
            foreach ($m in $mockSet) {
                if ($m.Equals($pn, [System.StringComparison]::OrdinalIgnoreCase)) { [void]$hits.Add($pn) }
            }
        }
        return @($hits.ToArray() | Select-Object -Unique)
    }

    $hits = New-Object System.Collections.Generic.List[string]
    foreach ($pn in $ProcessNames) {
        if ($pn -ieq "wuauserv") {
            try {
                $svc = Get-Service -Name "wuauserv" -ErrorAction SilentlyContinue
                if ($svc -and $svc.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running) {
                    [void]$hits.Add("wuauserv")
                }
            } catch {}
        } else {
            try {
                $procs = @(Get-Process -Name $pn -ErrorAction SilentlyContinue)
                if ($procs.Count -gt 0) { [void]$hits.Add($pn) }
            } catch {}
        }
    }
    return @($hits.ToArray() | Select-Object -Unique)
}

# ------------------------------ 生成清理操作 ------------------------------
function New-Op {
    param(
        [string]$Channel,
        [string]$Kind,
        [string]$Path,
        [double]$Size,
        [string]$Action,
        [int]$MinAgeHours = 0,
        [Alias("Args")]
        [string[]]$CmdArgs = @(),
        [int]$TimeoutSec = 60,
        [string]$BlockedBy = ""
    )
    return [PSCustomObject]@{
        Channel     = $Channel
        Kind        = $Kind
        Path        = $Path
        Size        = $Size
        Action      = $Action
        MinAgeHours = $MinAgeHours
        Args        = @($CmdArgs)
        TimeoutSec  = $TimeoutSec
        BlockedBy   = $BlockedBy
    }
}

function Add-ClearOps {
    param([string]$Channel, [string]$Kind, [string[]]$Paths, [int]$MinAgeHours = 0, [string]$BlockedBy = "")
    $existing = @($Paths | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
    if ($existing.Count -eq 0) { return @() }
    $sizes = [DiskCleanFast]::GetDirSizes($existing, $MinAgeHours)
    $list = @()
    for ($i = 0; $i -lt $existing.Count; $i++) {
        $list += (New-Op -Channel $Channel -Kind $Kind -Path $existing[$i] -Size ([double]$sizes[$i]) -Action "clear" -MinAgeHours $MinAgeHours -BlockedBy $BlockedBy)
    }
    return $list
}

function Find-SafeExe {
    param([string[]]$Names)
    foreach ($n in $Names) {
        $g = Get-Command $n -ErrorAction SilentlyContinue
        if ($g -and $g.Source -and ($g.Source -notmatch 'WindowsApps')) { return $g.Source }
    }
    return $null
}

function Resolve-NodeModulesOps {
    param([string]$ChannelName, $Cfg)
    $ops = @()
    $picked = New-Object System.Collections.Generic.List[object]
    $cutoff = (Get-Date).AddDays(-$Cfg.stale_node_modules_days)
    foreach ($d in (Get-WorkspaceDirs $Cfg)) {
        if ($d.Name -ne "node_modules") { continue }
        $parent = Split-Path $d.FullPath -Parent
        if ($d.FullPath -match '[\\/]node_global[\\/]node_modules$') { continue }
        if (Test-Path -LiteralPath (Join-Path $parent "node.exe")) { continue }
        $hasPkg = Test-Path -LiteralPath (Join-Path $parent "package.json")
        if (-not $hasPkg) { continue }
        if (-not (Test-HasNodeLockFile -ProjectDir $parent)) { continue }
        $stale = $d.LastWriteTime -lt $cutoff
        if ($stale -and $Cfg.delete_stale_node_modules) {
            $picked.Add([PSCustomObject]@{ Path = $d.FullPath; Kind = "过期 node_modules" })
        }
    }
    if ($picked.Count -gt 0) {
        $sizes = [DiskCleanFast]::GetDirSizes(@($picked | ForEach-Object { $_.Path }), 0)
        for ($i = 0; $i -lt $picked.Count; $i++) {
            $ops += New-Op $ChannelName $picked[$i].Kind $picked[$i].Path ([double]$sizes[$i]) "quarantine"
        }
    }
    return $ops
}

function Resolve-PythonCacheOps {
    param([string]$ChannelName, $Cfg)
    $ops = @()
    $picked = @((Get-CachedDirs $Cfg) | Where-Object { $_.Name -ne "node_modules" })
    if ($picked.Count -gt 0) {
        $sizes = [DiskCleanFast]::GetDirSizes(@($picked | ForEach-Object { $_.FullPath }), 0)
        for ($i = 0; $i -lt $picked.Count; $i++) {
            $ops += New-Op $ChannelName $picked[$i].Name $picked[$i].FullPath ([double]$sizes[$i]) "quarantine"
        }
    }
    return $ops
}

function ConvertFrom-DockerSize {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 0.0 }
    $m = [regex]::Match($Text.Trim(), '^([0-9]+(?:\.[0-9]+)?)\s*([A-Za-z]+)')
    if (-not $m.Success) { return 0.0 }
    $num = 0.0
    if (-not [double]::TryParse($m.Groups[1].Value, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$num)) {
        return 0.0
    }
    $unit = $m.Groups[2].Value
    $mult = switch ($unit) {
        "B"   { 1.0; break }
        "kB"  { 1000.0; break }
        "KB"  { 1000.0; break }
        "KiB" { 1024.0; break }
        "MB"  { 1000000.0; break }
        "MiB" { 1048576.0; break }
        "GB"  { 1000000000.0; break }
        "GiB" { 1073741824.0; break }
        "TB"  { 1000000000000.0; break }
        "TiB" { 1099511627776.0; break }
        default { 1.0; break }
    }
    return ($num * $mult)
}

function Resolve-DockerOps {
    param([string]$ChannelName, $Cfg)
    $dockerExe = if ($env:DISK_CLEAN_SANDBOX -eq "1" -and $env:DISK_CLEAN_DOCKER_BIN) {
        $env:DISK_CLEAN_DOCKER_BIN
    } else {
        Find-SafeExe @("docker.exe", "docker")
    }
    if (-not $dockerExe) { return @() }

    $dfRes = Invoke-ExternalCommand -FilePath $dockerExe -ArgumentList @("system", "df", "--format", "{{json .}}") -TimeoutSec 20
    if (-not $dfRes.ok -or [string]::IsNullOrWhiteSpace($dfRes.stdout)) { return @() }

    $ops = @()
    foreach ($line in ($dfRes.stdout -split "`r?`n")) {
        $trimmed = $line.Trim()
        if (-not $trimmed) { continue }
        try {
            $row = $trimmed | ConvertFrom-Json
            if (-not $row) { continue }
            $reclaim = ConvertFrom-DockerSize ([string]$row.Reclaimable)
            switch ([string]$row.Type) {
                "Images" {
                    $ops += New-Op -Channel $ChannelName -Kind "Docker 悬空镜像 (image prune)" -Path $dockerExe -Size $reclaim -Action "command" -Args @("image", "prune", "-f") -TimeoutSec 120
                    break
                }
                "Build Cache" {
                    $ops += New-Op -Channel $ChannelName -Kind "Docker 构建缓存 (builder prune)" -Path $dockerExe -Size $reclaim -Action "command" -Args @("builder", "prune", "-f") -TimeoutSec 120
                    break
                }
                "Local Volumes" {
                    $volSz = ConvertFrom-DockerSize ([string]$row.Size)
                    $ops += New-Op -Channel $ChannelName -Kind "Docker 数据卷(只读不清理)" -Path "docker:volumes" -Size $volSz -Action "report"
                    break
                }
            }
        } catch {}
    }
    return $ops
}

function Get-ChannelOps {
    param([string]$ChannelName, $Cfg)
    if (-not $script:ChannelRegistry.Contains($ChannelName)) { return @() }
    $def = $script:ChannelRegistry[$ChannelName]
    $ops = @()
    $keepHours = if ($null -ne $Cfg.temp_keep_hours) { [int]$Cfg.temp_keep_hours } else { 24 }
    $chanBusy = @(Test-BusyProcess -ProcessNames $def.busy_processes)

    foreach ($rule in $def.rules) {
        $ruleBusy = if ($rule.ContainsKey("busy_processes") -and $rule.busy_processes) {
            @(Test-BusyProcess -ProcessNames $rule.busy_processes)
        } else {
            $chanBusy
        }
        $blockedBy = if ($ruleBusy.Count -gt 0) { ($ruleBusy -join ",") } else { "" }

        switch ($rule.type) {
            "clear_dir" {
                $minAge = if ($rule.min_age_mode -eq "temp_keep_hours") { $keepHours } elseif ($rule.ContainsKey("min_age_hours")) { [int]$rule.min_age_hours } else { 0 }
                $paths = @(& $rule.paths)
                $ops += Add-ClearOps $ChannelName $rule.kind $paths $minAge $blockedBy
                break
            }
            "report_dir" {
                $paths = @(& $rule.paths | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
                if ($paths.Count -gt 0) {
                    $sizes = [DiskCleanFast]::GetDirSizes($paths, 0)
                    for ($i = 0; $i -lt $paths.Count; $i++) {
                        $ops += New-Op -Channel $ChannelName -Kind $rule.kind -Path $paths[$i] -Size ([double]$sizes[$i]) -Action "report"
                    }
                }
                break
            }
            "delete_glob" {
                $dirPath = & $rule.dir
                if ($dirPath -and (Test-Path -LiteralPath $dirPath)) {
                    foreach ($f in (Get-ChildItem -LiteralPath $dirPath -File -Force -ErrorAction SilentlyContinue)) {
                        $matched = $false
                        foreach ($pat in $rule.patterns) {
                            if ($f.Name -like $pat) { $matched = $true; break }
                        }
                        if ($matched) {
                            $ops += New-Op -Channel $ChannelName -Kind $rule.kind -Path $f.FullName -Size ([double]$f.Length) -Action "delete" -BlockedBy $blockedBy
                        }
                    }
                }
                break
            }
            "delete_path_glob" {
                foreach ($pat in (& $rule.patterns)) {
                    foreach ($f in (Get-ChildItem -Path $pat -File -Force -ErrorAction SilentlyContinue)) {
                        $ops += New-Op -Channel $ChannelName -Kind $rule.kind -Path $f.FullName -Size ([double]$f.Length) -Action "delete" -BlockedBy $blockedBy
                    }
                }
                break
            }
            "command" {
                $exe = if ($rule.ContainsKey("exe_path") -and $rule.exe_path) { $rule.exe_path } else { Find-SafeExe $rule.exe_names }
                if ($exe) {
                    $tmo = if ($rule.ContainsKey("timeout_sec") -and $rule.timeout_sec) { [int]$rule.timeout_sec } else { [int]$def.timeout_sec }
                    $ops += New-Op -Channel $ChannelName -Kind $rule.kind -Path $exe -Size 0.0 -Action "command" -Args $rule.args -TimeoutSec $tmo -BlockedBy $blockedBy
                }
                break
            }
            "handler" {
                $ops += @(& $rule.handler -ChannelName $ChannelName -Cfg $Cfg)
                break
            }
        }
    }
    return $ops
}

# ------------------------------ 执行操作（纯数据层，无输出副作用） ------------------------------
function Invoke-ApplyChannelOps {
    param($Ops, [string]$BatchId = "")
    $executed = New-Object System.Collections.Generic.List[object]
    $skipped  = New-Object System.Collections.Generic.List[object]
    $failed   = New-Object System.Collections.Generic.List[object]
    $freed    = 0.0

    foreach ($op in $Ops) {
        $path = $op.Path
        if ($op.Action -eq "report") {
            $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "report"; reason = "READONLY_STATS" })
            continue
        }
        $blockedBy = if ($op.PSObject.Properties.Name -contains "BlockedBy" -and $op.BlockedBy) { [string]$op.BlockedBy } else { "" }
        if (-not $blockedBy) {
            if ($op.Channel -eq "browser") {
                if ($path -match 'Chrome') { $blockedBy = ((Test-BusyProcess @("chrome")) -join ",") }
                elseif ($path -match 'Edge') { $blockedBy = ((Test-BusyProcess @("msedge")) -join ",") }
            } elseif ($op.Channel -eq "windows" -and $path -match 'SoftwareDistribution\\Download$') {
                $blockedBy = ((Test-BusyProcess @("wuauserv", "TiWorker", "TrustedInstaller", "wuauclt")) -join ",")
            }
        }
        if ($blockedBy) {
            $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = $op.Action; reason = ("PROCESS_RUNNING:" + $blockedBy) })
            continue
        }

        switch ($op.Action) {

            "clear" {
                if (-not (Test-Path -LiteralPath $path)) {
                    $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "clear"; reason = "NOT_FOUND" })
                    continue
                }
                $chk = Test-SafeTarget -Path $path -Action "clear"
                if (-not $chk.ok) {
                    $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "clear"; reason = $chk.reason })
                    continue
                }
                try {
                    $delta = [double][DiskCleanFast]::ClearDir($path, $op.MinAgeHours, $script:SystemCriticalFiles)
                    $freed += $delta
                    $executed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; to = ""; action = "clear"; size_bytes = [long][math]::Round($delta); status = "ok"; detail = "" })
                } catch {
                    $failed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "clear"; error = $_.Exception.Message })
                }
                break
            }

            "delete" {
                if (-not (Test-Path -LiteralPath $path)) {
                    $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "delete"; reason = "NOT_FOUND" })
                    continue
                }
                $chk = Test-SafeTarget -Path $path -Action "delete"
                if (-not $chk.ok) {
                    $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "delete"; reason = $chk.reason })
                    continue
                }
                try {
                    $delRes = [DiskCleanFast]::SafeDelete($path)
                    if ($delRes.Ok) {
                        $delta = if ($delRes.DeletedBytes -gt 0) { [double]$delRes.DeletedBytes } else { [double]$op.Size }
                        $freed += $delta
                        $executed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; to = ""; action = "delete"; size_bytes = [long][math]::Round($delta); status = "ok"; detail = "" })
                    } else {
                        $errMsg = if ($delRes.Errors.Count -gt 0) { ($delRes.Errors -join "; ") } else { "DELETE_FAILED" }
                        $failed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "delete"; error = $errMsg })
                    }
                } catch {
                    $failed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "delete"; error = $_.Exception.Message })
                }
                break
            }

            "quarantine" {
                if (-not (Test-Path -LiteralPath $path)) {
                    $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "quarantine"; reason = "NOT_FOUND" })
                    continue
                }
                try {
                    $r = Invoke-Quarantine -Path $path -Kind $op.Kind -Channel $op.Channel -SizeBytes $op.Size -BatchId $BatchId
                    if ($r.ok) {
                        $freed += $op.Size
                        $executed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $r.from; to = $r.to; action = "quarantine"; size_bytes = [long][math]::Round($op.Size); status = "ok"; detail = $r.batch_id })
                    } elseif ($r.is_safety) {
                        $skipped.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "quarantine"; reason = $r.reason })
                    } else {
                        $failed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "quarantine"; error = $r.reason })
                    }
                } catch {
                    $failed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "quarantine"; error = $_.Exception.Message })
                }
                break
            }

            "command" {
                $tmo = if ($op.PSObject.Properties.Name -contains "TimeoutSec" -and $op.TimeoutSec -gt 0) { [int]$op.TimeoutSec } else { 60 }
                $cmdRes = Invoke-ExternalCommand -FilePath $path -ArgumentList @($op.Args) -TimeoutSec $tmo
                if ($cmdRes.ok) {
                    $executed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; to = ""; action = "command"; size_bytes = [long][math]::Round($op.Size); status = "ok"; detail = ("exit " + $cmdRes.exit_code) })
                    if ($op.Size -gt 0) { $freed += $op.Size }
                } else {
                    $failed.Add([PSCustomObject]@{ channel = $op.Channel; kind = $op.Kind; path = $path; action = "command"; error = $cmdRes.error; timed_out = $cmdRes.timed_out })
                }
                break
            }
        }
    }

    return [PSCustomObject]@{
        executed    = @($executed.ToArray())
        skipped     = @($skipped.ToArray())
        failed      = @($failed.ToArray())
        freed_bytes = [double]$freed
    }
}

function Save-Report {
    param([string]$Text)
    $dir = Get-LogDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir ("report_" + (Get-Date -Format "yyyyMMdd_HHmmss") + ".txt")
    [System.IO.File]::WriteAllText($file, $Text, (New-Object System.Text.UTF8Encoding($false)))
    return $file
}

# ------------------------------ 子命令动作 ------------------------------
function Show-Channels {
    $cfg = Read-Config
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($k in $script:ChannelDefs.Keys) {
        $d = $script:ChannelDefs[$k]
        $list.Add([PSCustomObject]@{
            name        = $k
            level       = $d.level
            admin       = [bool]$d.admin
            enabled     = [bool]($cfg.enabled_channels -contains $k)
            description = $d.desc
        })
    }
    if ($Json) {
        Write-JsonEnvelope -Command "channels" -Ok $true -Data ([ordered]@{
            enabled_channels = @($cfg.enabled_channels)
            channels         = @($list.ToArray())
        })
        return
    }
    Write-Con "渠道 (清理类别) —— 带 * 为当前启用："
    foreach ($c in $list) {
        $mark = if ($c.enabled) { "*" } else { " " }
        $admin = if ($c.admin) { "需管理员" } else { "无需管理员" }
        Write-Con (" [{0}] {1,-14} {2,-8} {3,-8} {4}" -f $mark, $c.name, $c.level, $admin, $c.description)
    }
}

function Get-PlanDir {
    return (Join-Path (Get-ConfigDir) "plans")
}

function Save-PlanSnapshot {
    param([string[]]$Channels, $FlatItems)
    $planDir = Get-PlanDir
    if (-not (Test-Path -LiteralPath $planDir)) { New-Item -ItemType Directory -Path $planDir -Force | Out-Null }
    $staleCutoff = (Get-Date).AddHours(-24)
    foreach ($old in (Get-ChildItem -LiteralPath $planDir -Filter "*.json" -File -ErrorAction SilentlyContinue)) {
        if ($old.LastWriteTime -lt $staleCutoff) {
            try { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue } catch {}
        }
    }
    $now = Get-Date
    $expires = $now.AddMinutes(60)
    $planId = "plan_" + ($now.ToString("yyyyMMdd_HHmmss")) + "_" + ([guid]::NewGuid().ToString("N").Substring(0, 8))
    $snap = [ordered]@{
        schema_version = 1
        plan_id        = $planId
        created_at     = $now.ToString("yyyy-MM-ddTHH:mm:sszzz")
        expires_at     = $expires.ToString("yyyy-MM-ddTHH:mm:sszzz")
        channels       = @($Channels)
        ops            = @($FlatItems)
    }
    $planPath = Join-Path $planDir ($planId + ".json")
    [System.IO.File]::WriteAllText($planPath, ($snap | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
    return [PSCustomObject]@{
        plan_id         = $planId
        plan_expires_at = $snap.expires_at
        plan_path       = $planPath
    }
}

function Get-PreviewData {
    param([string]$Chan, [switch]$PersistPlan)
    $cfg = Read-Config
    $names = Resolve-TargetChannels $Chan $cfg
    $total = 0.0
    $count = 0
    $channelEntries = New-Object System.Collections.Generic.List[object]
    $flatItems = New-Object System.Collections.Generic.List[object]

    foreach ($n in $names) {
        $ops = @(Get-ChannelOps $n $cfg)
        $cSize = 0.0
        $cItems = New-Object System.Collections.Generic.List[object]
        foreach ($op in $ops) {
            $isReclaimable = ($op.Action -ne "report") -and ([string]::IsNullOrWhiteSpace($op.BlockedBy))
            if ($isReclaimable) {
                $total += $op.Size
                $cSize += $op.Size
            }
            $count++
            $itemObj = [PSCustomObject]@{
                channel       = $op.Channel
                kind          = $op.Kind
                path          = $op.Path
                size_bytes    = [long][math]::Round($op.Size)
                action        = $op.Action
                min_age_hours = $op.MinAgeHours
                args          = @($op.Args)
                timeout_sec   = $op.TimeoutSec
                blocked_by    = $op.BlockedBy
                reclaimable   = $isReclaimable
            }
            $cItems.Add($itemObj)
            $flatItems.Add($itemObj)
        }
        $channelEntries.Add([PSCustomObject]@{
            channel    = $n
            count      = $ops.Count
            size_bytes = [long][math]::Round($cSize)
            items      = @($cItems.ToArray())
        })
    }

    $now = Get-Date
    $qItems = @(Get-QuarantineItems -IncludeSize)
    $expired = New-Object System.Collections.Generic.List[object]
    $expTotal = 0.0
    foreach ($it in $qItems) {
        $exp = Get-QuarantineExpiry $it $cfg.quarantine_days
        if ($null -ne $exp -and $exp -le $now) {
            $label = if ($it.Origin) { $it.Origin } else { [System.IO.Path]::GetFileName($it.Path) }
            $expired.Add([PSCustomObject]@{
                path       = $it.Path
                origin     = $it.Origin
                label      = $label
                size_bytes = [long][math]::Round($it.Size)
                action     = "purge"
            })
            $expTotal += $it.Size
        }
    }

    $planIdVal = $null
    $planExpVal = $null
    if ($PersistPlan) {
        $savedPlan = Save-PlanSnapshot -Channels $names -FlatItems $flatItems.ToArray()
        $planIdVal = $savedPlan.plan_id
        $planExpVal = $savedPlan.plan_expires_at
    }

    return [PSCustomObject]@{
        plan_id            = $planIdVal
        plan_expires_at    = $planExpVal
        channels           = @($channelEntries.ToArray())
        items              = @($flatItems.ToArray())
        total_count        = $count
        total_size_bytes   = [long][math]::Round($total)
        expired_quarantine = [PSCustomObject]@{
            count      = $expired.Count
            size_bytes = [long][math]::Round($expTotal)
            items      = @($expired.ToArray())
        }
    }
}

function Invoke-Preview {
    param([string]$Chan)
    $persist = ($Json -or $SavePlan)
    $data = Get-PreviewData -Chan $Chan -PersistPlan:$persist
    if ($Json) {
        Write-JsonEnvelope -Command "preview" -Ok $true -Data $data
        return
    }
    foreach ($ch in $data.channels) {
        Write-Con ""
        Write-Con ("渠道: " + $ch.channel + "  (" + $ch.count + " 项)")
        foreach ($op in $ch.items) {
            $tag = if ($op.action -eq "report") { "readonly" } elseif ($op.blocked_by) { "skip:" + $op.blocked_by } else { $op.action }
            Write-Con ("  - " + $op.kind + "  " + (Format-Bytes $op.size_bytes) + "  [" + $tag + "]  " + $op.path)
        }
    }
    if ($data.expired_quarantine.count -gt 0) {
        Write-Con ""
        Write-Con ("将永久删除的过期隔离项：" + $data.expired_quarantine.count + " 项 / " + (Format-Bytes $data.expired_quarantine.size_bytes))
        foreach ($it in $data.expired_quarantine.items) {
            Write-Con ("  - " + $it.label + "  " + (Format-Bytes $it.size_bytes) + "  [purge]  " + $it.path)
        }
    }
    Write-Con ""
    Write-Con ("共 " + $data.total_count + " 项，预计可释放 " + (Format-Bytes $data.total_size_bytes) + "（只读预览，未删除任何内容）")
    if ($data.plan_id) {
        Write-Con ("plan_id: " + $data.plan_id)
        Write-Con ("确认无误后运行：disk-clean apply -PlanId " + $data.plan_id + " -Confirm")
    } else {
        Write-Con "确认无误后运行：disk-clean apply -Confirm"
    }
}

function Invoke-Apply {
    param([string]$Chan)
    if (-not $Confirm) { Exit-Err "CONFIRM_REQUIRED" "apply 会真正删除/隔离文件，必须先加 -Confirm（建议先跑 preview）" }

    if ($RequirePlan -and [string]::IsNullOrWhiteSpace($PlanId)) {
        Exit-Err "PLAN_ID_REQUIRED" "必须提供有效的 -PlanId（请先运行 preview 生成预览快照）" "apply"
    }

    $cfg = Read-Config
    $planOpsByChannel = $null
    $names = @()
    if (-not [string]::IsNullOrWhiteSpace($PlanId)) {
        if ($PlanId -notmatch '^[A-Za-z0-9_-]+$') {
            Exit-Err "INVALID_PLAN_ID" ("无效的 plan_id 格式: " + $PlanId) "apply"
        }
        $planPath = Join-Path (Get-PlanDir) ($PlanId + ".json")
        if (-not (Test-Path -LiteralPath $planPath)) {
            Exit-Err "INVALID_PLAN_ID" ("未找到对应的预览快照 plan_id: " + $PlanId) "apply"
        }
        try {
            $planSnap = Get-Content -LiteralPath $planPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
        } catch {
            Exit-Err "INVALID_PLAN_ID" ("预览快照损坏: " + $PlanId) "apply"
        }
        $expDt = Parse-QuarantineTimestamp $planSnap.expires_at
        if ($null -eq $expDt -or (Get-Date) -gt $expDt) {
            Exit-Err "PLAN_EXPIRED" ("预览快照已过期，请重新运行 preview: " + $PlanId) "apply"
        }
        $snapChannels = @($planSnap.channels)
        if ($Chan) {
            if ($snapChannels -notcontains $Chan) {
                Exit-Err "PLAN_CHANNEL_MISMATCH" ("plan_id '" + $PlanId + "' 不包含渠道 '" + $Chan + "'") "apply"
            }
            $names = @($Chan)
        } else {
            $names = $snapChannels
        }
        $planOpsByChannel = @{}
        foreach ($n in $names) { $planOpsByChannel[$n] = New-Object System.Collections.Generic.List[object] }
        foreach ($po in @($planSnap.ops)) {
            if ($po -and $planOpsByChannel.ContainsKey([string]$po.channel)) {
                $reconstructed = New-Op -Channel ([string]$po.channel) -Kind ([string]$po.kind) -Path ([string]$po.path) -Size ([double]$po.size_bytes) -Action ([string]$po.action) -MinAgeHours ([int]$po.min_age_hours) -Args @($po.args) -TimeoutSec $(if ($po.PSObject.Properties.Name -contains "timeout_sec" -and $po.timeout_sec) { [int]$po.timeout_sec } else { 60 }) -BlockedBy $(if ($po.PSObject.Properties.Name -contains "blocked_by" -and $po.blocked_by) { [string]$po.blocked_by } else { "" })
                $planOpsByChannel[[string]$po.channel].Add($reconstructed)
            }
        }
    } else {
        $names = Resolve-TargetChannels $Chan $cfg
    }

    $lock = Acquire-DiskCleanLock
    if ($null -eq $lock) {
        Exit-Err "LOCK_BUSY" "另一个 disk-clean 进程正在运行，请稍后再试"
    }
    try {
        $batchId = (Get-Date -Format "yyyyMMdd_HHmmss") + "_" + ([guid]::NewGuid().ToString("N").Substring(0, 6))
        $rep = New-Object System.Collections.Generic.List[string]
        $rep.Add("disk-clean apply  " + (Get-Date -Format "yyyy-MM-dd HH:mm:ss"))
        $rep.Add("批次: " + $batchId)
        if ($PlanId) { $rep.Add("PlanId: " + $PlanId) }
        $rep.Add("渠道: " + ($names -join ", "))
        $rep.Add("")

        $total = 0.0
        $allExecuted = New-Object System.Collections.Generic.List[object]
        $allSkipped  = New-Object System.Collections.Generic.List[object]
        $allFailed   = New-Object System.Collections.Generic.List[object]
        $channelSummaries = New-Object System.Collections.Generic.List[object]

        foreach ($n in $names) {
            $ops = if ($null -ne $planOpsByChannel) { @($planOpsByChannel[$n].ToArray()) } else { @(Get-ChannelOps $n $cfg) }
            $res = Invoke-ApplyChannelOps -Ops $ops -BatchId $batchId
            $total += $res.freed_bytes
            foreach ($x in $res.executed) { $allExecuted.Add($x) }
            foreach ($x in $res.skipped)  { $allSkipped.Add($x) }
            foreach ($x in $res.failed)   { $allFailed.Add($x) }

            $channelSummaries.Add([PSCustomObject]@{
                channel        = $n
                freed_bytes    = [long][math]::Round($res.freed_bytes)
                executed_count = $res.executed.Count
                skipped_count  = $res.skipped.Count
                failed_count   = $res.failed.Count
                executed       = @($res.executed)
                skipped        = @($res.skipped)
                failed         = @($res.failed)
            })

            $rep.Add("渠道 " + $n + " 释放 " + (Format-Bytes $res.freed_bytes))
            foreach ($x in $res.executed) {
                if ($x.action -eq "quarantine") { $rep.Add("  隔离 " + $x.kind + "  " + $x.path + " -> " + $x.to) }
            }
            foreach ($x in $res.skipped) {
                $rep.Add("  跳过 " + $x.kind + "  " + $x.path + " (" + $x.reason + ")")
            }
            foreach ($x in $res.failed) {
                $rep.Add("  失败 " + $x.kind + "  " + $x.path + " (" + $x.error + ")")
            }
        }

        # 清理过期隔离项（T2.7 使用 SafeDelete）
        $now = Get-Date
        $expExecuted = New-Object System.Collections.Generic.List[object]
        $expSkipped  = New-Object System.Collections.Generic.List[object]
        $expFailed   = New-Object System.Collections.Generic.List[object]
        $expiredHeaderAdded = $false

        foreach ($it in (Get-QuarantineItems -IncludeSize)) {
            $exp = Get-QuarantineExpiry $it $cfg.quarantine_days
            if ($null -ne $exp -and $exp -le $now) {
                if (-not $expiredHeaderAdded) {
                    $rep.Add("")
                    $rep.Add("过期隔离项清理:")
                    $expiredHeaderAdded = $true
                }
                $label = if ($it.Origin) { $it.Origin } else { [System.IO.Path]::GetFileName($it.Path) }
                $chk = Test-SafeTarget -Path $it.Path -Action "purge"
                if (-not $chk.ok) {
                    $expSkipped.Add([PSCustomObject]@{ label = $label; path = $it.Path; size_bytes = [long][math]::Round($it.Size); reason = $chk.reason })
                    $rep.Add("  跳过过期隔离项(安全保护): " + $label + " (" + $chk.reason + ")")
                    continue
                }
                try {
                    $delRes = [DiskCleanFast]::SafeDelete($it.Path)
                    if ($delRes.Ok) {
                        if (Test-Path -LiteralPath $it.MetaPath) { Remove-Item -LiteralPath $it.MetaPath -Force -ErrorAction SilentlyContinue }
                        if (Test-Path -LiteralPath $it.OriginTxtPath) { Remove-Item -LiteralPath $it.OriginTxtPath -Force -ErrorAction SilentlyContinue }
                        $expExecuted.Add([PSCustomObject]@{ label = $label; path = $it.Path; size_bytes = [long][math]::Round($it.Size) })
                        $rep.Add("  永久删除过期隔离项: " + $label + " [" + (Format-Bytes $it.Size) + "] " + $it.Path)
                    } else {
                        $errMsg = if ($delRes.Errors.Count -gt 0) { ($delRes.Errors -join "; ") } else { "DELETE_FAILED" }
                        $expFailed.Add([PSCustomObject]@{ label = $label; path = $it.Path; error = $errMsg })
                        $rep.Add("  删除失败(过期隔离): " + $label + " (" + $errMsg + ")")
                    }
                } catch {
                    $expFailed.Add([PSCustomObject]@{ label = $label; path = $it.Path; error = $_.Exception.Message })
                    $rep.Add("  删除失败(过期隔离): " + $label + " (" + $_.Exception.Message + ")")
                }
            }
        }

        $rep.Add("")
        $rep.Add("总计释放: " + (Format-Bytes $total))
        $file = Save-Report ($rep -join "`r`n")

        $tightDrive = [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and ($_.AvailableFreeSpace / 1GB) -lt 15.0 } | Select-Object -First 1
        $tightHint = $null
        if ($total -lt 500MB -and $tightDrive) {
            $tightHint = [PSCustomObject]@{
                drive   = $tightDrive.Name
                free_gb = [math]::Round($tightDrive.AvailableFreeSpace / 1GB, 1)
            }
        }

        $applyData = [ordered]@{
            batch_id       = $batchId
            plan_id        = if ($PlanId) { $PlanId } else { $null }
            channels       = @($channelSummaries.ToArray())
            executed       = @($allExecuted.ToArray())
            skipped        = @($allSkipped.ToArray())
            failed         = @($allFailed.ToArray())
            expired_purged = [ordered]@{
                executed = @($expExecuted.ToArray())
                skipped  = @($expSkipped.ToArray())
                failed   = @($expFailed.ToArray())
            }
            freed_bytes    = [long][math]::Round($total)
            report_path    = $file
        }

        if ($Json) {
            Write-JsonEnvelope -Command "apply" -Ok $true -Data $applyData
            return
        }

        foreach ($cs in $channelSummaries) {
            Write-Con ""
            Write-Con ("== 渠道 " + $cs.channel + " ==")
            foreach ($x in $cs.executed) {
                switch ($x.action) {
                    "clear"      { Write-Con ("  清理  " + $x.kind + "  释放 " + (Format-Bytes $x.size_bytes)); break }
                    "delete"     { Write-Con ("  删除  " + $x.kind + "  " + $x.path); break }
                    "quarantine" {
                        Write-Con ("  隔离(可恢复)  " + $x.kind + "  [" + (Format-Bytes $x.size_bytes) + "]")
                        Write-Con ("       " + $x.path + "  ->  " + $x.to)
                        break
                    }
                    "command"    {
                        Write-Con ("  执行  " + $x.kind + $(if ($x.detail) { " (" + $x.detail + ")" } else { "" }))
                        break
                    }
                }
            }
            foreach ($x in $cs.skipped) {
                $why = if ($x.reason -eq "NOT_FOUND") { "不存在" } elseif ($x.reason -eq "READONLY_STATS") { "只读统计" } elseif ($x.reason -like "PROCESS_RUNNING:*") { "进程运行中: " + ($x.reason -replace '^PROCESS_RUNNING:', '') } else { "安全保护: " + $x.reason }
                Write-Con ("  跳过(" + $why + ")  " + $x.kind + "  " + $x.path)
            }
            foreach ($x in $cs.failed) {
                Write-Con ("  失败  " + $x.kind + "  " + $x.path + "  (" + $x.error + ")")
            }
        }
        if ($expExecuted.Count -gt 0 -or $expSkipped.Count -gt 0 -or $expFailed.Count -gt 0) {
            Write-Con ""
            Write-Con "== 过期隔离项清理 =="
            foreach ($x in $expExecuted) { Write-Con ("  永久删除(过期隔离)  " + $x.label + "  [" + (Format-Bytes $x.size_bytes) + "]  " + $x.path) }
            foreach ($x in $expSkipped)  { Write-Con ("  跳过(安全保护) 过期隔离项  " + $x.label + " (" + $x.reason + ")") }
            foreach ($x in $expFailed)   { Write-Con ("  删除失败(过期隔离)  " + $x.label + "  (" + $x.error + ")") }
        }
        Write-Con ""
        Write-Con ("完成。总计释放 " + (Format-Bytes $total) + "，报告已存 " + $file)
        if ($tightHint) {
            Write-Con ""
            Write-Con ("  提示: 本次常规缓存清理释放空间有限，且检测到 " + $tightHint.drive + " 剩余空间较紧 (" + $tightHint.free_gb + " GB)。")
            Write-Con "        如需排查长期未使用的沉睡软件或大文件，可随时运行: disk-clean audit"
        }
    } finally {
        Release-DiskCleanLock $lock
    }
}

function Restore-SingleQuarantineItem {
    param($Item)
    if (-not $Item.Origin) {
        return [PSCustomObject]@{ ok = $false; error_code = "NOT_FOUND"; reason = "该项目没有原始路径记录，无法自动恢复"; origin = ""; path = $Item.Path; batch_id = $Item.BatchId }
    }
    $chk = Test-SafeTarget -Path $Item.Origin -Action "restore"
    if (-not $chk.ok) {
        return [PSCustomObject]@{ ok = $false; error_code = "UNSAFE_TARGET"; reason = ("无法恢复到不安全路径: " + $Item.Origin + " (" + $chk.reason + ")"); origin = $Item.Origin; path = $Item.Path; batch_id = $Item.BatchId }
    }
    $exists = $false
    try { if (Get-Item -LiteralPath $Item.Origin -Force -ErrorAction SilentlyContinue) { $exists = $true } } catch {}
    if (-not $exists -and (Test-Path -LiteralPath $Item.Origin)) { $exists = $true }
    if ($exists) {
        return [PSCustomObject]@{ ok = $false; error_code = "RESTORE_CONFLICT"; reason = ("目标位置已存在，拒绝覆盖或嵌套: " + $Item.Origin); origin = $Item.Origin; path = $Item.Path; batch_id = $Item.BatchId }
    }
    try {
        $parent = Split-Path $Item.Origin -Parent
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null }
        Move-Item -LiteralPath $Item.Path -Destination $Item.Origin -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $Item.MetaPath) { Remove-Item -LiteralPath $Item.MetaPath -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $Item.OriginTxtPath) { Remove-Item -LiteralPath $Item.OriginTxtPath -Force -ErrorAction SilentlyContinue }
        return [PSCustomObject]@{ ok = $true; error_code = ""; reason = ""; origin = $Item.Origin; path = $Item.Path; size_bytes = [long][math]::Round($Item.Size); batch_id = $Item.BatchId; channel = $Item.Channel; kind = $Item.Kind }
    } catch {
        return [PSCustomObject]@{ ok = $false; error_code = "RESTORE_FAILED"; reason = $_.Exception.Message; origin = $Item.Origin; path = $Item.Path; batch_id = $Item.BatchId }
    }
}

function Invoke-Restore {
    param([string]$Index)
    $lock = Acquire-DiskCleanLock
    if ($null -eq $lock) {
        Exit-Err "LOCK_BUSY" "另一个 disk-clean 进程正在运行，请稍后再试"
    }
    try {
        $cfg = Read-Config
        $items = @(Get-QuarantineItems -IncludeSize)
        if ($Index -eq "") {
            $now = Get-Date
            $list = New-Object System.Collections.Generic.List[object]
            for ($i = 0; $i -lt $items.Count; $i++) {
                $it = $items[$i]
                $exp = Get-QuarantineExpiry $it $cfg.quarantine_days
                $isExp = ($null -ne $exp -and $exp -le $now)
                $list.Add([PSCustomObject]@{
                    index          = $i
                    origin         = $it.Origin
                    path           = $it.Path
                    channel        = $it.Channel
                    kind           = $it.Kind
                    size_bytes     = [long][math]::Round($it.Size)
                    batch_id       = $it.BatchId
                    quarantined_at = if ($it.QuarantinedAt) { $it.QuarantinedAt.ToString("yyyy-MM-ddTHH:mm:sszzz") } else { $null }
                    expired        = $isExp
                })
            }
            if ($Json) {
                Write-JsonEnvelope -Command "restore" -Ok $true -Data ([ordered]@{
                    mode  = "list"
                    count = $list.Count
                    items = @($list.ToArray())
                })
                return
            }
            if ($items.Count -eq 0) { Write-Con "隔离区为空，无需恢复。"; return }
            Write-Con "隔离区项目（disk-clean restore <序号> 或 restore last 可恢复）："
            foreach ($entry in $list) {
                $bNote = if ($entry.batch_id) { " [batch:" + $entry.batch_id + "]" } else { "" }
                Write-Con (" [" + $entry.index + "] " + (Format-Bytes $entry.size_bytes) + $bNote + "  " + $entry.origin + "  ->  " + $entry.path)
            }
            return
        }

        if ($items.Count -eq 0) {
            if ($Json) { Exit-Err "NOT_FOUND" "隔离区为空，无需恢复" "restore" }
            Write-Con "隔离区为空，无需恢复。"; return
        }

        if ($Index -ieq "last") {
            $withBatch = @($items | Where-Object { -not [string]::IsNullOrWhiteSpace($_.BatchId) })
            if ($withBatch.Count -eq 0) {
                Exit-Err "NOT_FOUND" "没有可按批次恢复的隔离记录（无 batch_id 元数据）" "restore"
            }
            $newest = $withBatch | Sort-Object @{ Expression = { if ($_.QuarantinedAt) { $_.QuarantinedAt } else { $_.LastWriteTime } }; Descending = $true } | Select-Object -First 1
            $targetBatch = $newest.BatchId
            $batchItems = @($withBatch | Where-Object { $_.BatchId -eq $targetBatch })

            $executed = New-Object System.Collections.Generic.List[object]
            $failed   = New-Object System.Collections.Generic.List[object]
            foreach ($it in $batchItems) {
                $r = Restore-SingleQuarantineItem $it
                if ($r.ok) { $executed.Add($r) } else { $failed.Add($r) }
            }
            $data = [ordered]@{
                mode     = "batch"
                batch_id = $targetBatch
                executed = @($executed.ToArray())
                skipped  = @()
                failed   = @($failed.ToArray())
            }
            if ($Json) {
                $allOk = ($failed.Count -eq 0)
                $errObj = if ($allOk) { $null } else { [ordered]@{ code = "BATCH_RESTORE_PARTIAL"; message = "部分批次条目恢复失败"; hint = "查看 data.failed" } }
                Write-JsonEnvelope -Command "restore" -Ok $allOk -Data $data -ErrorObj $errObj
                if (-not $allOk) { exit 1 }
                return
            }
            Write-Con ("按批次恢复 (batch_id=" + $targetBatch + ")：成功 " + $executed.Count + " 项，失败 " + $failed.Count + " 项")
            foreach ($x in $executed) { Write-Con ("  已恢复: " + $x.origin) }
            foreach ($x in $failed)   { Write-Con ("  恢复失败: " + $x.origin + "  (" + $x.reason + ")") }
            if ($failed.Count -gt 0) { exit 1 }
            return
        }

        $idx = if ($Index -match '^\d+$') { [int]$Index } else { [array]::IndexOf(($items | ForEach-Object { $_.Origin }), $Index) }
        if ($idx -lt 0 -or $idx -ge $items.Count) { Exit-Err "NOT_FOUND" "没有这个序号或路径，先运行 disk-clean restore 查看" "restore" }
        $it = $items[$idx]
        $res = Restore-SingleQuarantineItem $it
        if (-not $res.ok) {
            Exit-Err $res.error_code $res.reason "restore"
        }
        if ($Json) {
            Write-JsonEnvelope -Command "restore" -Ok $true -Data ([ordered]@{
                mode     = "single"
                batch_id = $res.batch_id
                executed = @($res)
                skipped  = @()
                failed   = @()
            })
            return
        }
        Write-Con ("已恢复: " + $res.origin)
    } finally {
        Release-DiskCleanLock $lock
    }
}

function Invoke-Status {
    $cfg = Read-Config
    $items = @(Get-QuarantineItems -IncludeSize)
    $qsize = 0.0
    $expCount = 0
    $now = Get-Date
    foreach ($it in $items) {
        $qsize += $it.Size
        $exp = Get-QuarantineExpiry $it $cfg.quarantine_days
        if ($null -ne $exp -and $exp -le $now) { $expCount++ }
    }
    $lastLog = $null
    $logDir = Get-LogDir
    if (Test-Path -LiteralPath $logDir) {
        $lastLog = Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
    $lastReportPath = if ($lastLog) { $lastLog.FullName } else { $null }
    if ($Json) {
        Write-JsonEnvelope -Command "status" -Ok $true -Data ([ordered]@{
            version               = $script:Version
            quarantine_count      = $items.Count
            quarantine_size_bytes = [long][math]::Round($qsize)
            quarantine_days       = [int]$cfg.quarantine_days
            expired_count         = $expCount
            enabled_channels      = @($cfg.enabled_channels)
            last_report           = $lastReportPath
        })
        return
    }
    Write-Con ("disk-clean " + $script:Version)
    $expNote = if ($expCount -gt 0) { ", 其中 " + $expCount + " 项已过期" } else { "" }
    Write-Con ("隔离区: " + $items.Count + " 项, 共 " + (Format-Bytes $qsize) + " (保留 " + $cfg.quarantine_days + " 天" + $expNote + ")")
    Write-Con ("启用渠道: " + ($cfg.enabled_channels -join ", "))
    if ($lastReportPath) { Write-Con ("最近报告: " + $lastReportPath) } else { Write-Con "最近报告: (无)" }
}

function Invoke-Doctor {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $psv = $PSVersionTable.PSVersion.ToString()
    $cfgExists = Test-Path -LiteralPath (Get-ConfigPath)
    $tools = [ordered]@{}
    foreach ($t in @("python", "pip", "npm", "pnpm", "yarn")) { $tools[$t] = [bool](Get-Command $t -ErrorAction SilentlyContinue) }
    $drives = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady } | ForEach-Object {
        [PSCustomObject]@{ Name = $_.Name; FreeGB = [math]::Round($_.AvailableFreeSpace / 1GB, 1) }
    })
    $data = [ordered]@{
        version       = $script:Version
        powershell    = $psv
        admin         = $isAdmin
        config_exists = $cfgExists
        tools         = $tools
        free_space_gb = @($drives)
    }
    if ($Json) {
        Write-JsonEnvelope -Command "doctor" -Ok $true -Data $data
    } else {
        Write-Con ("版本:       " + $script:Version)
        Write-Con ("PowerShell: " + $psv)
        Write-Con ("管理员:     " + $isAdmin + "  (windows/deep 渠道需要)")
        Write-Con ("配置存在:   " + $cfgExists)
        Write-Con ("工具:       python=" + $tools.python + " pip=" + $tools.pip + " npm=" + $tools.npm + " pnpm=" + $tools.pnpm + " yarn=" + $tools.yarn)
        foreach ($d in $drives) { Write-Con ("磁盘:       " + $d.Name + " 剩余 " + $d.FreeGB + " GB") }
    }
}

function Invoke-Audit {
    param([int]$MinMB = 0, [int]$Days = 90)
    $isAdaptive = ($MinMB -le 0)
    $minFreeGB = 999999.0
    foreach ($d in [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady }) {
        $freeGB = $d.AvailableFreeSpace / 1GB
        if ($freeGB -lt $minFreeGB) { $minFreeGB = $freeGB }
    }
    if ($isAdaptive) {
        if ($minFreeGB -le 15.0)     { $MinMB = 1024 }
        elseif ($minFreeGB -le 30.0) { $MinMB = 768 }
        else                         { $MinMB = 500 }
    }

    $candidateRoots = @()
    foreach ($drive in [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady }) {
        if ($drive.Name.ToUpper() -ne "$env:SystemDrive\") { $candidateRoots += $drive.Name }
    }
    $candidateRoots += @("$env:ProgramFiles", "${env:ProgramFiles(x86)}", (Join-Path $env:LOCALAPPDATA "Programs"))

    $sysKeywords = @("microsoft", "windows", "common files", "driver", "nvidia", "intel", "amd", "realtek", "directx", "vcredist", "dotnet", "package cache", "uninstall information")
    $hardPrefixes = Get-NormalizedPrefixes (Get-SystemHardExcludes)

    $apps = @([DiskCleanFast]::AuditApps($candidateRoots, $hardPrefixes, $script:SystemCriticalDirNames, $sysKeywords, $MinMB, $Days))
    $auditItems = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $apps.Count; $i++) {
        $a = $apps[$i]
        $auditItems.Add([PSCustomObject]@{
            index         = ($i + 1)
            path          = $a.Path
            size_bytes    = [long]$a.Size
            last_modified = $a.LastModified.ToString("yyyy-MM-ddTHH:mm:sszzz")
            days_ago      = [int]$a.DaysAgo
        })
    }

    if ($Json) {
        Write-JsonEnvelope -Command "audit" -Ok $true -Data ([ordered]@{
            min_size_mb = $MinMB
            stale_days  = $Days
            adaptive    = $isAdaptive
            min_free_gb = [math]::Round($minFreeGB, 1)
            count       = $auditItems.Count
            items       = @($auditItems.ToArray())
        })
        return
    }

    Write-Con ""
    Write-Con "=== disk-clean audit — 沉睡应用与大文件自主排查清单 ==="
    if ($isAdaptive) {
        Write-Con ("排查标准: 智能自适应阈值 >= " + (Format-Bytes ($MinMB * 1MB)) + "（检测到有磁盘剩余仅 " + [math]::Round($minFreeGB, 1) + " GB，优先抓大体量）且最后活跃早于 " + $Days + " 天前")
    } else {
        Write-Con ("排查标准: 用户指定阈值 >= " + (Format-Bytes ($MinMB * 1MB)) + " 且最后活跃早于 " + $Days + " 天前")
    }
    Write-Con "正在检索非系统核心及独立应用目录，请稍候..."
    Write-Con ""
    if ($apps.Count -eq 0) {
        Write-Con ("未发现体积超过 " + $MinMB + " MB 且早于 " + $Days + " 天未变动的应用目录。")
        Write-Con ""
        return
    }
    Write-Con ("发现 " + $apps.Count + " 个长期未活跃的大型应用/工具目录（仅供自主排查，默认绝不自动删除）：")
    Write-Con ""
    for ($i = 0; $i -lt $apps.Count; $i++) {
        $app = $apps[$i]
        Write-Con (" [{0}] {1,9}  最后变动: {2:yyyy-MM-dd} ({3}天前)  {4}" -f ($i + 1), (Format-Bytes $app.Size), $app.LastModified, $app.DaysAgo, $app.Path)
    }
    Write-Con ""
    Write-Con "---------------------------------------------------------------------"
    Write-Con "安全提示："
    Write-Con "* 以上为完整应用或工具目录，disk-clean 坚决不执行自动删除/隔离。"
    Write-Con "* 请根据需要自主核对；如需卸载，建议优先运行自带卸载程序(如 unins000.exe)或系统“设置 -> 安装的应用”。"
    Write-Con ""
}

function Invoke-Setup {
    $created = $false
    if (-not (Test-Path -LiteralPath (Get-ConfigPath))) {
        Save-Config (Get-DefaultConfig)
        $created = $true
    }
    $logDir = Get-LogDir
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    if ($Json) {
        Write-JsonEnvelope -Command "setup" -Ok $true -Data ([ordered]@{
            config_path    = (Get-ConfigPath)
            config_created = $created
            log_dir        = $logDir
        })
        return
    }
    if ($created) { Write-Con ("已生成默认配置: " + (Get-ConfigPath)) } else { Write-Con ("配置已存在: " + (Get-ConfigPath)) }
    Write-Con ""
    Write-Con "=== 安装报告 ==="
    Invoke-Doctor
    Write-Con ""
    Write-Con "下一步：disk-clean preview   （先看会清什么）"
    Write-Con "        disk-clean apply -Confirm  （确认后清理）"
}

function Invoke-AddRemove {
    param([string]$Name, [bool]$Add)
    $cmdName = if ($Add) { "add" } else { "remove" }
    if (-not (Test-ChannelName $Name)) { Exit-Err "BAD_INPUT" ("未知渠道 '" + $Name + "'，运行 disk-clean channels 查看") $cmdName }
    $cfg = Read-Config
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($c in $cfg.enabled_channels) { $list.Add($c) }
    $has = $list.Contains($Name)
    $changed = $false
    if ($Add -and -not $has) { $list.Add($Name); $changed = $true }
    elseif (-not $Add -and $has) { $list.Remove($Name) | Out-Null; $changed = $true }
    $cfg.enabled_channels = $list.ToArray()
    Save-Config $cfg
    if ($Json) {
        Write-JsonEnvelope -Command $cmdName -Ok $true -Data ([ordered]@{
            channel          = $Name
            enabled          = [bool]($list.Contains($Name))
            changed          = $changed
            enabled_channels = @($cfg.enabled_channels)
        })
        return
    }
    if ($Add -and $changed) { Write-Con ("已启用渠道: " + $Name) }
    elseif (-not $Add -and $changed) { Write-Con ("已停用渠道: " + $Name) }
    else { Write-Con ("渠道 '" + $Name + "' 已经是该状态") }
}

function Remove-McpJsonEntry {
    param([string]$JsonPath, [string]$ServerKey = "disk-clean")
    if (-not (Test-Path -LiteralPath $JsonPath)) { return @{ found = $false; removed = $false; backup = "" } }
    try {
        $raw = Get-Content -LiteralPath $JsonPath -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{ found = $false; removed = $false; backup = "" } }
        $obj = $raw | ConvertFrom-Json
        if ($obj -and ($obj.PSObject.Properties.Name -contains "mcpServers") -and $obj.mcpServers -and ($obj.mcpServers.PSObject.Properties.Name -contains $ServerKey)) {
            $bak = $JsonPath + ".bak"
            Copy-Item -LiteralPath $JsonPath -Destination $bak -Force -ErrorAction Stop
            $obj.mcpServers.PSObject.Properties.Remove($ServerKey)
            $outJson = $obj | ConvertTo-Json -Depth 10
            [System.IO.File]::WriteAllText($JsonPath, $outJson, (New-Object System.Text.UTF8Encoding($false)))
            return @{ found = $true; removed = $true; backup = $bak }
        }
    } catch {
        return @{ found = $true; removed = $false; backup = ""; error = $_.Exception.Message }
    }
    return @{ found = $false; removed = $false; backup = "" }
}

function Invoke-Uninstall {
    $dir = Get-ConfigDir
    if ($DryRun) {
        if ($Json) {
            Write-JsonEnvelope -Command "uninstall" -Ok $true -Data ([ordered]@{
                dry_run       = $true
                config_dir    = $dir
                all           = [bool]$All
                mcp_desktop   = (Join-Path $env:APPDATA "Claude\claude_desktop_config.json")
            })
            return
        }
        Write-Con "将移除："
        Write-Con ("  - 配置与日志目录: " + $dir)
        Write-Con ("  - PATH 中的: " + $dir)
        if ($All) { Write-Con "  - 各盘符及用户目录的 disk-clean 隔离区(含可恢复文件!)" }
        Write-Con "(仅预览，未执行)"
        return
    }
    if ($All -and -not $Confirm) { Exit-Err "CONFIRM_REQUIRED" "删除隔离区需要 -Confirm（里面的文件会被永久删除）" "uninstall" }

    $lock = Acquire-DiskCleanLock
    if ($null -eq $lock) {
        Exit-Err "LOCK_BUSY" "另一个 disk-clean 进程正在运行，请稍后再试" "uninstall"
    }
    try {
        $executed = New-Object System.Collections.Generic.List[object]
        $failed   = New-Object System.Collections.Generic.List[object]

        # T2.5 卸载对称：移除 Claude Desktop 与 Claude Code 的 MCP 注册（改前备份）
        if ($env:APPDATA) {
            $desktopCfg = Join-Path $env:APPDATA "Claude\claude_desktop_config.json"
            $rDesk = Remove-McpJsonEntry -JsonPath $desktopCfg -ServerKey "disk-clean"
            if ($rDesk.removed) {
                $executed.Add([PSCustomObject]@{ target = "claude_desktop_mcp"; path = $desktopCfg; backup = $rDesk.backup })
            } elseif ($rDesk.error) {
                $failed.Add([PSCustomObject]@{ target = "claude_desktop_mcp"; path = $desktopCfg; error = $rDesk.error })
            }
        }

        $claudeJson = Join-Path $env:USERPROFILE ".claude.json"
        if (Test-Path -LiteralPath $claudeJson) {
            try { Copy-Item -LiteralPath $claudeJson -Destination ($claudeJson + ".bak") -Force -ErrorAction SilentlyContinue } catch {}
        }
        if ($env:DISK_CLEAN_SANDBOX -ne "1") {
            $claudeCmd = Get-Command claude -ErrorAction SilentlyContinue
            if ($claudeCmd -and $claudeCmd.Source) {
                $claudeExe = $claudeCmd.Source
                if ($claudeExe -match '\.ps1$') {
                    $cmdSibling = $claudeExe -replace '\.ps1$', '.cmd'
                    if (Test-Path -LiteralPath $cmdSibling) { $claudeExe = $cmdSibling }
                }
                try {
                    & $claudeExe mcp remove disk-clean --scope user *> $null
                    if ($LASTEXITCODE -eq 0) {
                        $executed.Add([PSCustomObject]@{ target = "claude_code_mcp"; path = "claude mcp remove disk-clean --scope user"; backup = ($claudeJson + ".bak") })
                    }
                } catch {}
            }
        }
        if (Test-Path -LiteralPath $claudeJson) {
            $rCode = Remove-McpJsonEntry -JsonPath $claudeJson -ServerKey "disk-clean"
            if ($rCode.removed) {
                $executed.Add([PSCustomObject]@{ target = "claude_code_json"; path = $claudeJson; backup = $rCode.backup })
            }
        }

        $newQ = Get-UserFallbackQuarantine
        $migrationFailed = $false
        if (-not $All) {
            # 普通卸载前先将旧版降级隔离区迁移至独立目录，防止删配置目录时误删隔离文件
            $legacyQ = Get-LegacyFallbackQuarantine
            if (Test-Path -LiteralPath $legacyQ) {
                if (-not (Test-Path -LiteralPath $newQ)) { New-Item -ItemType Directory -Path $newQ -Force | Out-Null }
                foreach ($d in ([System.IO.DirectoryInfo]::new($legacyQ)).GetDirectories()) {
                    $dest = Join-Path $newQ $d.Name
                    $i = 0
                    while (Test-Path -LiteralPath $dest) { $i++; $dest = Join-Path $newQ ("{0}_{1}" -f $d.Name, $i) }
                    try {
                        Move-Item -LiteralPath $d.FullName -Destination $dest -Force -ErrorAction Stop
                        if (Test-Path -LiteralPath ($d.FullName + ".meta.json")) {
                            Move-Item -LiteralPath ($d.FullName + ".meta.json") -Destination ($dest + ".meta.json") -Force -ErrorAction SilentlyContinue
                        }
                        if (Test-Path -LiteralPath ($d.FullName + ".origin.txt")) {
                            Move-Item -LiteralPath ($d.FullName + ".origin.txt") -Destination ($dest + ".origin.txt") -Force -ErrorAction SilentlyContinue
                        }
                    } catch {
                        $migrationFailed = $true
                        $failed.Add([PSCustomObject]@{ target = "quarantine_migrate"; path = $d.FullName; error = $_.Exception.Message })
                    }
                }
            }
        } else {
            foreach ($q in (Get-AllQuarantineFolders)) {
                $chk = Test-SafeTarget -Path $q -Action "purge"
                if ($chk.ok) {
                    $delQ = [DiskCleanFast]::SafeDelete($q)
                    if ($delQ.Ok) {
                        $executed.Add([PSCustomObject]@{ target = "quarantine_dir"; path = $q })
                    } else {
                        $failed.Add([PSCustomObject]@{ target = "quarantine_dir"; path = $q; error = ($delQ.Errors -join "; ") })
                    }
                }
            }
        }

        $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
        if ($userPath) {
            $rawParts = $userPath -split ';' | Where-Object { $_ }
            $parts = @($rawParts | Where-Object { $_.TrimEnd('\') -ne $dir.TrimEnd('\') })
            if ($parts.Count -ne $rawParts.Count) {
                [Environment]::SetEnvironmentVariable("Path", ($parts -join ';'), "User")
                $executed.Add([PSCustomObject]@{ target = "user_path"; path = $dir })
            }
        }

        if (-not $All -and $migrationFailed) {
            foreach ($sub in @("config.json", "logs", "plans", "disk-clean.ps1", "disk-clean.cmd", "disk-clean-mcp-server.py", "disk-clean-mcp.cmd", "recycle_latest.json")) {
                $p = Join-Path $dir $sub
                if (Test-Path -LiteralPath $p) {
                    [void][DiskCleanFast]::SafeDelete($p)
                }
            }
        } elseif (Test-Path -LiteralPath $dir) {
            $delDir = [DiskCleanFast]::SafeDelete($dir)
            if ($delDir.Ok) {
                $executed.Add([PSCustomObject]@{ target = "config_dir"; path = $dir })
            } else {
                $failed.Add([PSCustomObject]@{ target = "config_dir"; path = $dir; error = ($delDir.Errors -join "; ") })
            }
        }

        if ($Json) {
            Write-JsonEnvelope -Command "uninstall" -Ok ($failed.Count -eq 0) -Data ([ordered]@{
                dry_run             = $false
                all                 = [bool]$All
                quarantine_retained = (-not $All)
                quarantine_dir      = $newQ
                executed            = @($executed.ToArray())
                failed              = @($failed.ToArray())
            })
            return
        }
        Write-Con "将移除："
        Write-Con ("  - 配置与日志目录: " + $dir)
        Write-Con ("  - PATH 中的: " + $dir)
        if (-not $All) { Write-Con ("提示：隔离区里的可恢复文件不会被删除（已保留于 " + $newQ + "）。") }
        foreach ($x in $executed) {
            if ($x.target -like "claude_*") { Write-Con ("  - 已清理 MCP 注册: " + $x.path + " (备份: " + $x.backup + ")") }
        }
        Write-Con "卸载完成。安装目录已删除；请重开终端使 PATH 生效。"
    } finally {
        Release-DiskCleanLock $lock
    }
}

# ------------------------------ T2.9 回收站按条目挑选保留 ------------------------------
function Get-RecycleSnapshotPath {
    return (Join-Path (Get-ConfigDir) "recycle_latest.json")
}

function Get-CurrentUserRecycleDirs {
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $dirs = New-Object System.Collections.Generic.List[string]
    if ($env:DISK_CLEAN_SANDBOX -eq "1") {
        $rbRoot = if ($env:DISK_CLEAN_RECYCLE_DIR) { $env:DISK_CLEAN_RECYCLE_DIR } else { Join-Path $env:USERPROFILE '$Recycle.Bin' }
        $userDir = Join-Path $rbRoot $sid
        if (Test-Path -LiteralPath $userDir) { $dirs.Add($userDir) }
        return $dirs.ToArray()
    }
    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $drive.IsReady -or $drive.DriveType -ne [System.IO.DriveType]::Fixed) { continue }
        $userDir = Join-Path (Join-Path $drive.Name '$Recycle.Bin') $sid
        if (Test-Path -LiteralPath $userDir) { $dirs.Add($userDir) }
    }
    return $dirs.ToArray()
}

function Get-RecycleBinItems {
    $raw = New-Object System.Collections.Generic.List[object]
    foreach ($rDir in (Get-CurrentUserRecycleDirs)) {
        $iFiles = @(Get-ChildItem -LiteralPath $rDir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '$I*' })
        foreach ($iFile in $iFiles) {
            $suffix = $iFile.Name.Substring(2)
            if ([string]::IsNullOrEmpty($suffix)) { continue }
            $rName = '$R' + $suffix
            $rPath = Join-Path $rDir $rName
            $rItem = $null
            try { $rItem = Get-Item -LiteralPath $rPath -Force -ErrorAction SilentlyContinue } catch {}
            if ($null -eq $rItem) { continue }

            $meta = [DiskCleanFast]::ParseRecycleInfo($iFile.FullName)
            $sz = 0L
            if ($rItem -is [System.IO.DirectoryInfo]) {
                $sz = [long][DiskCleanFast]::GetDirSize($rPath, 0)
            } else {
                $sz = [long]$rItem.Length
            }
            $delDt = if ($meta.Ok -and $meta.DeletedAtFileTime -gt 0) {
                try { [DateTime]::FromFileTimeUtc($meta.DeletedAtFileTime).ToLocalTime() } catch { $iFile.LastWriteTime }
            } else {
                $iFile.LastWriteTime
            }
            $origin = if ($meta.Ok -and $meta.Origin) { $meta.Origin } else { "" }
            $name = if ($origin) { [System.IO.Path]::GetFileName($origin) } else { $rName }

            $raw.Add([PSCustomObject]@{
                id           = $rName
                name         = $name
                origin       = $origin
                deleted_at   = $delDt.ToString("yyyy-MM-ddTHH:mm:sszzz")
                _sort_ticks  = $delDt.Ticks
                size_bytes   = $sz
                r_path       = $rPath
                i_path       = $iFile.FullName
            })
        }
    }

    $sorted = @($raw | Sort-Object @{ Expression = { $_._sort_ticks }; Descending = $true }, @{ Expression = { $_.id }; Ascending = $true })
    $result = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        $it = $sorted[$i]
        $result.Add([PSCustomObject]@{
            index      = $i
            id         = $it.id
            name       = $it.name
            origin     = $it.origin
            deleted_at = $it.deleted_at
            size_bytes = $it.size_bytes
            r_path     = $it.r_path
            i_path     = $it.i_path
        })
    }
    return $result.ToArray()
}

function Invoke-Recycle {
    $snapPath = Get-RecycleSnapshotPath
    $keepTokens = New-Object System.Collections.Generic.List[string]
    foreach ($k in $Keep) {
        if ($null -eq $k) { continue }
        foreach ($part in ($k -split ',')) {
            $t = $part.Trim()
            if ($t) { $keepTokens.Add($t) }
        }
    }

    if (-not $Confirm) {
        if ($KeepNone -or $keepTokens.Count -gt 0) {
            Exit-Err "CONFIRM_REQUIRED" "执行回收站删除必须显式传入 -Confirm；不带 -Confirm 时仅支持只读列出" "recycle"
        }
        $items = @(Get-RecycleBinItems)
        $now = Get-Date
        $expires = $now.AddMinutes(30)
        $totalSz = 0L
        foreach ($it in $items) { $totalSz += $it.size_bytes }

        $cfgDir = Get-ConfigDir
        if (-not (Test-Path -LiteralPath $cfgDir)) { New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null }
        $snap = [ordered]@{
            schema_version   = 1
            created_at       = $now.ToString("yyyy-MM-ddTHH:mm:sszzz")
            expires_at       = $expires.ToString("yyyy-MM-ddTHH:mm:sszzz")
            total_size_bytes = $totalSz
            items            = @($items)
        }
        [System.IO.File]::WriteAllText($snapPath, ($snap | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

        $data = [ordered]@{
            mode             = "list"
            snapshot_path    = $snapPath
            created_at       = $snap.created_at
            expires_at       = $snap.expires_at
            count            = $items.Count
            total_size_bytes = $totalSz
            items            = @($items)
        }
        if ($Json) {
            Write-JsonEnvelope -Command "recycle" -Ok $true -Data $data
            return
        }
        if ($items.Count -eq 0) {
            Write-Con "当前用户回收站为空。"
            return
        }
        Write-Con ("当前用户回收站共 " + $items.Count + " 项，总计 " + (Format-Bytes $totalSz) + "（快照有效期 30 分钟）：")
        foreach ($it in $items) {
            $origLabel = if ($it.origin) { $it.origin } else { $it.name }
            Write-Con (" [" + $it.index + "] " + $it.id + "  " + (Format-Bytes $it.size_bytes) + "  " + $origLabel + "  (删除于 " + $it.deleted_at + ")")
        }
        Write-Con ""
        Write-Con "保留指定条目并清空其余：disk-clean recycle -Keep <序号或ID,逗号分隔> -Confirm"
        Write-Con "全部永久清空（不保留任何条目）：disk-clean recycle -KeepNone -Confirm"
        return
    }

    # Execute mode (-Confirm)
    if ($KeepNone -and $keepTokens.Count -gt 0) {
        Exit-Err "BAD_INPUT" "不能同时指定 -Keep 和 -KeepNone" "recycle"
    }
    if ((-not $KeepNone) -and ($keepTokens.Count -eq 0)) {
        Exit-Err "KEEP_REQUIRED" "执行 recycle -Confirm 必须明确指定 -Keep <序号或ID列表> 或 -KeepNone" "recycle"
    }

    if (-not (Test-Path -LiteralPath $snapPath)) {
        Exit-Err "SNAPSHOT_MISSING" "未找到回收站快照，请先运行 disk-clean recycle 列出条目" "recycle"
    }
    try {
        $snap = Get-Content -LiteralPath $snapPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
    } catch {
        Exit-Err "SNAPSHOT_INVALID" "回收站快照损坏，请重新运行 disk-clean recycle" "recycle"
    }
    $expDt = Parse-QuarantineTimestamp $snap.expires_at
    if ($null -eq $expDt) {
        $createdDt = Parse-QuarantineTimestamp $snap.created_at
        if ($null -ne $createdDt) { $expDt = $createdDt.AddMinutes(30) }
    }
    if ($null -eq $expDt -or (Get-Date) -gt $expDt) {
        Exit-Err "SNAPSHOT_EXPIRED" "回收站快照已过期（超过 30 分钟），请重新运行 disk-clean recycle" "recycle"
    }

    $snapItems = @($snap.items)
    $snapById = @{}
    $snapByIndex = @{}
    foreach ($si in $snapItems) {
        if ($si -and $si.id) {
            $snapById[$si.id.ToLowerInvariant()] = $si
            $snapByIndex[[int]$si.index] = $si
        }
    }

    $keepIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if (-not $KeepNone) {
        foreach ($tok in $keepTokens) {
            if ($tok -match '^\d+$') {
                $idxNum = [int]$tok
                if (-not $snapByIndex.ContainsKey($idxNum)) {
                    Exit-Err "BAD_INPUT" ("快照中不存在序号: " + $tok) "recycle"
                }
                [void]$keepIds.Add($snapByIndex[$idxNum].id)
            } else {
                $keyLower = $tok.ToLowerInvariant()
                if (-not $snapById.ContainsKey($keyLower)) {
                    Exit-Err "BAD_INPUT" ("快照中不存在条目 ID: " + $tok) "recycle"
                }
                [void]$keepIds.Add($snapById[$keyLower].id)
            }
        }
    }

    $lock = Acquire-DiskCleanLock
    if ($null -eq $lock) {
        Exit-Err "LOCK_BUSY" "另一个 disk-clean 进程正在运行，请稍后再试" "recycle"
    }
    try {
        $currentItems = @(Get-RecycleBinItems)
        $executed     = New-Object System.Collections.Generic.List[object]
        $kept         = New-Object System.Collections.Generic.List[object]
        $newUntouched = New-Object System.Collections.Generic.List[object]
        $failed       = New-Object System.Collections.Generic.List[object]
        $freed        = 0L

        foreach ($cur in $currentItems) {
            $idLower = $cur.id.ToLowerInvariant()
            if (-not $snapById.ContainsKey($idLower)) {
                # 列出之后新出现的条目一律保留不动
                $newUntouched.Add($cur)
                continue
            }
            $snapMatch = $snapById[$idLower]
            if ($snapMatch.r_path -and (-not $snapMatch.r_path.Equals($cur.r_path, [System.StringComparison]::OrdinalIgnoreCase))) {
                $newUntouched.Add($cur)
                continue
            }
            if ($keepIds.Contains($cur.id)) {
                $kept.Add($cur)
                continue
            }

            $chkR = Test-SafeTarget -Path $cur.r_path -Action "recycle-item"
            $chkI = Test-SafeTarget -Path $cur.i_path -Action "recycle-item"
            if ((-not $chkR.ok) -or (-not $chkI.ok)) {
                $why = if (-not $chkR.ok) { $chkR.reason } else { $chkI.reason }
                $failed.Add([PSCustomObject]@{ id = $cur.id; origin = $cur.origin; r_path = $cur.r_path; error = ("安全保护拒绝: " + $why) })
                continue
            }

            try {
                $delR = [DiskCleanFast]::SafeDelete($cur.r_path)
                $delI = [DiskCleanFast]::SafeDelete($cur.i_path)
                if ($delR.Ok -and $delI.Ok) {
                    $freed += $cur.size_bytes
                    $executed.Add($cur)
                } else {
                    $errs = @($delR.Errors) + @($delI.Errors)
                    $failed.Add([PSCustomObject]@{ id = $cur.id; origin = $cur.origin; r_path = $cur.r_path; error = ($errs -join "; ") })
                }
            } catch {
                $failed.Add([PSCustomObject]@{ id = $cur.id; origin = $cur.origin; r_path = $cur.r_path; error = $_.Exception.Message })
            }
        }

        $data = [ordered]@{
            mode          = "execute"
            executed      = @($executed.ToArray())
            kept          = @($kept.ToArray())
            new_untouched = @($newUntouched.ToArray())
            failed        = @($failed.ToArray())
            freed_bytes   = $freed
        }
        if ($Json) {
            Write-JsonEnvelope -Command "recycle" -Ok ($failed.Count -eq 0) -Data $data
            if ($failed.Count -gt 0) { exit 1 }
            return
        }
        Write-Con ("回收站清理完成：已永久删除 " + $executed.Count + " 项 (" + (Format-Bytes $freed) + ")，已保留 " + $kept.Count + " 项，新增未处理 " + $newUntouched.Count + " 项，失败 " + $failed.Count + " 项")
        foreach ($x in $executed)     { Write-Con ("  [已删除] " + $x.id + "  " + $x.origin) }
        foreach ($x in $kept)         { Write-Con ("  [已保留] " + $x.id + "  " + $x.origin) }
        foreach ($x in $newUntouched) { Write-Con ("  [新增保留] " + $x.id + "  " + $x.origin) }
        foreach ($x in $failed)       { Write-Con ("  [失败] " + $x.id + "  " + $x.origin + " (" + $x.error + ")") }
        if ($failed.Count -gt 0) { exit 1 }
    } finally {
        Release-DiskCleanLock $lock
    }
}

function Invoke-SkillLink {
    param([string]$Dir)
    if (-not $Dir) { Exit-Err "BAD_INPUT" "用法: disk-clean skill-link <目录>" }
    $skillDir = Join-Path $Dir "disk-clean"
    if (-not (Test-Path -LiteralPath $skillDir)) { New-Item -ItemType Directory -Path $skillDir -Force | Out-Null }
    $self = $PSCommandPath
    Copy-Item -LiteralPath $self -Destination (Join-Path $skillDir "disk-clean.ps1") -Force
    $localSkill = Join-Path (Split-Path $self -Parent) "SKILL.md"
    if (Test-Path -LiteralPath $localSkill) {
        Copy-Item -LiteralPath $localSkill -Destination (Join-Path $skillDir "SKILL.md") -Force
    } else {
        @"
# disk-clean (PowerShell 磁盘清理)
调用前先跑 preview，清理必须带 -Confirm。支持 audit 自适应排查沉睡大应用（只读不删）。
"@ | Set-Content -LiteralPath (Join-Path $skillDir "SKILL.md") -Encoding UTF8
    }
    Write-Con ("已生成 skill 到: " + $skillDir)
}

function Show-Update {
    if ($Json) {
        Write-JsonEnvelope -Command "update" -Ok $true -Data ([ordered]@{ version = $script:Version })
        return
    }
    Write-Con ("disk-clean 当前版本 " + $script:Version)
    Write-Con "升级方式：拉取最新 disk-clean.ps1 覆盖安装目录，再运行 disk-clean setup。"
}

function Show-Help {
    Write-Con @"
disk-clean  —  简单 · 易用 · 高效 · 安全 的 Windows 磁盘清理

用法: disk-clean <action> [参数]

  channels [-Json]                        列出清理类别(渠道)
  preview [-Channel 名称] [-SavePlan] [-Json]
                                          只扫描出报告，永不删除（-Json/-SavePlan 生成 plan_id）
  apply [-Channel 名称] [-PlanId id] -Confirm [-Json]
                                          真正清理（必须 -Confirm）
  restore [序号|last] [-Json]             列出/恢复隔离区项目（last 恢复最近一批）
  recycle [-Keep <列表>|-KeepNone] [-Confirm] [-Json]
                                          先列出当前用户回收站，再按条目保留/清空
  status [-Json]                          隔离区与最近报告
  setup [-Json]                           生成配置 + 体检 + 安装报告
  doctor [-Json]                          体检
  audit [-MinSizeMB N] [-StaleDays 90] [-Json]
                                          沉睡应用自主排查清单（仅排查，不删除）
  add <渠道> / remove <渠道> [-Json]      启用/停用清理类别
  update [-Json]                          升级指引
  uninstall [-DryRun] [-All] [-Json]      卸载（-All 需 -Confirm）
  skill-link <目录>                       为另一个 AI 生成 skill

安全：preview/audit 只读；apply 必须 -Confirm；临时文件保留 24h；系统硬黑名单绝不触碰。
"@
}

# ------------------------------ 分发 ------------------------------
switch ($Action.ToLower()) {
    ""           { Show-Help; break }
    "help"       { Show-Help; break }
    "channels"   { Show-Channels; break }
    "preview"    { Invoke-Preview -Chan $Channel; break }
    "apply"      { Invoke-Apply -Chan $Channel; break }
    "restore"    { Invoke-Restore -Index $Target; break }
    "recycle"    { Invoke-Recycle; break }
    "status"     { Invoke-Status; break }
    "setup"      { Invoke-Setup; break }
    "doctor"     { Invoke-Doctor; break }
    "audit"      { Invoke-Audit -MinMB $MinSizeMB -Days $StaleDays; break }
    "add"        { Invoke-AddRemove -Name $Target -Add $true; break }
    "remove"     { Invoke-AddRemove -Name $Target -Add $false; break }
    "uninstall"  { Invoke-Uninstall; break }
    "skill-link" { Invoke-SkillLink -Dir $Target; break }
    "update"     { Show-Update; break }
    default      {
        if ($Json) { Exit-Err "UNKNOWN_ACTION" ("未知动作 '" + $Action + "'，运行 disk-clean 查看用法") }
        Write-Con ("未知动作 '" + $Action + "'，运行 disk-clean 查看用法")
        break
    }
}
