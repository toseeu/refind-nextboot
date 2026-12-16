<#
Windows 脚本 v0.2.0 定稿规则逻辑测试：注入、匹配、卷名、候选、标记、对齐。

不依赖真实 Windows 环境：
  - 读取仓库根目录 windows/refind-next.ps1，截掉主流程入口，只加载函数定义；
  - 用同名函数覆盖 Get-ConfigLines / Load-Targets / Get-CurrentValue /
    Get-Partition / Get-Volume 等系统依赖，纯逻辑验证。

在 windows-latest 的 Windows PowerShell 5.1 下运行：
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_windows_logic.ps1
#>
$ErrorActionPreference = 'Stop'

# ---- 定位被测脚本（根目录当前源码，不是归档副本）----
$srcPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\refind-next.ps1'
if (-not (Test-Path -LiteralPath $srcPath -PathType Leaf)) { throw "找不到被测脚本: $srcPath" }
$text = Get-Content -LiteralPath $srcPath -Raw -Encoding UTF8

# 截掉主流程（从已知子命令入口注释开始），只保留函数与变量定义
$marker = '# 只有第一个参数是已知子命令时才走 API 模式'
$cut = $text.IndexOf($marker)
if ($cut -lt 0) { throw '找不到主流程入口标记，无法隔离函数定义' }
$libText = $text.Substring(0, $cut)

# 写到临时文件再 dot-source：Windows PowerShell 5.1 需要 BOM 才能正确解析中文
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("nbt-lib-$PID.ps1")
[System.IO.File]::WriteAllText($tmp, $libText, (New-Object System.Text.UTF8Encoding -ArgumentList $true))
try {
    . $tmp
} finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
}

# ---- 断言 ----
# 裸读物理磁盘默认 mock：不让测试环境真的编译 P/Invoke 或读盘。
# 默认返回 $false/空，保持既有“降级空串”断言；第 10 节会覆盖成构造字节。
$script:MockRawEnabled = $false
$script:MockRawSectors = @{}
function Ensure-RawDiskApi { return $script:MockRawEnabled }
$script:RawReadCalls = New-Object System.Collections.ArrayList
function Invoke-RawDiskRead([string]$device, [long]$offset, [uint32]$count) {
    [void]$script:RawReadCalls.Add("$device|$offset|$count")
    $key = "$device|$offset|$count"
    if ($script:MockRawSectors.ContainsKey($key)) { $v = $script:MockRawSectors[$key]; return ,$v }
    return $null
}

$script:P = 0
$script:F = 0
function Check([string]$name, $got, $want) {
    if ("$got" -ceq "$want") { $script:P++ }
    else {
        $script:F++
        Write-Host "FAIL $name : got=[$got] want=[$want]"
    }
}

$auto = 'Boot EFI\OC\OpenCore.efi from EFI System Partition'
$cfgFull = 'Boot opencore from EFI'
$guid = 'F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A'

Write-Host '=== 0. 惰性 Add-Type（GUI 卡顿修复的结构性断言）==='
# Add-Type 必须只在 Ensure-EfiVarApi 函数体内，顶层不再无条件编译 C#；
# 否则 GUI 每次新起 powershell（含 app-list）都要重编译，拖慢界面。
$fnAt = $text.IndexOf('function Ensure-EfiVarApi')
$addAt = $text.IndexOf('Add-Type -TypeDefinition')
Check 'Ensure-EfiVarApi 函数存在' ($fnAt -ge 0) $true
Check 'Add-Type 在函数之后(非顶层)' (($fnAt -ge 0) -and ($addAt -gt $fnAt)) $true
Check '驱动变量EfiVarApiReady存在' $text.Contains('$script:EfiVarApiReady') $true

Write-Host '=== 1. Test-Guid GUID 识别 ==='
Check 'GUID识别' (Test-Guid $guid) $true
Check '带花括号GUID' (Test-Guid "{$guid}") $true
Check '卷名非GUID' (Test-Guid 'EFI') $false
Check '空串非GUID' (Test-Guid '') $false

Write-Host '=== 2. Test-SubMatch 单向子串 ==='
Check '完整标题命中自身' (Test-SubMatch $cfgFull $cfgFull) $true
Check '自动项不命中配置opencore' (Test-SubMatch $auto $cfgFull) $false
Check '短标题WIN命中完整' (Test-SubMatch 'WIN' 'Boot WIN from EFI') $true
Check 'Boot前缀不命中自动项' (Test-SubMatch 'Boot opencore' $auto) $false
Check 'Boot前缀命中无volume项' (Test-SubMatch 'Boot opencore' $cfgFull) $true
Check '空cur不命中' (Test-SubMatch '' $cfgFull) $false

Write-Host '=== 3. New-InjectedTitle 注入 ==='
Check '有volume' (New-InjectedTitle 'opencore' 'EFI') 'Boot opencore from EFI'
Check '无volume' (New-InjectedTitle 'opencore' '') 'Boot opencore'

