$ErrorActionPreference = 'Stop'
$VAR_NAME = 'PreviousBoot'
$CONFIG_NAME = 'refind-nextboot-aliases.json'
$NOTE_KEY = '_note'
$CONFIG_NOTE = '此文件由 NextBoot 工具自动生成：记录 rEFInd 自定义别名到启动项标题的映射。删除不影响 rEFInd 启动，但会丢失这些别名记录。'
$EFIVAR_GUID = '{36d08fa7-cf0b-42f5-8f14-68df73ed3740}'

# EFI 变量 API：只在 use_nvram true 时兜底尝试；失败不影响磁盘文件模式。
# 惰性编译：GUI 每次按钮操作都会新起一个 powershell.exe；若顶层无条件 Add-Type，
# 连最常用的 app-list（界面加载/刷新/捕获/删除）都要付出一次 C# 编译开销，拖慢界面。
# 改为首次真正读写 NVRAM 时才编译一次（进程内缓存），app-list 等纯磁盘命令不再编译。
$script:EFI_VAR_API_OK = $true
$script:EfiVarApiReady = $false
function Ensure-EfiVarApi {
    if ($script:EfiVarApiReady) { return $script:EFI_VAR_API_OK }
    $script:EfiVarApiReady = $true
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class RefindEfiVar {
    [StructLayout(LayoutKind.Sequential)]
    public struct LUID { public uint LowPart; public int HighPart; }
    [StructLayout(LayoutKind.Sequential)]
    public struct TOKEN_PRIVILEGES { public uint PrivilegeCount; public LUID Luid; public uint Attributes; }
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr hObject);
    [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern bool LookupPrivilegeValue(string lpSystemName, string lpName, out LUID lpLuid);
    [DllImport("advapi32.dll", SetLastError=true)]
    public static extern bool AdjustTokenPrivileges(IntPtr TokenHandle, bool DisableAllPrivileges, ref TOKEN_PRIVILEGES NewState, uint BufferLength, IntPtr PreviousState, IntPtr ReturnLength);
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern bool SetFirmwareEnvironmentVariableEx(string lpName, string lpGuid, byte[] pValue, uint nSize, uint dwAttributes);
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern uint GetFirmwareEnvironmentVariableEx(string lpName, string lpGuid, byte[] lpBuffer, uint nSize, out uint pdwAttributes);
    public static void EnablePrivilege() {
        IntPtr hToken;
        if (!OpenProcessToken(System.Diagnostics.Process.GetCurrentProcess().Handle, 0x0002 | 0x0008, out hToken)) return;
        LUID luid;
        if (LookupPrivilegeValue(null, "SeSystemEnvironmentPrivilege", out luid)) {
            TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES();
            tp.PrivilegeCount = 1;
            tp.Luid = luid;
            tp.Attributes = 0x00000002;
            AdjustTokenPrivileges(hToken, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
        }
        CloseHandle(hToken);
    }
    public static bool SetVar(string name, string guid, byte[] data, uint attrs) {
        EnablePrivilege();
        return SetFirmwareEnvironmentVariableEx(name, guid, data, (uint)data.Length, attrs);
    }
    public static byte[] GetVar(string name, string guid) {
        EnablePrivilege();
        byte[] buf = new byte[8192];
        uint attrs;
        uint n = GetFirmwareEnvironmentVariableEx(name, guid, buf, (uint)buf.Length, out attrs);
        if (n == 0) return null;
        byte[] result = new byte[n];
        Array.Copy(buf, result, n);
        return result;
    }
}
'@
    } catch {
        $script:EFI_VAR_API_OK = $false
    }
    return $script:EFI_VAR_API_OK
}

function Find-RefindDirs([string]$root) {
    $dirs = @()
    $seen = @{}
    foreach ($rel in @('EFI\refind', 'EFI\BOOT', 'efi\refind', 'efi\boot', 'EFI\Refind')) {
        $d = Join-Path $root $rel
        if (Test-Path -LiteralPath $d -PathType Container) {
            $key = $d.ToLower()
            if ($seen.ContainsKey($key)) { continue }
            $names = @(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToLower() })
            $hasConf = $names -contains 'refind.conf'
            $hasEfi = @($names | Where-Object { $_.StartsWith('refind') -and $_.EndsWith('.efi') }).Count -gt 0
            if ($hasConf -or $hasEfi) { $dirs += $d; $seen[$key] = $true }
        }
    }
    return $dirs
}

# 临时挂载的盘符登记在用户目录，仅用于异常退出（崩溃/强杀）后的兜底清理。
# 只清理这里登记过的路径，绝不碰用户自己挂载的盘符。
$MOUNT_STATE_FILE = Join-Path $env:LOCALAPPDATA 'refind-nextboot\mount-state.json'
# rEFInd 安装位置缓存：只记磁盘号 + 分区号（盘符是每次临时分配，不能记）。
# GUI 每次点击都新起 powershell；若不缓存，每次都 Get-Partition 全盘扫描并把
# 每个 ESP 挨个挂盘符/卸载，多盘机器上非常慢。命中缓存后只精确加载这几个分区。
$REFIND_LOC_FILE = Join-Path $env:LOCALAPPDATA 'refind-nextboot\refind-location.json'
$script:EspState = $null
$script:UnmountFailures = 0

function Load-RefindLocation {
    $out = @()
    if (-not $REFIND_LOC_FILE) { return $out }
    if (-not (Test-Path -LiteralPath $REFIND_LOC_FILE -PathType Leaf)) { return $out }
    try {
        $obj = Get-Content -LiteralPath $REFIND_LOC_FILE -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($it in @($obj)) {
            if ($null -eq $it.Disk -or $null -eq $it.Partition) { continue }
            $out += [pscustomobject]@{ Disk = [int]$it.Disk; Partition = [int]$it.Partition }
        }
    } catch { }
    return $out
}

function Save-RefindLocation($locs) {
    if (-not $REFIND_LOC_FILE) { return }
    $dir = Split-Path -Parent $REFIND_LOC_FILE
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (@($locs).Count -eq 0) { $json = '[]' } else { $json = @($locs) | ConvertTo-Json -Depth 3 -Compress }
    $enc = New-Object System.Text.UTF8Encoding -ArgumentList $false
    [System.IO.File]::WriteAllText($REFIND_LOC_FILE, $json, $enc)
}

function Load-MountState {
    $list = New-Object System.Collections.ArrayList
    if (-not $MOUNT_STATE_FILE) { return ,$list }
    if (-not (Test-Path -LiteralPath $MOUNT_STATE_FILE -PathType Leaf)) { return ,$list }
    try {
        $obj = Get-Content -LiteralPath $MOUNT_STATE_FILE -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($it in @($obj)) { [void]$list.Add($it) }
    } catch { }
    # 用一元逗号阻止 PowerShell 把 ArrayList 展开成管道元素（空列表会变成 $null）
    return ,$list
}

function Save-MountState($list) {
    if (-not $MOUNT_STATE_FILE) { return }
    $dir = Split-Path -Parent $MOUNT_STATE_FILE
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (@($list).Count -eq 0) { $json = '[]' } else { $json = @($list) | ConvertTo-Json -Depth 3 -Compress }
    $enc = New-Object System.Text.UTF8Encoding -ArgumentList $false
    [System.IO.File]::WriteAllText($MOUNT_STATE_FILE, $json, $enc)
}

