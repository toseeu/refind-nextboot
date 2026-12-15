$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$ps1 = Join-Path $here 'refind-next.ps1'
if (-not (Test-Path -LiteralPath $ps1 -PathType Leaf)) { $ps1 = Join-Path (Split-Path -Parent $here) 'refind-next.ps1' }
$log = Join-Path $here 'diag-output.txt'
$out = New-Object System.Collections.ArrayList
function W([string]$s) { [void]$out.Add($s); Write-Host $s }

W "=== NextBoot 诊断 $(Get-Date) ==="
W "PowerShell 版本: $($PSVersionTable.PSVersion)"
W "脚本目录: $here"
try {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    W "管理员权限: $($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))"
} catch { W "管理员权限: 检测失败" }

# 读取 ps1 的 UTF-8 原文（BOM 用 UTF8 读会带 BOM 在第一行，不影响函数定义）
if (-not (Test-Path -LiteralPath $ps1 -PathType Leaf)) { W "找不到 $ps1"; exit }
$raw = [System.IO.File]::ReadAllText($ps1, [System.Text.Encoding]::UTF8)
$marker = '# ---------------- 主流程 ----------------'
$idx = $raw.IndexOf($marker)
if ($idx -lt 0) { W "找不到主流程标记，无法提取函数"; exit }
$funcText = $raw.Substring(0, $idx)
try {
    $sb = [scriptblock]::Create($funcText)
    . $sb
    W "函数加载: OK"
} catch {
    W "函数加载失败: $($_.Exception.Message)"
    exit
}

# ============ 1. 全部分区原始信息（不依赖 ESP 发现） ============
W ""
W "=== 1. 全部分区原始信息 ==="
$allParts = @()
try { $allParts = @(Get-Partition -ErrorAction Stop) }
catch { W "Get-Partition 失败: $($_.Exception.Message)" }
W "分区数: $($allParts.Count)"
foreach ($p in $allParts) {
    $vv = Get-Volume -Partition $p -ErrorAction SilentlyContinue
    $lbl = if ($null -eq $vv) { '<null>' } else { "'$($vv.FileSystemLabel)'" }
    $fs  = if ($null -eq $vv) { '<null>' } else { "'$($vv.FileSystem)'" }
    $uid = if ($null -eq $vv) { '<null>' } else { "'$($vv.UniqueId)'" }
    $ap  = if ($p.AccessPaths) { ($p.AccessPaths -join ',') } else { '(none)' }
    W ("disk={0} part={1} guid={2} type={3}" -f $p.DiskNumber, $p.PartitionNumber, $p.Guid, $p.GptType)
    W ("    access=[{0}] volLabel={1} fs={2} uniqueId={3}" -f $ap, $lbl, $fs, $uid)
}

# ============ 2. 扫描所有盘符的 refind.conf，提取 volume GUID ============
W ""
W "=== 2. 扫描所有盘符的 refind.conf ==="
$guidTasks = @()
foreach ($drive in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
    $root = $drive.Root
    foreach ($rel in @('EFI\refind\refind.conf', 'EFI\BOOT\refind.conf', 'efi\refind\refind.conf', 'efi\boot\refind.conf')) {
        $f = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
        W "找到配置: $f"
        foreach ($line in @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*volume\s+(.+?)\s*$') {
                $vg = $Matches[1].Trim().Trim([char]'"', [char]"'")
                W ("  volume 行: {0}" -f $line.Trim())
                if (-not (Test-Guid $vg)) { continue }
                $gk = $vg.Trim('{', '}').ToUpper()
                if (@($guidTasks | Where-Object { $_.Key -eq $gk }).Count -eq 0) {
                    $guidTasks += [pscustomobject]@{ Guid = $vg; Key = $gk; Source = $f }
                }
            }
        }
    }
}
W "提取到 volume GUID 数: $($guidTasks.Count)"

# ============ 3. 逐个 GUID 做反查诊断（Resolve-VolumeLabel 内部链路） ============
W ""
W "=== 3. volume GUID 反查诊断 ==="
foreach ($t in $guidTasks) {
    W ""
    W "--- volume GUID: $($t.Guid)"
    W "  来源: $($t.Source)"
    W "  归一化 key: $($t.Key)"
    $hit = @($allParts | Where-Object { $_.Guid -and (([string]$_.Guid).Trim('{', '}').ToUpper()) -eq $t.Key })
    W "  GPT GUID 命中数: $($hit.Count)"
    foreach ($p in $hit) {
        W "    disk=$($p.DiskNumber) part=$($p.PartitionNumber) GptType=$($p.GptType)"
        $vv = Get-Volume -Partition $p -ErrorAction SilentlyContinue
        if ($null -eq $vv) { W "    Get-Volume: <null>" }
        else { W "    Get-Volume: Label='$($vv.FileSystemLabel)' FS='$($vv.FileSystem)' UniqueId='$($vv.UniqueId)'" }
    }
    $uidHit = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { ([string]$_.UniqueId).ToUpper().Contains('{' + $t.Key + '}') })
    W "  卷 GUID(UniqueId) 命中数: $($uidHit.Count)"
    foreach ($u in $uidHit) { W "    UniqueId='$($u.UniqueId)' Label='$($u.FileSystemLabel)'" }
    $script:VolLabelCache = @{}
    W "  Resolve-VolumeLabel => '$(Resolve-VolumeLabel $t.Guid)'"
}

# ============ 4. Get-EspState / 菜单（若 ESP 可见） ============
W ""
W "=== 4. Get-EspState / 菜单 ==="
$state = Get-EspState
$entries = @($state.Entries)
W "找到 ESP 条目数: $($entries.Count)"
foreach ($e in $entries) {
    W "--- 磁盘 $($e.Disk) 分区 $($e.Partition) 根 $($e.Root)"
    W "  rEFInd 目录: $($e.Dirs -join ', ')"
    $lines = @(Get-ConfigLines $e)
    $items = @(Get-MenuEntries $e)
    W "  配置行数: $($lines.Count) 启动项数: $($items.Count)"
    foreach ($it in $items) {
        W ("    value='{0}' source={1}" -f $it.Value, $it.Source)
    }
    W "  当前启动项: '$(Get-CurrentValue $e)'"
}

[System.IO.File]::WriteAllText($log, ($out -join "`r`n"), (New-Object System.Text.UTF8Encoding $true))
W ""
W "诊断结果已写入: $log"