Write-Host '=== 4. Resolve-VolumeLabel 四级回退 ==='
# mock 掉反查分区的系统命令
# 记录调用形态：exact:<disk>:<part> = 精确加载（快路径）；scan = 全盘扫描（回退）
$script:GetPartitionCalls = New-Object System.Collections.ArrayList
function Get-Partition {
    [CmdletBinding()]
    param([int]$DiskNumber, [int]$PartitionNumber)
    if ($PSBoundParameters.ContainsKey('DiskNumber')) {
        [void]$script:GetPartitionCalls.Add("exact:$DiskNumber`:$PartitionNumber")
        if ($null -ne $script:MockEspPart -and
            [int]$script:MockEspPart.DiskNumber -eq $DiskNumber -and
            [int]$script:MockEspPart.PartitionNumber -eq $PartitionNumber) {
            return @($script:MockEspPart)
        }
        return @()
    }
    [void]$script:GetPartitionCalls.Add('scan')
    if ($null -ne $script:MockPart) { return @($script:MockPart) }
    return @()
}
function Get-Volume {
    [CmdletBinding()]
    param($Partition)
    if ($null -ne $Partition) {
        if ($null -ne $script:MockVol) { return $script:MockVol }
        return $null
    }
    # 无参调用用于按卷 GUID（UniqueId）反查
    if ($null -ne $script:MockAllVols) { return $script:MockAllVols }
    return @()
}
Check '非GUID直读卷名' (Resolve-VolumeLabel 'Windows') 'Windows'

$script:MockPart = [pscustomobject]@{ Guid = [guid]$guid; GptType = '{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}' }
$script:MockVol = [pscustomobject]@{ FileSystemLabel = 'MyESP'; FileSystem = 'FAT32' }
$script:VolLabelCache = @{}
Check '卷标优先于GPT类型' (Resolve-VolumeLabel $guid) 'MyESP'

$script:MockVol = [pscustomobject]@{ FileSystemLabel = ''; FileSystem = 'FAT32' }
$script:VolLabelCache = @{}
Check '空卷标→EFI System Partition' (Resolve-VolumeLabel $guid) 'EFI System Partition'

$script:MockVol = [pscustomobject]@{ FileSystemLabel = 'NO NAME'; FileSystem = 'FAT32' }
$script:VolLabelCache = @{}
Check 'NO NAME→EFI System Partition' (Resolve-VolumeLabel $guid) 'EFI System Partition'

$script:MockPart = [pscustomobject]@{ Guid = [guid]$guid; GptType = '{11111111-1111-1111-1111-111111111111}' }
$script:MockVol = [pscustomobject]@{ FileSystemLabel = ''; FileSystem = 'NTFS' }
$script:VolLabelCache = @{}
Check '通用分区名→文件系统volume' (Resolve-VolumeLabel $guid) 'NTFS volume'

$script:MockPart = $null
$script:VolLabelCache = @{}
Check '找不到分区→降级空串' (Resolve-VolumeLabel $guid) ''