function Register-TempPath([int]$disk, [int]$part, [string]$path) {
    $list = Load-MountState
    foreach ($it in @($list)) {
        if ([string]$it.Path -eq $path) { return }
    }
    [void]$list.Add([pscustomobject]@{ Disk = $disk; Part = $part; Path = $path; Pid = $PID; At = (Get-Date).ToString('o') })
    Save-MountState $list
}

function Unregister-TempPath([string]$path) {
    $list = Load-MountState
    $keep = New-Object System.Collections.ArrayList
    foreach ($it in @($list)) {
        if ([string]$it.Path -ne $path) { [void]$keep.Add($it) }
    }
    Save-MountState $keep
}

function Remove-TempPaths($removals) {
    foreach ($r in @($removals)) {
        $removed = $true
        try {
            Remove-PartitionAccessPath -DiskNumber $r.Disk -PartitionNumber $r.Part -AccessPath $r.Path -ErrorAction Stop
        } catch {
            $removed = $false
            $script:UnmountFailures++
        }
        if ($removed) { try { Unregister-TempPath ([string]$r.Path) } catch { } }
    }
}

function Remove-CurrentEspState {
    if ($null -ne $script:EspState) {
        Remove-TempPaths $script:EspState.Removals
        $script:EspState = $null
    }
}

function Clear-StaleMounts {
    # 只清理登记过、且创建它的进程已退出的盘符（上次崩溃/强杀遗留）
    $list = Load-MountState
    $stale = New-Object System.Collections.ArrayList
    foreach ($it in @($list)) {
        $alive = $false
        if ($it.Pid) {
            try {
                if (Get-Process -Id ([int]$it.Pid) -ErrorAction SilentlyContinue) { $alive = $true }
            } catch { }
        }
        if (-not $alive) { [void]$stale.Add($it) }
    }
    Remove-TempPaths $stale
}

