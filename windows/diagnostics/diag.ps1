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

$state = Get-EspState
$entries = @($state.Entries)
W "找到 ESP 条目数: $($entries.Count)"
foreach ($e in $entries) {
    W "--- 磁盘 $($e.Disk) 分区 $($e.Partition) 根 $($e.Root)"
    W "  rEFInd 目录: $($e.Dirs -join ', ')"
    foreach ($d in $e.Dirs) {
        $c = Join-Path $d 'refind.conf'
        W "  refind.conf 路径: $c 存在=$(Test-Path -LiteralPath $c -PathType Leaf)"
    }
}

if ($entries.Count -gt 0) {
    $e = $entries[0]
    W ""
    W "=== 原始 conf 文件（每个 refind 目录下） ==="
    foreach ($d in $e.Dirs) {
        foreach ($fn in @('refind.conf','MyCONF.conf')) {
            $fp = Join-Path $d $fn
            if (Test-Path -LiteralPath $fp -PathType Leaf) {
                W "--- $fp ---"
                $rawLines = @(Get-Content -LiteralPath $fp -ErrorAction SilentlyContinue)
                for ($i=0; $i -lt [Math]::Min($rawLines.Count,25); $i++) { W ("  {0,3}: {1}" -f ($i+1), $rawLines[$i]) }
            } else {
                W "--- $fp 不存在 ---"
            }
        }
    }
    W ""
    W "=== Get-ConfigLines 原始输出 ==="
    $lines = @(Get-ConfigLines $e)
    W "行数: $($lines.Count)"
    foreach ($item in $lines) {
        W ("  [{0}] {1}" -f (Split-Path $item.File -Leaf), $item.Line)
    }
    W ""
    W "=== Get-MenuEntries ==="
    $items = @(Get-MenuEntries $e)
    W "启动项数: $($items.Count)"
    foreach ($it in $items) {
        W ("  value='{0}' label='{1}' source={2} isCurrent={3}" -f $it.Value, $it.Label, $it.Source, $it.IsCurrent)
    }
    W ""
    W "=== volume GUID 反查诊断 ==="
    $guidSeen = @{}
    foreach ($item in $lines) {
        if ($item.Line -match '^\s*volume\s+(.+?)\s*$') {
            $vg = $Matches[1].Trim().Trim([char]'"', [char]"'")
            if (-not (Test-Guid $vg)) { continue }
            $gk = $vg.Trim('{', '}').ToUpper()
            if ($guidSeen.ContainsKey($gk)) { continue }
            $guidSeen[$gk] = $true
            W "--- volume GUID: $vg"
            W "  key(归一化): $gk"
            $allParts = @(Get-Partition -ErrorAction SilentlyContinue)
            W "  Get-Partition 分区数: $($allParts.Count)"
            $hit = @($allParts | Where-Object { $_.Guid -and (([string]$_.Guid).Trim('{', '}').ToUpper()) -eq $gk })
            W "  GPT GUID 命中数: $($hit.Count)"
            foreach ($p in $hit) {
                W "    磁盘=$($p.DiskNumber) 分区=$($p.PartitionNumber) GptType=$($p.GptType)"
                $vv = Get-Volume -Partition $p -ErrorAction SilentlyContinue
                if ($null -eq $vv) {
                    W "    Get-Volume: <null>"
                } else {
                    W "    Get-Volume: Label='$($vv.FileSystemLabel)' FS='$($vv.FileSystem)' UniqueId='$($vv.UniqueId)'"
                }
            }
            $uidHit = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { ([string]$_.UniqueId).ToUpper().Contains('{' + $gk + '}') })
            W "  卷 GUID(UniqueId) 命中数: $($uidHit.Count)"
            foreach ($u in $uidHit) { W "    UniqueId='$($u.UniqueId)' Label='$($u.FileSystemLabel)'" }
            $script:VolLabelCache = @{}
            W "  Resolve-VolumeLabel => '$(Resolve-VolumeLabel $vg)'"
            W "  全部分区的 GUID / GptType:"
            foreach ($p in $allParts) {
                W "    disk=$($p.DiskNumber) part=$($p.PartitionNumber) guid=$($p.Guid) type=$($p.GptType)"
            }
        }
    }
    W ""
    W "=== Get-CurrentValue / Get-ActiveUseNvram ==="
    W "当前启动项: '$(Get-CurrentValue $e)'"
    $nv = Get-ActiveUseNvram $e
    W "use_nvram: file=$($nv.File) value=$($nv.Value) line=$($nv.Line)"
}

[System.IO.File]::WriteAllText($log, ($out -join "`r`n"), (New-Object System.Text.UTF8Encoding $true))
W ""
W "诊断结果已写入: $log"