# 真机常见形态加固：手写 GUID 可能小写、GptType 可能不带花括号、
# Get-Partition.Guid 可能带花括号、或只有卷 GUID(UniqueId) 能对上。
$script:MockAllVols = $null
$script:MockPart = [pscustomobject]@{ Guid = [guid]$guid; GptType = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b' }
$script:MockVol = [pscustomobject]@{ FileSystemLabel = ''; FileSystem = 'FAT32' }
$script:VolLabelCache = @{}
Check 'GptType无花括号+小写GUID→ESP' (Resolve-VolumeLabel $guid.ToLower()) 'EFI System Partition'

$script:MockPart = [pscustomobject]@{ Guid = '{' + $guid + '}'; GptType = '{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}' }
$script:MockVol = [pscustomobject]@{ FileSystemLabel = ''; FileSystem = 'FAT32' }
$script:VolLabelCache = @{}
Check '分区Guid带花括号→ESP' (Resolve-VolumeLabel $guid) 'EFI System Partition'

$script:MockPart = $null
$script:MockVol = $null
$script:MockAllVols = @([pscustomobject]@{ UniqueId = '\\?\Volume{' + $guid + '}'; FileSystemLabel = 'MyVol'; FileSystem = 'NTFS' })
$script:VolLabelCache = @{}
Check '卷GUID(UniqueId)反查' (Resolve-VolumeLabel $guid) 'MyVol'
$script:MockAllVols = $null

$script:MockPart = [pscustomobject]@{ Guid = [guid]$guid; GptType = '{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}' }
$script:MockVol = [pscustomobject]@{ FileSystemLabel = ''; FileSystem = 'FAT32' }
$script:VolLabelCache = @{}
Check '带引号GUID入参→ESP' (Resolve-VolumeLabel "'$guid'") 'EFI System Partition'

Write-Host '=== 5. Get-MenuEntries 候选与注入升级 ==='
# mock 配置源、别名记录、当前值
$script:MockConfLines = @(
    [pscustomobject]@{ File = 'refind.conf'; Line = 'menuentry "WIN" {' },
    [pscustomobject]@{ File = 'refind.conf'; Line = '    volume "Windows"' },
    [pscustomobject]@{ File = 'refind.conf'; Line = '}' },
    [pscustomobject]@{ File = 'refind.conf'; Line = 'menuentry "opencore" {' },
    [pscustomobject]@{ File = 'refind.conf'; Line = '    volume F10D2B32-A0C1-4F8B-BE08-6A90F3BA073A' },
    [pscustomobject]@{ File = 'refind.conf'; Line = '}' }
)
function Get-ConfigLines($entry) { return $script:MockConfLines }
$script:MockTargets = @{ 'opencoretest' = $auto }
function Load-Targets($entry) { return $script:MockTargets }
$script:MockCurrent = ''
function Get-CurrentValue($entry) { return $script:MockCurrent }
# GUID 反查仍走上面的 mock，令其解析成 EFI System Partition
$script:MockPart = [pscustomobject]@{ Guid = [guid]$guid; GptType = '{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}' }
$script:MockVol = [pscustomobject]@{ FileSystemLabel = ''; FileSystem = 'FAT32' }
$script:VolLabelCache = @{}

$entry = [pscustomobject]@{ Dirs = @('X:\EFI\refind') }
$items = @(Get-MenuEntries $entry)
Check '候选3项' $items.Count 3
Check 'WIN注入完整标题' $items[0].Value 'Boot WIN from Windows'
Check 'opencore GUID反查标题' $items[1].Value 'Boot opencore from EFI System Partition'
Check '配置source=list' $items[0].Source 'list'
Check '自定义label只留别名' $items[2].Label 'opencoretest'
Check '自定义value完整' $items[2].Value $auto
Check '自定义source=custom' $items[2].Source 'custom'

Write-Host '=== 6. 当前项标记：首次命中即停 / 未录入不进候选 ==='
$script:MockCurrent = 'Boot WIN from Windows'
$items2 = @(Get-MenuEntries $entry)
Check '当前WIN标记' $items2[0].IsCurrent $true
Check 'opencore不标记' $items2[1].IsCurrent $false
Check '自定义项不标记' $items2[2].IsCurrent $false

$script:MockConfLines = @([pscustomobject]@{ File = 'r'; Line = 'menuentry "WIN" {}' })
$script:MockTargets = @{}
$script:MockCurrent = $auto
$items3 = @(Get-MenuEntries $entry)
Check '未录入当前项不进候选' $items3.Count 1
Check '未录入当前项无标记' $items3[0].IsCurrent $false

# 真机回归：同名（大小写不同）的禁用项不能连坐跳过正常项。
# 真机 MyCONF.conf 里小写 "bazzite"(disabled) 与大写 "Bazzite"(带 submenuentry,启用) 并存。
$script:MockConfLines = @(
    [pscustomobject]@{ File = 'r'; Line = 'menuentry "bazzite" {' },
    [pscustomobject]@{ File = 'r'; Line = '    disabled' },
    [pscustomobject]@{ File = 'r'; Line = '}' },
    [pscustomobject]@{ File = 'r'; Line = 'menuentry "Bazzite" {' },
    [pscustomobject]@{ File = 'r'; Line = '    submenuentry "bazzite (Grub)" {' },
    [pscustomobject]@{ File = 'r'; Line = '        loader \EFI\bazzite\shimx64.efi' },
    [pscustomobject]@{ File = 'r'; Line = '    }' },
    [pscustomobject]@{ File = 'r'; Line = '}' }
)
$script:MockTargets = @{}
$script:MockCurrent = ''
$itemsDup = @(Get-MenuEntries $entry)
Check '禁用项不连坐:正常Bazzite被识别' $itemsDup.Count 1
Check '禁用项不连坐:剩下的是Bazzite' $itemsDup[0].Label 'Bazzite'

Write-Host '=== 6b. 同名策略: disable 过滤 + 完整标题去重 + 卷名标注 ==='
# 构造配置行 mock 的辅助函数：把 字符串数组 转成 Get-ConfigLines 期望的对象数组
function Set-Conf([string[]]$lines) {
    $script:MockConfLines = @($lines | ForEach-Object { [pscustomobject]@{ File = 'r'; Line = $_ } })
}
$script:MockTargets = @{}
$script:MockCurrent = ''

# 非 GUID 卷名原样返回：让 Resolve-VolumeLabel 的分区 mock 为空（走不到 GUID 分支）
$script:MockPart = $null
$script:VolLabelCache = @{}

# 同名同卷（一个写 GUID、一个写名字，反查后都是 DiskA）→ 只留最前一个，不标注。
# 让 GUID 反查成 DiskA：构造 partuuid 命中、FileSystemLabel=DiskA 的 mock。
$script:MockPart = [pscustomobject]@{ Guid = [guid]$guid; GptType = '' }
$script:MockVol = [pscustomobject]@{ FileSystemLabel = 'DiskA'; FileSystem = 'NTFS' }
$script:VolLabelCache = @{}
Set-Conf @(
    'menuentry "MyLinux" {',
    "    volume $guid",
    '}',
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '}'
)
$r = @(Get-MenuEntries $entry)
Check '同名同卷(GUID=名字):合并为1项' $r.Count 1
Check '同名同卷:保留最前一个vol' $r[0].Value 'Boot MyLinux from DiskA'
Check '同名同卷:label不标注' $r[0].Label 'MyLinux'

# 同名不同卷 → 都保留，label 加 (卷名)
$script:VolLabelCache = @{}
Set-Conf @(
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '}',
    'menuentry "MyLinux" {',
    '    volume "DiskB"',
    '}'
)
$r = @(Get-MenuEntries $entry)
Check '同名不同卷:保留2项' $r.Count 2
Check '同名不同卷:label带卷名A' $r[0].Label 'MyLinux (DiskA)'
Check '同名不同卷:label带卷名B' $r[1].Label 'MyLinux (DiskB)'

# 有卷 vs 没卷 → 非同卷 → 分开显示；没卷那项不加标注
$script:VolLabelCache = @{}
Set-Conf @(
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '}',
    'menuentry "MyLinux" {',
    '    loader /x',
    '}'
)
$r = @(Get-MenuEntries $entry)
Check '有卷vs无卷:分开为2项' $r.Count 2
Check '有卷项标注卷名' $r[0].Label 'MyLinux (DiskA)'
Check '无卷项不标注' $r[1].Label 'MyLinux'

# 同名三项：中间 disabled → 只留两项（且禁用不影响其余两项）
$script:VolLabelCache = @{}
Set-Conf @(
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '}',
    'menuentry "MyLinux" {',
    '    volume "DiskB"',
    '    disabled',
    '}',
    'menuentry "MyLinux" {',
    '    volume "DiskC"',
    '}'
)
$r = @(Get-MenuEntries $entry)
Check '同名三项中间disabled:留2项' $r.Count 2
Check '同名三项:禁用项卷名不出现' (($r | Where-Object { $_.Label -match 'DiskB' }).Count -eq 0) $true
Check '同名三项:其余两项都标注' (($r | ForEach-Object { $_.Label }) -join '|') 'MyLinux (DiskA)|MyLinux (DiskC)'

# 同名多项其中一个 disabled，剩下的恰好同卷 → 合并为1项且不加标注
$script:VolLabelCache = @{}
Set-Conf @(
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '}',
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '    disabled',
    '}'
)
$r = @(Get-MenuEntries $entry)
Check '同名一禁一同卷:合并为1项' $r.Count 1
Check '同名一禁一同卷:不标注' $r[0].Label 'MyLinux'

# 单项（非同名）即使有卷也不标注
$script:VolLabelCache = @{}
Set-Conf @(
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '}'
)
$r = @(Get-MenuEntries $entry)
Check '单项有卷不标注' $r[0].Label 'MyLinux'

# 自定义项 value 与配置项完整标题相同 → 合并；显示配置项 label
$script:VolLabelCache = @{}
$script:MockTargets = @{ 'alias1' = 'Boot MyLinux from DiskA' }
Set-Conf @(
    'menuentry "MyLinux" {',
    '    volume "DiskA"',
    '}'
)
$r = @(Get-MenuEntries $entry)
Check '别名完整标题撞配置项:合并为1项' $r.Count 1
Check '别名撞同标题:显示配置项label' $r[0].Label 'MyLinux'
$script:MockTargets = @{}

Write-Host '=== 7. Normal-Numbers 跳过10的倍数 ==='
$nums = @(Normal-Numbers 12)
Check '数量12' $nums.Count 12
Check '无10倍数' (@($nums | Where-Object { $_ % 10 -eq 0 }).Count) 0
Check '第10个是11' $nums[9] 11

Write-Host '=== 8. app-list 显示：label带标记在最右、value完整 ==='
function Clear-StaleMounts { }
function Remove-CurrentEspState { }
function Get-EntriesOrReport { return @([pscustomobject]@{ Dirs = @('X:\EFI\refind') }) }
$script:MockConfLines = @(
    [pscustomobject]@{ File = 'r'; Line = 'menuentry "WIN" {}' },
    [pscustomobject]@{ File = 'r'; Line = 'menuentry "opencore" {}' }
)
$script:MockTargets = @{ 'opencoretest' = $auto }
$script:MockCurrent = $auto
$script:UnmountFailures = 0
$out = @(Invoke-AppCommand 'app-list')
Check 'app-list共3行' $out.Count 3
$cols = ([string]$out[2]) -split "`t"
Check '自定义当前项显示名带标记' $cols[1] ('opencoretest' + '  ← 当前')
Check '自定义当前项标记列=1' $cols[3] '1'
Check '自定义项value完整' $cols[2] $auto
$cols0 = ([string]$out[0]) -split "`t"
Check '非当前显示名干净' $cols0[1] 'WIN'
Check '非当前标记列=0' $cols0[3] '0'

Write-Host '=== 9. GUI 异步化（UI 线程不阻塞的结构性断言）==='
# GUI 卡顿根因：按钮回调同步调用 RunPs1 + WaitForExit 冻结 UI 消息循环。
# 修复后 ps1 只允许在 BackgroundWorker 的 DoWork 里执行，按钮回调不直接调。
$guiPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\exe-src\NextBootGui.cs'
if (-not (Test-Path -LiteralPath $guiPath -PathType Leaf)) { throw "找不到 GUI 源码: $guiPath" }
$gui = Get-Content -LiteralPath $guiPath -Raw -Encoding UTF8
Check 'GUI用BackgroundWorker' $gui.Contains('BackgroundWorker') $true
Check 'GUI注册DoWork' $gui.Contains('worker.DoWork += Worker_DoWork') $true
Check 'GUI注册Completed' $gui.Contains('worker.RunWorkerCompleted += Worker_Completed') $true
Check 'GUI有StartPs入口' $gui.Contains('void StartPs(') $true
Check 'GUI有DoWork处理器' $gui.Contains('void Worker_DoWork(') $true
Check 'GUI有Completed处理器' $gui.Contains('void Worker_Completed(') $true
# RunPs1 只允许出现一次调用点（在 Worker_DoWork 内），加上 finally 的 app-cleanup
$runCalls = ([regex]::Matches($gui, 'Program\.RunPs1\(')).Count
Check 'GUI仅一处RunPs1调用(DoWork)' $runCalls 1
# WaitForExit 必须有超时，防止后台线程永久挂住
Check 'GUI有WaitForExit超时' $gui.Contains('proc.WaitForExit(60000)') $true
Check 'GUI无无参WaitForExit独占' $gui.Contains('proc.WaitForExit()') $true
# 输出流必须异步排空，避免管道写满死锁
Check 'GUI异步读stdout' $gui.Contains('proc.BeginOutputReadLine()') $true
Check 'GUI异步读stderr' $gui.Contains('proc.BeginErrorReadLine()') $true
# 执行期间禁用按钮防重入
Check 'GUI执行时禁用按钮' $gui.Contains('SetBusy(true, busyText)') $true

Write-Host '=== 10. 裸读物理盘拿卷标（跨盘 ESP：Windows 卷管理看不到的分区）==='
# 真机场景：OpenCore 的 volume=F10D2B32（macOS 盘 ESP），Windows 下 Get-Partition
# 找不到它 → 常规四级回退全落空。兜底改为裸读 GPT + FAT BPB，与 rEFInd 同源。
Check 'GUID→GPT字节序' ([BitConverter]::ToString((Convert-GuidToGptBytes $guid))) '32-2B-0D-F1-C1-A0-8B-4F-BE-08-6A-90-F3-BA-07-3A'
Check '字节比较相同' (Test-BytesEqual (Convert-GuidToGptBytes $guid) (Convert-GuidToGptBytes $guid)) $true
$otherGuid = 'D7B56795-EB17-4536-AE09-AD98DA8E3C26'
Check '字节比较不同' (Test-BytesEqual (Convert-GuidToGptBytes $guid) (Convert-GuidToGptBytes $otherGuid)) $false

# 构造 GPT 头：签名 EFI PART，分区表起始 LBA=2，条目数=128，条目大小=128
$gptHdr = New-Object byte[] 512
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('EFI PART'), 0, $gptHdr, 0, 8)
[Array]::Copy([BitConverter]::GetBytes([uint64]2), 0, $gptHdr, 0x48, 8)
[Array]::Copy([BitConverter]::GetBytes([uint32]128), 0, $gptHdr, 0x50, 4)
[Array]::Copy([BitConverter]::GetBytes([uint32]128), 0, $gptHdr, 0x54, 4)
$gptHdr92 = New-Object byte[] 92
[Array]::Copy($gptHdr, 0, $gptHdr92, 0, 92)