# 把单个分区解析成 rEFInd entry：挂载（若无盘符）→ 扫 EFI\refind → 命中则保留盘符。
# $removals 只在确实挂了临时盘符且最终命中 rEFInd 时才记录（供退出时卸载）。
# 返回 $null 表示该分区没有 rEFInd；$added 未命中时这里就撤掉，绝不留给无关分区。
function Resolve-RefindEntry($p, $removals) {
    $paths = @()
    $added = $null
    if ($p.AccessPaths) { $paths = @($p.AccessPaths | Where-Object { $_ -match '^[A-Za-z]:\\' }) }
    if ($paths.Count -eq 0) {
        foreach ($letter in @('S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z')) {
            $ap = "${letter}:\"
            if (Test-Path -LiteralPath $ap) { continue }
            try {
                Add-PartitionAccessPath -DiskNumber $p.DiskNumber -PartitionNumber $p.PartitionNumber -AccessPath $ap -ErrorAction Stop
                $paths = @($ap)
                $added = [pscustomobject]@{ Disk = $p.DiskNumber; Part = $p.PartitionNumber; Path = $ap }
                Register-TempPath $p.DiskNumber $p.PartitionNumber $ap
                [void]$removals.Add($added)
                break
            } catch { }
        }
    }
    if ($paths.Count -eq 0) { return $null }
    $foundDirs = @()
    $foundRoot = $null
    foreach ($path in $paths) {
        $root = $path
        if (-not $root.EndsWith('\')) { $root += '\' }
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $dirs = @(Find-RefindDirs $root)
        if ($dirs.Count -gt 0) { $foundDirs = $dirs; $foundRoot = $root; break }
    }
    if ($foundDirs.Count -gt 0) {
        return [pscustomobject]@{ Disk = $p.DiskNumber; Partition = $p.PartitionNumber; Root = $foundRoot; Dirs = $foundDirs }
    }
    if ($null -ne $added) {
        # 非 rEFInd 分区：扫描完立即卸载，不让无关磁盘保持挂载
        Remove-TempPaths @($added)
        [void]$removals.Remove($added)
    }
    return $null
}

function Get-EspState {
    $entries = @()
    $removals = New-Object System.Collections.ArrayList

    # 快路径：按缓存的 磁盘号+分区号 精确加载，只碰 rEFInd 所在的 ESP。
    $cached = @(Load-RefindLocation)
    foreach ($loc in $cached) {
        $p = $null
        try { $p = Get-Partition -DiskNumber $loc.Disk -PartitionNumber $loc.Partition -ErrorAction Stop } catch { }
        if ($null -eq $p) { continue }
        $e = Resolve-RefindEntry $p $removals
        if ($null -ne $e) { $entries += $e }
    }
    if ($entries.Count -gt 0) {
        $state = @{ Entries = $entries; Removals = @($removals) }
        $script:EspState = $state
        return $state
    }

    # 回退：无缓存或缓存失效（换盘/重装/首次运行），才全盘扫描并刷新缓存。
    $removals = New-Object System.Collections.ArrayList
    $esps = @(Get-Partition -ErrorAction SilentlyContinue | Where-Object { $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' })
    foreach ($p in $esps) {
        $e = Resolve-RefindEntry $p $removals
        if ($null -ne $e) { $entries += $e }
    }
    if ($entries.Count -gt 0) {
        Save-RefindLocation @($entries | ForEach-Object { [pscustomobject]@{ Disk = $_.Disk; Partition = $_.Partition } })
    }
    $state = @{ Entries = $entries; Removals = @($removals) }
    $script:EspState = $state
    return $state
}

function Read-Previous($entry) {
    # rEFInd 官方 use_nvram false 时只从 EFI/refind/vars/ 读写 PreviousBoot；
    # 根目录 refind-vars/ 是早期遗留的冗余副本，不再读写。
    foreach ($d in $entry.Dirs) {
        $p = Join-Path (Join-Path $d 'vars') $VAR_NAME
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            $b = [System.IO.File]::ReadAllBytes($p)
            return @(([System.Text.Encoding]::Unicode.GetString($b)).TrimEnd([char]0), $p)
        }
    }
    return @($null, $null)
}

function Write-Previous($entry, [string]$value) {
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($value) + [byte[]](0, 0)
    $written = @()
    foreach ($d in $entry.Dirs) {
        $vdir = Join-Path $d 'vars'
        if (-not (Test-Path -LiteralPath $vdir)) { New-Item -ItemType Directory -Path $vdir -Force | Out-Null }
        $p = Join-Path $vdir $VAR_NAME
        [System.IO.File]::WriteAllBytes($p, $bytes)
        $written += $p
    }
    return $written
}

function Get-ConfigLines($entry) {
    # 用显式栈 + 局部集合展开 include，避开 $Matches / $script: 作用域 / 嵌套函数递归的坑
    $result = New-Object System.Collections.ArrayList
    if ($entry.Dirs.Count -eq 0) { return @() }
    $main = Join-Path $entry.Dirs[0] 'refind.conf'
    if (-not (Test-Path -LiteralPath $main -PathType Leaf)) { return @() }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $stack = New-Object System.Collections.Stack
    $stack.Push([pscustomobject]@{ Path = $main; Allow = $true })
    while ($stack.Count -gt 0) {
        $frame = $stack.Pop()
        $path = [string]$frame.Path
        $allow = [bool]$frame.Allow
        $real = [System.IO.Path]::GetFullPath($path)
        if ($seen.Contains($real)) { continue }
        [void]$seen.Add($real)
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $base = Split-Path -Parent $path
        $lines = @(Get-Content -LiteralPath $path -Encoding UTF8 -ErrorAction SilentlyContinue)
        foreach ($line in $lines) {
            $m = [regex]::Match($line, '^\s*include\s+(\S+)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($allow -and $m.Success) {
                $inc = $m.Groups[1].Value.Trim().Trim([char]34, [char]39).Replace('\', '/')
                $incPath = if ([System.IO.Path]::IsPathRooted($inc)) { $inc } else { Join-Path $base $inc }
                $stack.Push([pscustomobject]@{ Path = $incPath; Allow = $false })
            } else {
                [void]$result.Add([pscustomobject]@{ File = $path; Line = $line })
            }
        }
    }
    return @($result)
}

function Get-ActiveUseNvram($entry) {
    $src = $null; $line = $null; $value = $null
    foreach ($item in (Get-ConfigLines $entry)) {
        if ($item.Line -match '^\s*use_nvram\s+(\S+)') {
            $src = $item.File; $line = $item.Line
            $value = ($Matches[1].ToLower() -in @('true', 'on', '1'))
        }
    }
    if ($null -eq $src) { return [pscustomobject]@{ File = $null; Line = $null; Value = $true } }
    return [pscustomobject]@{ File = $src; Line = $line; Value = $value }
}

function Detect-UseNvram($entry) { return (Get-ActiveUseNvram $entry).Value }

function Load-Targets($entry) {
    $cfg = @{}
    if ($entry.Dirs.Count -eq 0) { return $cfg }
    $p = Join-Path $entry.Dirs[0] $CONFIG_NAME
    if (Test-Path -LiteralPath $p -PathType Leaf) {
        try {
            $obj = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in $obj.PSObject.Properties) {
                if ($prop.Name -eq $NOTE_KEY) { continue }   # 说明键不是别名
                $cfg[$prop.Name] = [string]$prop.Value
            }
        } catch { }
    }
    return $cfg
}

function Save-Targets($entry, $cfg) {
    if ($entry.Dirs.Count -eq 0) { return $null }
    $p = Join-Path $entry.Dirs[0] $CONFIG_NAME
    if ($cfg.Count -eq 0) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { Remove-Item -LiteralPath $p -Force }
        return $null
    }
    $out = [ordered]@{ $NOTE_KEY = $CONFIG_NOTE }
    foreach ($k in $cfg.Keys) { $out[$k] = $cfg[$k] }
    $json = $out | ConvertTo-Json -Depth 3
    $enc = New-Object System.Text.UTF8Encoding -ArgumentList $false
    [System.IO.File]::WriteAllText($p, $json, $enc)
    return $p
}

function Enable-DiskVars($entry) {
    $changed = @()
    $active = Get-ActiveUseNvram $entry
    $targets = @()
    if ($active.File) { $targets += $active.File }
    elseif ($entry.Dirs.Count -gt 0) { $targets += (Join-Path $entry.Dirs[0] 'refind.conf') }
    foreach ($f in $targets) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
        $bak = "$f.bak"
        if (-not (Test-Path -LiteralPath $bak)) { Copy-Item -LiteralPath $f -Destination $bak -Force }
        $lines = @(Get-Content -LiteralPath $f)
        $out = @(); $done = $false
        foreach ($line in $lines) {
            if ($line -match '^\s*use_nvram\s+') { $out += 'use_nvram false'; $done = $true }
            else { $out += $line }
        }
        if (-not $done) { $out = @('use_nvram false') + $out }
        $enc = New-Object System.Text.UTF8Encoding -ArgumentList $false
        [System.IO.File]::WriteAllLines($f, $out, $enc)
        $changed += "$f (备份 $bak)"
    }
    return $changed
}

function Set-NvramPrevious([string]$value) {
    if (-not (Ensure-EfiVarApi)) { return $false }
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($value) + [byte[]](0, 0)
    return [RefindEfiVar]::SetVar('PreviousBoot', $EFIVAR_GUID, $bytes, 0x7)
}

function Get-NvramPrevious {
    if (-not (Ensure-EfiVarApi)) { return $null }
    $bytes = [RefindEfiVar]::GetVar('PreviousBoot', $EFIVAR_GUID)
    if ($null -eq $bytes) { return $null }
    return ([System.Text.Encoding]::Unicode.GetString($bytes)).TrimEnd([char]0)
}

function Get-CurrentValue($entry) {
    $c = Read-Previous $entry
    if (-not $c[0]) { return '' }
    return (($c[0] -split "`0", 2)[0]).Trim()
}

$script:VolLabelCache = @{}
$REFIND_IGNORE_PART_NAMES = @('microsoft basic data', 'linux filesystem', 'apple hfs/hfs+')
$FAKE_VOLUME_NAMES = @('', 'no name', 'untitled', 'unnamed', 'new volume')
# GPT 分区类型 GUID → 分区名。rEFInd GetVolumeName() 在无卷标时回退到分区名。
# 键统一为去花括号的大写形式，比较前对 GptType 做同样归一化。
$script:GptTypeNames = @{
    'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' = 'EFI System Partition'
    'E3C9E316-0B5C-4DB8-817D-F92DF00215AE' = 'Microsoft Reserved Partition'
}

function Test-Guid([string]$s) {
    if (-not $s) { return $false }
    $v = $s.Trim().Trim('{', '}')
    return [regex]::IsMatch($v, '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$')
}

# ---- 裸读物理磁盘：绕开 Windows 卷管理拿 FAT 卷标 ----
# 场景：menuentry 的 volume 写 GPT 分区 GUID，但该分区在 Windows 下没有盘符
# （例如 macOS 盘的 ESP F10D2B32），Get-Partition/Get-Volume 都拿不到卷标。
# rEFInd 自己是从 FAT 引导扇区读卷标的，这里读同一处，保证注入标题与 rEFInd 一致。
# 惰性编译 P/Invoke，避免 app-list 等纯磁盘命令付出 C# 编译开销（GUI 卡顿教训）。
$script:RAW_DISK_API_OK = $true
$script:RawDiskApiReady = $false
function Ensure-RawDiskApi {
    if ($script:RawDiskApiReady) { return $script:RAW_DISK_API_OK }
    $script:RawDiskApiReady = $true
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class RefindRawDisk {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern IntPtr CreateFile(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool ReadFile(IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToRead,
        out uint lpNumberOfBytesRead, IntPtr lpOverlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool SetFilePointerEx(IntPtr hFile, long liDistanceToMove,
        out long lpNewFilePointer, uint dwMoveMethod);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool CloseHandle(IntPtr hObject);
    public const uint GENERIC_READ = 0x80000000;
    public const uint FILE_SHARE_READ = 0x00000001;
    public const uint FILE_SHARE_WRITE = 0x00000002;
    public const uint FILE_SHARE_DELETE = 0x00000004;
    public const uint OPEN_EXISTING = 3;
    public const long FILE_BEGIN = 0;
    public static byte[] ReadAt(string device, long offset, uint count) {
        // FILE_SHARE_DELETE improves open success when diskmgmt/AV holds the volume.
        IntPtr h = CreateFile(device, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
        if (h == new IntPtr(-1) || h == IntPtr.Zero) return null;
        try {
            long np;
            if (!SetFilePointerEx(h, offset, out np, FILE_BEGIN)) return null;
            byte[] buf = new byte[count];
            uint got;
            if (!ReadFile(h, buf, count, out got, IntPtr.Zero)) return null;
            // Accept any full read; do not require exact byte count.
            if (got < count) return null;
            return buf;
        } finally { CloseHandle(h); }
    }
}
'@
    } catch {
        $script:RAW_DISK_API_OK = $false
    }
    return $script:RAW_DISK_API_OK
}

# GUID 标准字符串 → GPT 分区表 on-disk 16 字节（前3组小端，后8字节原序）。纯函数可单测。
function Invoke-RawDiskRead([string]$device, [long]$offset, [uint32]$count) {
    # 单独一层，便于逻辑测试用构造字节 mock；真实运行时调用 P/Invoke。
    $r = [RefindRawDisk]::ReadAt($device, $offset, $count)
    if ($null -eq $r) { return $null }
    return ,$r
}

function Convert-GuidToGptBytes([string]$guid) {
    $h = $guid.Trim().Trim('{', '}').Replace('-', '').ToUpper()
    if ($h.Length -ne 32) { return $null }
    $b = New-Object byte[] 16
    for ($i = 0; $i -lt 16; $i++) { $b[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }
    $out = New-Object byte[] 16
    $out[0] = $b[3]; $out[1] = $b[2]; $out[2] = $b[1]; $out[3] = $b[0]
    $out[4] = $b[5]; $out[5] = $b[4]
    $out[6] = $b[7]; $out[7] = $b[6]
    for ($i = 8; $i -lt 16; $i++) { $out[$i] = $b[$i] }
    return ,$out
}

function Test-BytesEqual([byte[]]$a, [byte[]]$b) {
    if ($null -eq $a -or $null -eq $b -or $a.Length -ne $b.Length) { return $false }
    for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
    return $true
}

# 从 128 字节 GPT 分区条目解析：0x00 类型GUID、0x10 唯一GUID、0x20 起始LBA(小端)。
function Get-GptEntryGuidBytes([byte[]]$entry) {
    if ($null -eq $entry -or $entry.Length -lt 0x20) { return $null }
    $b = New-Object byte[] 16
    [Array]::Copy($entry, 0x10, $b, 0, 16)
    return ,$b
}
function Get-GptEntryTypeBytes([byte[]]$entry) {
    if ($null -eq $entry -or $entry.Length -lt 0x10) { return $null }
    $b = New-Object byte[] 16
    [Array]::Copy($entry, 0, $b, 0, 16)
    return ,$b
}
function Get-GptEntryStartLba([byte[]]$entry) {
    if ($null -eq $entry -or $entry.Length -lt 0x28) { return -1 }
    return [BitConverter]::ToUInt64($entry, 0x20)
}

# FAT12/16/32 引导扇区：偏移 0x2B 起 11 字节卷标；校验 0x36/0x52 的 FAT 签名。纯函数可单测。
function Get-FatLabelFromBpb([byte[]]$bpb) {
    if ($null -eq $bpb -or $bpb.Length -lt 0x5A) { return '' }
    $tag36 = [System.Text.Encoding]::ASCII.GetString($bpb, 0x36, 8).TrimEnd([char]0, [char]0x20)
    $tag52 = [System.Text.Encoding]::ASCII.GetString($bpb, 0x52, 8).TrimEnd([char]0, [char]0x20)
    if ($tag36 -notmatch '^FAT1[26]' -and $tag52 -notmatch '^FAT32') { return '' }
    $raw = [System.Text.Encoding]::ASCII.GetString($bpb, 0x2B, 11)
    $label = $raw.TrimEnd([char]0x20).TrimEnd([char]0)
    if (-not $label -or $label -eq 'NO NAME') { return '' }
    return $label
}

# ext2/3/4 superblock：分区 +1024 处，s_magic@0x38=0xEF53，s_volume_name@0x78 共16字节。
# Bazzite xbootldr(类型 BC13C2FF) 是 ext4、Windows 不认文件系统，卷标只在 superblock 里，
# rEFInd 正是从这里读到 "bazzite_xboot"。纯函数可单测。
function Get-ExtLabelFromSuperblock([byte[]]$sb) {
    if ($null -eq $sb -or $sb.Length -lt 0x88) { return '' }
    $magic = [BitConverter]::ToUInt16($sb, 0x38)
    if ($magic -ne 0xEF53) { return '' }
    $raw = New-Object byte[] 16
    [Array]::Copy($sb, 0x78, $raw, 0, 16)
    $name = ''
    for ($i = 0; $i -lt 16; $i++) {
        $c = $raw[$i]
        if ($c -eq 0) { break }
        if ($c -lt 0x20 -or $c -gt 0x7E) { return '' }  # 非可打印 ASCII -> 无效
        $name += [char]$c
    }
    return $name.Trim()
}

function Get-RawFatLabel([string]$guid) {
    # 遍历物理磁盘，从 GPT 找到 GUID 对应分区，先读 FAT 引导扇区卷标；
    # 非 FAT（如 ext4 xbootldr）再读 +1024 的 ext superblock 卷标。
    # 找不到返回空串，由调用方继续原有回退，不改变既有行为。
    if (-not (Test-Guid $guid)) { return '' }
    $target = Convert-GuidToGptBytes $guid
    if ($null -eq $target) { return '' }
    if (-not (Ensure-RawDiskApi)) { return '' }
    $espType = Convert-GuidToGptBytes 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'
    for ($d = 0; $d -lt 16; $d++) {
        $dev = "\\.\PhysicalDrive$d"
        try {
            # LBA1 = GPT 头。必须读整扇区 512：物理盘驱动常按扇区粒度返回，
            # 只读 92 字节会被 got(512) != count(92) 判失败（v0.3.1 真机根因）。
            # 需要的字段 0x48/0x50/0x54 都在前 92 字节内，读满 512 后按同样偏移解析即可。
            $gpt = Invoke-RawDiskRead $dev 512 512
            if ($null -eq $gpt -or $gpt.Length -lt 92) { continue }
            $sig = [System.Text.Encoding]::ASCII.GetString($gpt, 0, 8)
            if ($sig -ne 'EFI PART') { continue }
            $ptLba = [BitConverter]::ToUInt64($gpt, 0x48)
            $entrySize = [BitConverter]::ToUInt32($gpt, 0x54)
            if ($entrySize -lt 128 -or $entrySize -gt 4096) { $entrySize = 128 }
            $entryCount = [BitConverter]::ToUInt32($gpt, 0x50)
            if ($entryCount -lt 1 -or $entryCount -gt 4096) { $entryCount = 128 }
            $ptBytes = [uint32]($entrySize * $entryCount)
            $table = Invoke-RawDiskRead $dev ([long]($ptLba * 512)) $ptBytes
            if ($null -eq $table) { continue }
            for ($off = 0; ($off + $entrySize) -le $table.Length; $off += $entrySize) {
                $entry = New-Object byte[] ([int]$entrySize)
                [Array]::Copy($table, $off, $entry, 0, [int]$entrySize)
                if (-not (Test-BytesEqual (Get-GptEntryGuidBytes $entry) $target)) { continue }
                $startLba = Get-GptEntryStartLba $entry
                if ($startLba -lt 0) { continue }
                $bpb = Invoke-RawDiskRead $dev ([long]($startLba * 512)) 512
                if ($null -eq $bpb) { continue }
                $label = Get-FatLabelFromBpb $bpb
                if ($label) { return $label }
                # 非 FAT：读 ext2/3/4 superblock（+1024）卷标，如 bazzite xbootldr 的 bazzite_xboot。
                $sb = Invoke-RawDiskRead $dev ([long]($startLba * 512 + 1024)) 1024
                if ($null -ne $sb) {
                    $extLabel = Get-ExtLabelFromSuperblock $sb
                    if ($extLabel) { return $extLabel }
                }
                # 分区存在但无 FAT/ext 卷标：若是 ESP，rEFInd 回退到分区名 EFI System Partition
                if (Test-BytesEqual (Get-GptEntryTypeBytes $entry) $espType) { return 'EFI System Partition' }
                return ''
            }
        } catch { continue }
    }
    return ''
}

# 主路径：用 Get-Partition 已经定位到的分区 DiskNumber/Offset 直接裸读文件系统卷标。
# 诊断实证 Get-Partition 能找到 xbootldr 分区（DiskNumber=2, PartitionNumber=3），
# 直接用它的 Offset 读 superblock，绕开"遍历物理盘解析 GPT 表找 GUID"这段在真机失败的逻辑。
# 读 FAT 整扇区(512) + ext superblock(+1024, 2 扇区)，均按扇区对齐。
function Get-RawFsLabelByOffset([string]$guid, $part) {
    if ($null -eq $part -or -not (Test-Guid $guid)) { return '' }
    if (-not (Ensure-RawDiskApi)) { return '' }
    $disk = $part.DiskNumber
    $offset = $part.Offset
    if ($null -eq $disk -or $null -eq $offset) { return '' }
    $dev = "\\.\PhysicalDrive$disk"
    try {
        $bpb = Invoke-RawDiskRead $dev ([long]$offset) 512
        if ($null -ne $bpb) {
            $label = Get-FatLabelFromBpb $bpb
            if ($label) { return $label }
        }
        $sb = Invoke-RawDiskRead $dev ([long]($offset + 1024)) 1024
        if ($null -ne $sb) {
            $extLabel = Get-ExtLabelFromSuperblock $sb
            if ($extLabel) { return $extLabel }
        }
    } catch { }
    return ''
}

function Resolve-VolumeLabel([string]$v) {
    # 把 menuentry 的 volume 行转成 rEFInd 标题里 from 后面显示的卷名。
    # volume 写 GUID 时（rEFInd 文档的 partition GUID），按 rEFInd GetVolumeName()
    # 的顺序回退：卷标 → 分区名 → "<类型> volume"；绝不把 GUID 原文写进 from。
    $s = if ($null -eq $v) { '' } else { $v.Trim() }
    if ($s.Length -ge 2 -and (($s.StartsWith('"') -and $s.EndsWith('"')) -or ($s.StartsWith("'") -and $s.EndsWith("'")))) {
        $s = $s.Substring(1, $s.Length - 2).Trim()
    }
    if (-not $s) { return '' }
    if (-not (Test-Guid $s)) { return $s }
    $key = $s.Trim('{', '}').ToUpper()
    if ($script:VolLabelCache.ContainsKey($key)) { return $script:VolLabelCache[$key] }
    $label = ''
    try {
        # 1) GPT 分区 GUID（PARTUUID）。Get-Partition.Guid 可能带或不带花括号，
        #    统一去掉花括号再比较，否则真机上手写 GUID 会匹配不上。
        $parts = @(Get-Partition -ErrorAction Stop)
        $part = $parts | Where-Object {
            $_.Guid -and (([string]$_.Guid).Trim('{', '}').ToUpper()) -eq $key
        } | Select-Object -First 1
        # 2) 卷 GUID：Windows 的 Get-Volume.UniqueId 形如 \\?\Volume{GUID}。
        #    有些机器/配置里这是唯一能对上的标识，作为第二路匹配。
        $volByGuid = $null
        if ($null -eq $part) {
            foreach ($vv in @(Get-Volume -ErrorAction SilentlyContinue)) {
                $uid = ([string]$vv.UniqueId).ToUpper()
                if ($uid.Contains('{' + $key + '}') -or $uid.Trim('{', '}') -eq $key) {
                    $volByGuid = $vv
                    break
                }
            }
        }
        $vol = $null
        if ($null -ne $part) {
            $vol = Get-Volume -Partition $part -ErrorAction SilentlyContinue
        } elseif ($null -ne $volByGuid) {
            $vol = $volByGuid
        }
        # rEFInd 回退顺序：文件系统卷标 → GPT 分区名 → "<类型> volume"。
        $name = if ($null -ne $vol) { [string]$vol.FileSystemLabel } else { '' }
        if ($name -and $FAKE_VOLUME_NAMES -notcontains $name.ToLower()) { $label = $name }
        if (-not $label -and $null -ne $part) {
            $ptype = ([string]$part.GptType).Trim('{', '}').ToUpper()
            if ($script:GptTypeNames.ContainsKey($ptype)) { $label = $script:GptTypeNames[$ptype] }
        }
        if (-not $label -and $null -ne $vol -and $vol.FileSystem) {
            $label = [string]$vol.FileSystem + ' volume'
        }
        # 最后兜底：常规卷管理拿不到（分区在 Windows 下无盘符/脱机，例如 macOS 盘的 ESP、
        # bazzite 的 ext4 xbootldr）。优先用已定位分区的 Offset 直接读（快且稳，绕开 GPT 解析）；
        # 没定位到分区时再回退到遍历全盘 GPT。与 rEFInd 显示同源。
        if (-not $label) {
            $label = Get-RawFsLabelByOffset $s $part
            if (-not $label) { $label = Get-RawFatLabel $s }
        }
    } catch { $label = '' }
    $script:VolLabelCache[$key] = $label
    return $label
}

function New-InjectedTitle([string]$title, [string]$vol) {
    $t = 'Boot ' + $title
    if ($vol) { $t += ' from ' + $vol }
    return $t
}

function Test-SubMatch([string]$cur, [string]$value) {
    # rEFInd StriSubCmp(PreviousBoot, Title)：cur 是子串，value 是母串。
    if (-not $cur -or -not $value) { return $false }
    $a = $cur.Trim().ToLower()
    $b = $value.Trim().ToLower()
    return $b.Contains($a)
}

function Test-TitleConfigured([string]$cur, $entry) {
    foreach ($v in @(Get-MenuEntries $entry | Where-Object { $_.Source -eq 'list' } | ForEach-Object { $_.Value })) {
        if (Test-SubMatch $cur $v) { return $true }
    }
    return $false
}

function Get-BraceDelta([string]$line) {
    # 统计一行里未被注释/引号包裹的 { } 净差，用于跟踪 menuentry 块深度
    $delta = 0
    $quote = [char]0
    for ($i = 0; $i -lt $line.Length; $i++) {
        $c = $line[$i]
        if ($quote -ne [char]0) {
            if ($c -eq $quote) { $quote = [char]0 }
            continue
        }
        if ($c -eq [char]34 -or $c -eq [char]39) { $quote = $c }
        elseif ($c -eq [char]35) { break }          # # 注释
        elseif ($c -eq [char]123) { $delta++ }       # {
        elseif ($c -eq [char]125) { $delta-- }       # }
    }
    return $delta
}

function Get-MenuEntries($entry) {
    # 按 rEFInd 真实显示顺序解析 menuentry。
    # 与 rEFInd 行为一致：只按 disabled 过滤（写了 disabled 的项一律无视），
    # 不按标题名做去重。同名项按"完整注入标题"（标题 + 反查后的卷名）处理：
    # - 完整标题完全相同 → 只留排在最前的那个（rEFInd 遇相同标题只认前一个）；
    # - 同名但卷不同 → 都保留，显示名加 " (卷名)" 区分；
    # - 同名且其中一个 disabled → 禁用项被丢弃，剩下的按单项显示，不加卷名标注。
    # 用大括号深度跟踪块边界：submenuentry 里的 } 不会提前关闭主块，
    # 因此写在 submenuentry 之后的 disabled 也能被正确识别。
    $parsed = New-Object System.Collections.ArrayList   # 每项 @{ Title; Vol; Disabled }
    $current = $null
    $depth = 0
    foreach ($item in (Get-ConfigLines $entry)) {
        $line = $item.Line
        if ($line -match '^\s*menuentry\s+["'']([^"'']+)["'']') {
            $title = $Matches[1]
            $current = @{ Title = $title; Vol = ''; Disabled = $false }
            [void]$parsed.Add($current)
            $depth = Get-BraceDelta $line
            $after = $line.Substring($line.IndexOf($title) + $title.Length)
            if ($after -match '\bdisabled\b') { $current.Disabled = $true }
            continue
        }
        if ($null -ne $current) {
            # 只有主块级(depth==1)的 disabled 才禁用整个 menuentry；
            # submenuentry 内的 disabled 只禁用子项，不影响主项。
            if ($depth -eq 1 -and $line -match '^\s*disabled\b') { $current.Disabled = $true }
            # 主块级的 volume 行决定 rEFInd 拼标题时 'from' 后面的卷名。
            # 没写 volume 就不写 from；写了 GUID 则反查分区名，不写 GUID 原文。
            if ($depth -eq 1 -and -not $current.Disabled -and $line -match '^\s*volume\s+(.+?)\s*$') {
                $vm = $Matches[1].Trim()
                if ($vm.Length -ge 2 -and (($vm.StartsWith('"') -and $vm.EndsWith('"')) -or ($vm.StartsWith("'") -and $vm.EndsWith("'")))) {
                    $vm = $vm.Substring(1, $vm.Length - 2)
                }
                $current.Vol = Resolve-VolumeLabel $vm
            }
            $depth += (Get-BraceDelta $line)
            if ($depth -le 0) { $current = $null; $depth = 0 }
        }
    }

    # 1) 只丢弃 disabled 项——全程不按标题名判断，杜绝"禁用项连坐同名正常项"。
    $enabled = @($parsed | Where-Object { -not $_.Disabled })

    # 2) 按完整注入标题去重（小写比较）：完全相同只留最前一个。
    #    卷名已由 Resolve-VolumeLabel 反查，GUID 与直接写的同名卷在这里归一。
    $seenFull = New-Object 'System.Collections.Generic.HashSet[string]'
    $kept = New-Object System.Collections.ArrayList
    foreach ($p in $enabled) {
        $key = (New-InjectedTitle $p.Title $p.Vol).ToLower()
        if ($seenFull.Contains($key)) { continue }
        [void]$seenFull.Add($key)
        [void]$kept.Add($p)
    }

    # 3) 同名（裸标题相同）且多项均启用 → 显示名加 " (卷名)" 区分；单项不加。
    #    没写 volume 的那项保持裸标题，与有卷项自然区分。
    $nameCount = @{}
    foreach ($p in $kept) {
        $k = $p.Title.ToLower()
        if ($nameCount.ContainsKey($k)) { $nameCount[$k] = $nameCount[$k] + 1 } else { $nameCount[$k] = 1 }
    }

    # 4) 并入捕获记录：自定义项 value 已是完整标题串，按完整标题去重。
    #    已有同名配置项（完整标题相同）时不再追加，避免重复显示同一启动项。
    $cfg = Load-Targets $entry
    $customs = New-Object System.Collections.ArrayList
    foreach ($k in $cfg.Keys) {
        $v = (($cfg[$k] -split "`0", 2)[0]).Trim()
        if (-not $v) { continue }
        $key = $v.ToLower()
        if ($seenFull.Contains($key)) { continue }
        [void]$seenFull.Add($key)
        [void]$customs.Add(@{ Alias = [string]$k; Value = $v })
    }

    $cur = Get-CurrentValue $entry
    $items = New-Object System.Collections.ArrayList
    foreach ($p in $kept) {
        $label = $p.Title
        if ($nameCount[$p.Title.ToLower()] -gt 1 -and $p.Vol) {
            $label = $p.Title + ' (' + $p.Vol + ')'
        }
        $item = [pscustomobject]@{ Value = (New-InjectedTitle $p.Title $p.Vol); Label = $label; IsCurrent = $false; Source = 'list' }
        [void]$items.Add($item)
    }
    foreach ($c in $customs) {
        $item = [pscustomobject]@{ Value = $c.Value; Label = $c.Alias; IsCurrent = $false; Source = 'custom' }
        [void]$items.Add($item)
    }
    # rEFInd 首次命中即停：只标记第一个匹配项；未录入的自动扫描项不进候选。
    if ($cur) {
        foreach ($item in $items) {
            if (Test-SubMatch $cur $item.Value) { $item.IsCurrent = $true; break }
        }
    }
    return $items
}

function Normal-Numbers([int]$count) {
    $nums = New-Object System.Collections.ArrayList
    $n = 1
    while ($nums.Count -lt $count) {
        if ($n % 10 -ne 0) { [void]$nums.Add($n) }
        $n++
    }
    return $nums
}

function Invoke-Set($entries, [string]$target) {
    $target = ($target -split "`0", 2)[0].Trim()
    if (-not $target) { throw '错误：目标为空' }
    $total = 0
    foreach ($e in $entries) {
        if (Detect-UseNvram $e) {
            Write-Host '  警告：use_nvram 未设为 false，同时尝试写 NVRAM…'
            [void](Set-NvramPrevious $target)
        }
        $old = Read-Previous $e
        $written = @(Write-Previous $e $target)
        $total += $written.Count
        Write-Host "磁盘 $($e.Disk): $(if ($null -eq $old[0]) { '(无)' } else { "'$($old[0])'" }) -> '$target'"
        foreach ($p in $written) { Write-Host "  写入 $p" }
        $verify = Read-Previous $e
        $effective = if ($verify[0]) { ($verify[0] -split "`0", 2)[0].Trim() } else { '(读不到)' }
        Write-Host "  回读验证: $(if ($effective -eq $target) { '成功' } else { '失败' }) '$effective'"
    }
    Write-Host "完成，共写入 $total 个位置。下次启动进入 “$target”；之后 rEFInd 自动恢复“上次启动”习惯。"
}

function Show-Status($entries) {
    if ($entries.Count -eq 0) { Write-Host '没有找到 rEFInd 安装。'; return }
    foreach ($e in $entries) {
        $cur = Get-CurrentValue $e
        $active = Get-ActiveUseNvram $e
        Write-Host "磁盘 $($e.Disk) 分区 $($e.Partition):"
        Write-Host "  rEFInd 目录: $($e.Dirs -join ', ')"
        Write-Host "  当前启动项: $(if ($cur) { "'$cur'" } else { '(无)' })"
        Write-Host "  use_nvram 行: $(if ($active.Line) { $active.Line } else { '(未设置 => 内部默认 true)' })"
        Write-Host "  存储方式: $(if ($active.Value) { 'NVRAM（可选项 5 改为磁盘文件）' } else { '磁盘 vars 文件' })"
        $p = Join-Path $e.Dirs[0] $CONFIG_NAME
        Write-Host "  自定义记录: $(if (Test-Path -LiteralPath $p) { $p } else { '(无)' })"
    }
    $nv = Get-NvramPrevious
    if ($nv) { Write-Host "NVRAM 中的 PreviousBoot: '$nv'" }
}

function Show-ConfigList($entries) {
    if ($entries.Count -eq 0) { Write-Host '没有找到 rEFInd 安装。'; return }
    $cfg = Load-Targets $entries[0]
    if ($cfg.Count -eq 0) { Write-Host '当前没有自定义记录。'; return }
    $i = 0
    foreach ($k in $cfg.Keys) {
        $i++
        Write-Host (" {0,2}) {1} = '{2}'" -f $i, $k, (($cfg[$k] -split "`0", 2)[0]).Trim())
    }
}

function Invoke-Capture($entries, [string]$alias) {
    if ($entries.Count -eq 0) { Write-Host '错误：没有找到 rEFInd 安装。'; return }
    $cur = Get-CurrentValue $entries[0]
    if (-not $cur) { Write-Host '错误：当前启动项为空，无法捕获。'; return }
    if (Test-TitleConfigured $cur $entries[0]) { Write-Host '当前启动项已在配置里，主菜单可直接选，无需捕获。'; return }
    $alias = $alias.Trim().ToLower()
    if (-not $alias) { $alias = if ($cur.Split().Count -gt 0) { $cur.Split()[0].ToLower() } else { 'custom' } }
    $cfg = Load-Targets $entries[0]
    foreach ($k in @($cfg.Keys)) {
        $v = (($cfg[$k] -split "`0", 2)[0]).Trim()
        if ($k.ToLower() -eq $alias -or $v.ToLower() -eq $cur.ToLower()) { $cfg.Remove($k) }
    }
    $cfg[$alias] = $cur
    $p = Save-Targets $entries[0] $cfg
    Write-Host "已记录 $alias = '$cur'"
    if ($p) { Write-Host "配置文件: $p" }
}

function Invoke-Delete($entries, [string]$sel) {
    if ($entries.Count -eq 0) { Write-Host '错误：没有找到 rEFInd 安装。'; return }
    $cfg = Load-Targets $entries[0]
    if ($cfg.Count -eq 0) { Write-Host '当前没有自定义记录。'; return }
    $keys = @($cfg.Keys)
    $sel = $sel.Trim().ToLower()
    if ($sel -eq 'all') {
        [void](Save-Targets $entries[0] @{})
        Write-Host '已清空全部记录。'
    } elseif ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $keys.Count) {
        $k = $keys[[int]$sel - 1]
        $cfg.Remove($k)
        [void](Save-Targets $entries[0] $cfg)
        Write-Host "已删除 $k"
    } else {
        Write-Host '无效选择。'
    }
}


# ---------------- 供 GUI / 命令行调用的结构化子命令 ----------------
# 无参数时进入原交互菜单，行为完全不变。
# 子命令：app-list / app-set <编号> [--reboot=1] / app-status
#        app-config-list / app-capture <别名> / app-delete <编号|all> / enable-disk-vars
#        app-cleanup（显式卸载本工具创建的 EFI 分区盘符）

function Get-EntriesOrReport {
    $st = Get-EspState
    $es = @($st.Entries)
    if ($es.Count -eq 0) {
        Write-Output 'ERR:没有找到 rEFInd 安装（ESP 上找不到 EFI\refind）。'
        return $null
    }
    return $es
}

function Invoke-AppCommand([string]$cmd, [string[]]$rest) {
    Clear-StaleMounts
    $script:UnmountFailures = 0
    try {
    $name = $cmd.ToLower()
    if ($name -eq 'app-cleanup') {
        Remove-CurrentEspState
        Write-Output '[完成] 已卸载本工具创建的 EFI 分区盘符。'
        return
    }
    if ($name -eq 'app-list') {
        $es = Get-EntriesOrReport
        if ($null -eq $es) { return }
        $items = @(Get-MenuEntries $es[0])
        $nums = @(Normal-Numbers $items.Count)
        $tab = [char]9
        for ($i = 0; $i -lt $items.Count; $i++) {
            $mark = '0'
            if ($items[$i].IsCurrent) { $mark = '1' }
            $shown = $items[$i].Label
            if ($items[$i].IsCurrent) { $shown += '  ← 当前' }
            $line = '' + $nums[$i] + $tab + $shown + $tab + $items[$i].Value + $tab + $mark
            Write-Output $line
        }
        return
    }
    if ($name -eq 'app-set') {
        $es = Get-EntriesOrReport
        if ($null -eq $es) { return }
        if ($rest.Count -lt 1) { Write-Output 'ERR:无效编号'; return }
        if ($rest[0] -notmatch '^\d+$') { Write-Output 'ERR:无效编号'; return }
        $reboot = $false
        foreach ($a in $rest) {
            if ($a -eq '--reboot=1') { $reboot = $true }
        }
        $items = @(Get-MenuEntries $es[0])
        $nums = @(Normal-Numbers $items.Count)
        $v = [int]$rest[0]
        $idx = $nums.IndexOf($v)
        if ($idx -lt 0) { Write-Output 'ERR:编号不在列表'; return }
        $target = $items[$idx].Value
        Invoke-Set $es $target
        $done = '[完成] 已注入完整标题：' + $target
        Write-Output $done
        if ($reboot) {
            # 关键：Windows 下用 Add-PartitionAccessPath 分配的盘符会跨重启保留，
            # 必须在调用 shutdown 之前卸载，否则下次开机仍留着 EFI 盘符。
            Remove-CurrentEspState
            if ($script:UnmountFailures -gt 0) {
                Write-Output 'ERR:卸载 EFI 分区盘符失败，已取消重启（避免残留盘符进入下次启动）。'
                return
            }
            Write-Output '>>> 已卸载 EFI 临时盘符，5 秒后重启…'
            & shutdown.exe /r /t 5 /c "NextBoot: 切换下次启动系统"
        }
        return
    }
    if ($name -eq 'app-status') {
        $es = Get-EntriesOrReport
        if ($null -eq $es) { return }
        Show-Status $es
        return
    }
    if ($name -eq 'app-config-list') {
        $es = Get-EntriesOrReport
        if ($null -eq $es) { return }
        $cfg = Load-Targets $es[0]
        $tab = [char]9
        $i = 0
        foreach ($k in $cfg.Keys) {
            $i++
            $nul = [char]0
            $val = (($cfg[$k] -split $nul, 2)[0]).Trim()
            $line = '' + $i + $tab + $k + $tab + $val
            Write-Output $line
        }
        return
    }
    if ($name -eq 'app-capture') {
        $es = Get-EntriesOrReport
        if ($null -eq $es) { return }
        $alias = ''
        if ($rest.Count -gt 0) { $alias = $rest[0] }
        $cur = Get-CurrentValue $es[0]
        if (-not $cur) { Write-Output 'ERR:当前启动项为空，无法捕获'; return }
        if (Test-TitleConfigured $cur $es[0]) {
            Write-Output '[跳过] 当前启动项已在配置里，主菜单可直接选，无需捕获。'
            return
        }
        Invoke-Capture $es $alias
        Write-Output '[完成] 已捕获当前启动项。'
        return
    }
    if ($name -eq 'app-delete') {
        $es = Get-EntriesOrReport
        if ($null -eq $es) { return }
        $sel = ''
        if ($rest.Count -gt 0) { $sel = $rest[0] }
        if (-not $sel) { Write-Output 'ERR:缺少选择'; return }
        $before = @(Load-Targets $es[0]).Count
        Invoke-Delete $es $sel
        $after = @(Load-Targets $es[0]).Count
        if ($before -eq $after -and $sel -ne 'all') { Write-Output 'ERR:无效选择'; return }
        Write-Output '[完成] 删除操作已执行。'
        return
    }
    if ($name -eq 'enable-disk-vars') {
        $es = Get-EntriesOrReport
        if ($null -eq $es) { return }
        foreach ($c in @(Enable-DiskVars $es[0])) {
            $line = '已修改 ' + $c
            Write-Output $line
        }
        Write-Output '[完成] 已启用磁盘变量存储。'
        return
    }
    $err = 'ERR:未知子命令 ' + $cmd
    Write-Output $err
    } finally {
        # 任何子命令（成功、报错、提前 return）都不会留下 ESP 盘符
        Remove-CurrentEspState
    }
}

# 只有第一个参数是已知子命令时才走 API 模式，避免影响原交互菜单
if ($args.Count -gt 0) {
    $known = @('app-list','app-set','app-status','app-config-list','app-capture','app-delete','enable-disk-vars','app-cleanup')
    if ($known -contains $args[0].ToLower()) {
        Invoke-AppCommand $args[0] @($args | Select-Object -Skip 1)
        exit 0
    }
}

# ---------------- 主流程 ----------------
Write-Host ''
Write-Host '=== rEFInd 下次启动工具 (Windows) ==='
Clear-StaleMounts
$script:UnmountFailures = 0
$state = Get-EspState
$entries = @($state.Entries)
if ($entries.Count -eq 0) {
    Write-Host '没有找到 rEFInd 安装（ESP 上找不到 EFI\refind）。'
} else {
    try {
        while ($true) {
            $cur = Get-CurrentValue $entries[0]
            Write-Host ''
            Write-Host "当前启动项: $(if ($cur) { $cur } else { '(无)' })"
            $items = @(Get-MenuEntries $entries[0])
            $nums = @(Normal-Numbers $items.Count)
            Write-Host ''
            Write-Host '下次启动进入:'
            Write-Host '  编号) 系统                      编号×10 = 立即重启'
            for ($i = 0; $i -lt $items.Count; $i++) {
                $flag = if ($items[$i].IsCurrent) { '  ← 当前' } else { '' }
                Write-Host ("  {0,2}) {1,-26} {2,4}) 重启进入{3}" -f $nums[$i], $items[$i].Label, ($nums[$i] * 10), $flag)
            }
            Write-Host '  m) 更多设置（捕获/查看/删除记录，启用磁盘变量）'
            Write-Host '  0) 退出'
            $choice = (Read-Host '请选择').Trim()
            if ($choice -eq '0') { break }
            if ($choice.ToLower() -eq 'm') {
                while ($true) {
                    Write-Host ''
                    Write-Host '---------- 更多设置 ----------'
                    Write-Host ' 1) 捕获当前启动项为自定义项'
                    Write-Host ' 2) 查看当前状态'
                    Write-Host ' 3) 查看自定义记录'
                    Write-Host ' 4) 删除自定义记录'
                    Write-Host ' 5) 启用磁盘变量存储 (use_nvram false)'
                    Write-Host ' 0) 返回主菜单'
                    $c2 = (Read-Host '请选择 [0-5]').Trim()
                    if ($c2 -eq '0') { break }
                    switch ($c2) {
                        '1' {
                            $name = Read-Host '给它取个名字（可留空，直接用标题）'
                            Invoke-Capture $entries $name
                        }
                        '2' { Show-Status $entries }
                        '3' { Show-ConfigList $entries }
                        '4' {
                            Show-ConfigList $entries
                            $s = Read-Host '输入编号（或 all 全部删除，回车取消）'
                            if ($s) { Invoke-Delete $entries $s }
                        }
                        '5' {
                            foreach ($c in @(Enable-DiskVars $entries[0])) { Write-Host "已修改 $c" }
                        }
                        default { Write-Host '无效选择。' }
                    }
                }
                continue
            }
            if ($choice -match '^\d+$') {
                $v = [int]$choice
                $restart = $false
                if ($v % 10 -eq 0 -and ($nums -contains [int]($v / 10))) {
                    $restart = $true; $num = [int]($v / 10)
                } elseif ($nums -contains $v) {
                    $num = $v
                } else {
                    Write-Host '无效选择。'; continue
                }
                $idx = $nums.IndexOf($num)
                $target = $items[$idx].Value
                Write-Host ''
                Invoke-Set $entries $target
                if ($restart) {
                    Write-Host ''
                    Remove-CurrentEspState
                    if ($script:UnmountFailures -gt 0) {
                        Write-Host '错误：卸载 EFI 分区盘符失败，已取消重启。'
                        [void](Read-Host '按回车返回主菜单')
                        continue
                    }
                    Write-Host '>>> 已卸载 EFI 临时盘符，5 秒后重启…'
                    & shutdown.exe /r /t 5 /c "NextBoot: 切换下次启动系统"
                    break
                }
                [void](Read-Host '按回车返回主菜单')
            } else {
                Write-Host '无效选择。'
            }
        }
    } finally {
        Remove-CurrentEspState
    }
}