# 构造分区表：条目0 = 目标 GUID，类型=ESP，起始 LBA=2048
$gptTable = New-Object byte[] (128 * 128)
[Array]::Copy((Convert-GuidToGptBytes 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'), 0, $gptTable, 0, 16)
[Array]::Copy((Convert-GuidToGptBytes $guid), 0, $gptTable, 0x10, 16)
[Array]::Copy([BitConverter]::GetBytes([uint64]2048), 0, $gptTable, 0x20, 8)

# 构造 FAT32 BPB：卷标 EFI，签名 FAT32
$bpb = New-Object byte[] 512
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('EFI        '), 0, $bpb, 0x2B, 11)
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('FAT32   '), 0, $bpb, 0x52, 8)

Check 'BPB卷标解析=EFI' (Get-FatLabelFromBpb $bpb) 'EFI'
$bpbNoLabel = New-Object byte[] 512
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('NO NAME    '), 0, $bpbNoLabel, 0x2B, 11)
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('FAT16   '), 0, $bpbNoLabel, 0x36, 8)
Check 'BPB无卷标→空串' (Get-FatLabelFromBpb $bpbNoLabel) ''
$bpbNotFat = New-Object byte[] 512
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('EFI        '), 0, $bpbNotFat, 0x2B, 11)
Check 'BPB非FAT签名→空串' (Get-FatLabelFromBpb $bpbNotFat) ''

# ext2/3/4 superblock 卷标解析（magic 0xEF53@0x38, s_volume_name@0x78 共16字节）
$extSb = New-Object byte[] 1024
[Array]::Copy([BitConverter]::GetBytes([uint16]0xEF53), 0, $extSb, 0x38, 2)
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('bazzite_xboot'), 0, $extSb, 0x78, 13)
Check 'ext superblock卷标=bazzite_xboot' (Get-ExtLabelFromSuperblock $extSb) 'bazzite_xboot'
$extSbBadMagic = New-Object byte[] 1024
[Array]::Copy([BitConverter]::GetBytes([uint16]0x1234), 0, $extSbBadMagic, 0x38, 2)
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('bazzite_xboot'), 0, $extSbBadMagic, 0x78, 13)
Check '非ext magic→空串' (Get-ExtLabelFromSuperblock $extSbBadMagic) ''
$extSbEmpty = New-Object byte[] 1024
[Array]::Copy([BitConverter]::GetBytes([uint16]0xEF53), 0, $extSbEmpty, 0x38, 2)
Check 'ext空卷标→空串' (Get-ExtLabelFromSuperblock $extSbEmpty) ''
$extSbCtrl = New-Object byte[] 1024
[Array]::Copy([BitConverter]::GetBytes([uint16]0xEF53), 0, $extSbCtrl, 0x38, 2)
$extSbCtrl[0x78] = 2
Check 'ext控制字符卷标→空串' (Get-ExtLabelFromSuperblock $extSbCtrl) ''
Check 'ext太短→空串' (Get-ExtLabelFromSuperblock (New-Object byte[] 0x40)) ''

# 装载构造扇区到 mock：PhysicalDrive0 的 GPT 头 / 分区表 / BPB
$script:MockRawSectors = @{
    # GPT 头按整扇区 512 读（v0.3.2 修复：物理盘驱动常按扇区粒度返回，读 92 字节会被判失败）
    '\\.\PhysicalDrive0|512|512'     = $gptHdr
    '\\.\PhysicalDrive0|1024|16384'  = $gptTable
    '\\.\PhysicalDrive0|1048576|512' = $bpb
}
$script:MockRawEnabled = $true
$script:VolLabelCache = @{}
$script:MockPart = $null
$script:MockVol = $null
$script:MockAllVols = $null
Check '裸读命中卷标EFI' (Resolve-VolumeLabel $guid) 'EFI'

# 卷标为空但类型是 ESP → 回退 EFI System Partition
$bpbEspEmpty = New-Object byte[] 512
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('NO NAME    '), 0, $bpbEspEmpty, 0x2B, 11)
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('FAT32   '), 0, $bpbEspEmpty, 0x52, 8)
$script:MockRawSectors['\\.\PhysicalDrive0|1048576|512'] = $bpbEspEmpty
$script:VolLabelCache = @{}
Check '裸读无卷标ESP→EFI System Partition' (Resolve-VolumeLabel $guid) 'EFI System Partition'

# 非 ESP 类型、无卷标 → 空串
$gptTableNonEsp = New-Object byte[] (128 * 128)
[Array]::Copy((Convert-GuidToGptBytes '11111111-1111-1111-1111-111111111111'), 0, $gptTableNonEsp, 0, 16)
[Array]::Copy((Convert-GuidToGptBytes $guid), 0, $gptTableNonEsp, 0x10, 16)
[Array]::Copy([BitConverter]::GetBytes([uint64]2048), 0, $gptTableNonEsp, 0x20, 8)
$script:MockRawSectors['\\.\PhysicalDrive0|1024|16384'] = $gptTableNonEsp
$script:MockRawSectors['\\.\PhysicalDrive0|1048576|512'] = $bpbEspEmpty
$script:VolLabelCache = @{}
Check '裸读无卷标非ESP→空串' (Resolve-VolumeLabel $guid) ''

# xbootldr(ext4) 场景：BPB 非 FAT（全0），ext superblock 在 +1024 处含 bazzite_xboot。
# startLba=2048 → BPB 偏移 1048576；ext sb 偏移 1048576+1024=1049600，读1024字节。
$bpbNoFat = New-Object byte[] 512   # 全0：非 FAT 签名
$script:MockRawSectors['\\.\PhysicalDrive0|1048576|512'] = $bpbNoFat
$script:MockRawSectors['\\.\PhysicalDrive0|1049600|1024'] = $extSb
$script:VolLabelCache = @{}
Check '裸读ext4 xbootldr→bazzite_xboot' (Resolve-VolumeLabel $guid) 'bazzite_xboot'
# 清掉 ext sb，回到空串（确保不是别处碰巧拿到）
$script:MockRawSectors.Remove('\\.\PhysicalDrive0|1049600|1024')
$script:VolLabelCache = @{}
Check 'ext sb缺失→空串' (Resolve-VolumeLabel $guid) ''

# 完全找不到分区 → 空串（脱机盘/裸读失败也不凭空猜卷名）
$script:MockRawSectors = @{}
$script:VolLabelCache = @{}
Check '裸读无分区→空串' (Resolve-VolumeLabel $guid) ''

# === 主路径：Get-Partition.Offset 直读，绕开 GPT 表遍历（v0.3.2 真机修复）===
# 诊断实证 Get-Partition 能定位 xbootldr 分区，直接读它的 Offset 拿 ext superblock。
# 用另一个 GUID 避免与上面用例的缓存串扰；Offset=1048576，BPB 全0，ext sb 在 +1024。
$xguid = 'D7B56795-EB17-4536-AE09-AD98DA8E3C26'
$xpart = [pscustomobject]@{
    Guid = [guid]$xguid; DiskNumber = 0; PartitionNumber = 3
    Offset = [int64]1048576; GptType = '{bc13c2ff-59e6-4262-a352-b275fd6f7172}'
}
$script:MockRawSectors = @{
    '\\.\PhysicalDrive0|1048576|512' = $bpbNoFat
    '\\.\PhysicalDrive0|1049600|1024' = $extSb
}
$script:MockRawEnabled = $true
$script:VolLabelCache = @{}
Check 'Offset直读ext4→bazzite_xboot' (Get-RawFsLabelByOffset $xguid $xpart) 'bazzite_xboot'
# 无分区对象 → 空串（调用方再回退全盘遍历）
Check 'Offset直读无part→空串' (Get-RawFsLabelByOffset $xguid $null) ''
# 非GUID → 空串
Check 'Offset直读非GUID→空串' (Get-RawFsLabelByOffset 'Windows' $xpart) ''
$script:MockRawSectors = @{}
$script:MockRawEnabled = $false

Write-Host '=== 11. rEFInd 位置缓存：只加载目标 ESP，不全盘扫描 ==='
# 结构性断言：快路径用 -DiskNumber/-PartitionNumber 精确加载，回退才全盘扫描
$fnGetEsp = $text.IndexOf('function Get-EspState')
$fnResolve = $text.IndexOf('function Resolve-RefindEntry')
$getEspBody = $text.Substring($fnGetEsp)
Check 'Get-EspState 存在' ($fnGetEsp -ge 0) $true
Check 'Resolve-RefindEntry 公共函数存在' ($fnResolve -ge 0) $true
Check '快路径用缓存加载' ($getEspBody.Contains('Get-Partition -DiskNumber $loc.Disk')) $true
Check '回退路径全盘扫描' ($getEspBody.Contains('Get-Partition -ErrorAction SilentlyContinue')) $true
Check '缓存命中即返回' ($getEspBody.IndexOf('if ($entries.Count -gt 0)') -lt $getEspBody.IndexOf('回退：无缓存')) $true
Check '定位成功后写缓存' ($getEspBody.Contains('Save-RefindLocation')) $true

# 搭建一个假的 rEFInd ESP 目录（真实文件系统，Find-RefindDirs 会命中 refind.conf）
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) "nbt-loc-$PID"
$refindDir = Join-Path $testRoot 'EFI\refind'
New-Item -ItemType Directory -Path $refindDir -Force | Out-Null
Set-Content -LiteralPath (Join-Path $refindDir 'refind.conf') -Value 'textonly' -Encoding UTF8
# 缓存文件指向临时位置，别碰真实 LOCALAPPDATA
$REFIND_LOC_FILE = Join-Path $testRoot 'refind-location.json'

# 缓存读写往返
Save-RefindLocation @([pscustomobject]@{ Disk = 7; Partition = 3 })
$loadedLoc = @(Load-RefindLocation)
Check '缓存往返Disk' $loadedLoc[0].Disk 7
Check '缓存往返Partition' $loadedLoc[0].Partition 3

# 场景A：缓存命中 → 精确加载，绝不触发 scan
$script:MockEspPart = [pscustomobject]@{
    DiskNumber = 7; PartitionNumber = 3
    AccessPaths = @($testRoot)
    GptType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
}
$script:MockPart = $null
$script:GetPartitionCalls.Clear()
$stA = Get-EspState
Check '命中:找到1个rEFInd' @($stA.Entries).Count 1
Check '命中:走了精确加载' ($script:GetPartitionCalls -contains 'exact:7:3') $true
Check '命中:未做全盘扫描' ($script:GetPartitionCalls -contains 'scan') $false
Check '命中:只精确调用1次' @($script:GetPartitionCalls).Count 1

# 场景B：缓存失效（换盘，精确查不到）→ 回退全盘扫描并刷新缓存
$script:MockEspPart = $null
$script:MockPart = [pscustomobject]@{
    DiskNumber = 9; PartitionNumber = 1
    AccessPaths = @($testRoot)
    GptType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
}
$script:GetPartitionCalls.Clear()
$stB = Get-EspState
Check '失效:回退仍找到rEFInd' @($stB.Entries).Count 1
Check '失效:触发全盘扫描' ($script:GetPartitionCalls -contains 'scan') $true
$locB = @(Load-RefindLocation)
Check '失效:缓存已刷新为新分区' $locB[0].Partition 1
Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue

Write-Host '=== 12. 真机形态固件：Get-Volume=NULL + ext superblock 裸读出 bazzite_xboot ==='
# 真机实证（用户 nb-win-diag.ps1 输出）：
#   - Get-Partition 找到 xbootldr 分区 DiskNumber=2 PartitionNumber=3
#   - Get-Volume = NULL（Windows 侧拿不到卷标，不是拿到假名）
#   - 真实卷标 bazzite_xboot 只在 ext superblock(+1024, magic EF53@0x38, name@0x78)
# 旧代码请求 92 字节、物理盘按整扇区 512 返回，got != count 判失败 → 静默拿不到。
# dfc9adb 修复为读整扇区 + got < count 才判失败，本固件复现完整调用链。
$xbootGuid = '32DCBC9C-232C-4BE1-B433-37CED55CC644'
$xbootPart = [pscustomobject]@{
    Guid = [guid]$xbootGuid; DiskNumber = 2; PartitionNumber = 3
    Offset = [int64]1048576; GptType = '{bc13c2ff-59e6-4262-a352-b275fd6f7172}'
}
$script:MockRawSectors = @{
    '\\.\PhysicalDrive2|1048576|512' = $bpbNoFat
    '\\.\PhysicalDrive2|1049600|1024' = $extSb
}
$script:MockRawEnabled = $true
$script:MockPart = $xbootPart
$script:MockVol = $null
$script:MockAllVols = $null
$script:VolLabelCache = @{}
Check '真机形态:Get-Volume=NULL→裸读bazzite_xboot' (Resolve-VolumeLabel $xbootGuid) 'bazzite_xboot'

# 裸读全失败 → 不凭空猜卷名，返回空串
$script:MockRawSectors = @{}
$script:VolLabelCache = @{}
Check '裸读失败→空串不猜' (Resolve-VolumeLabel $xbootGuid) ''
$script:MockRawEnabled = $false
$script:MockPart = $null
$script:MockVol = $null

Write-Host '=== 13. 性能：已定位分区走 Offset 定点读，不全盘遍历（v0.3.1 变慢修复）==='
# v0.3.1 变慢根因：每个卷名解析都遍历 PhysicalDrive0..15 读 GPT 头 + 分区表，
# 分区定位不到时 16 盘全读一遍。v0.3.2 主路径用 Get-Partition 已定位分区的 Offset
# 直接读 BPB(512) + ext superblock(+1024)，只读 2 次，不再全盘扫描。
$perfGuid = '32DCBC9C-232C-4BE1-B433-37CED55CC644'
$perfPart = [pscustomobject]@{
    Guid = [guid]$perfGuid; DiskNumber = 2; PartitionNumber = 3
    Offset = [int64]1048576; GptType = '{bc13c2ff-59e6-4262-a352-b275fd6f7172}'
}
$script:MockRawSectors = @{
    '\\.\PhysicalDrive2|1048576|512' = $bpbNoFat
    '\\.\PhysicalDrive2|1049600|1024' = $extSb
}
$script:MockRawEnabled = $true
$script:MockPart = $perfPart
$script:MockVol = $null
$script:MockAllVols = $null
$script:VolLabelCache = @{}
$script:RawReadCalls.Clear()
$perfLabel = Resolve-VolumeLabel $perfGuid
Check '性能场景仍解析出bazzite_xboot' $perfLabel 'bazzite_xboot'
# 断言：只读了 PhysicalDrive2 的 2 个定点偏移，没有碰 PhysicalDrive0/1 或其他盘
Check '定点读次数=2' @($script:RawReadCalls).Count 2
$otherDisks = @($script:RawReadCalls | Where-Object { $_ -notmatch 'PhysicalDrive2' })
Check '未遍历其他物理盘' $otherDisks.Count 0
# 断言：主路径代码结构——Resolve-VolumeLabel 先调 Get-RawFsLabelByOffset，失败才调 Get-RawFatLabel
$rvFn = $text.IndexOf('function Resolve-VolumeLabel')
$rvBody = $text.Substring($rvFn, $text.IndexOf('function New-InjectedTitle') - $rvFn)
$idxOffsetCall = $rvBody.IndexOf('Get-RawFsLabelByOffset $s $part')
$idxFatCall = $rvBody.IndexOf('Get-RawFatLabel $s')
Check '主路径先Offset直读' ($idxOffsetCall -ge 0) $true
Check 'Offset失败才回退全盘' (($idxOffsetCall -ge 0) -and ($idxFatCall -gt $idxOffsetCall)) $true
$script:MockRawSectors = @{}
$script:RawReadCalls.Clear()
$script:MockRawEnabled = $false
$script:MockPart = $null
$script:MockVol = $null

Write-Host ''
Write-Host ("=== 结果: {0} PASS, {1} FAIL ===" -f $script:P, $script:F)
if ($script:F -gt 0) { exit 1 }
exit 0
