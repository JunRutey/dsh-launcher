#requires -Version 5.1
<#
    dsh-common.ps1
    DSH 一键启动 / 更新脚本的公共函数库。由 start-dsh.ps1 与 update-dsh.ps1 dot-source 引用。

    设计要点：
      * 不使用 npx 缓存，改为固定在 .\runtime 下安装，版本可读、可验证、可回滚。
      * 当前使用的版本记录在 .\state.json，启动脚本只认这个记录。
      * 所有对外部命令的调用都检查退出码，失败时给出可操作的错误信息。
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 进度条与缓存探测的内部状态。StrictMode 下必须先声明再读，
# 统一在这里初始化，函数里只管赋值。
$script:__npmCachePath = ''
$script:__lastBytes = $null
$script:__lastSampleSec = -1

# Select-DshVersion 的返回状态：用来区分「没有更新的版本」和「用户主动取消」，
# 这两种情况都返回 $null，但提示语完全不同。
$script:LastSelectHadNewer = $true

# ---------------------------------------------------------------------------
# 路径与默认值
# ---------------------------------------------------------------------------

# 推荐安装位置：文档\dsh-launcher。
# 这里只是"推荐"，不是硬性要求——所有路径都以 $PSScriptRoot 为准，
# 用户放在任何地方都能跑。推荐值只用于两件事：
#   1. 文档里告诉用户应该解压到哪；
#   2. 从别处运行时给一句提示，避免用户自己都找不到装在哪。
$script:RecommendedHome = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'dsh-launcher'

# 默认工作区要跟着脚本走，整个工具才能自包含在一个目录里。
# 但早期版本的布局用的是脚本上一级目录的 default-workspace；那个目录还在时
# 继续沿用，避免已经在用的会话因为换了启动目录而分叉。
$script:SiblingWorkspace = Join-Path (Split-Path $PSScriptRoot -Parent) 'default-workspace'
$script:ResolvedWorkspace = if (Test-Path $script:SiblingWorkspace) {
    $script:SiblingWorkspace
}
else {
    Join-Path $PSScriptRoot 'workspace'
}

$script:DshLauncher = [pscustomobject]@{
    Home       = $PSScriptRoot
    Runtime    = Join-Path $PSScriptRoot 'runtime'
    StateFile  = Join-Path $PSScriptRoot 'state.json'
    LogDir     = Join-Path $PSScriptRoot 'logs'
    Package    = '@deepseek-ai/dsh'
    DefaultPort = 3080
    # 单次 npm 调用的上限。npm install 在冷缓存下实测可达 9 分钟以上。
    NpmTimeoutSeconds = 1800
    # 进度条分母。npm 不提供下载体积，实测装完 runtime 约 620 MB，
    # 这里固定按 700 MB 折算百分比，装完自然停在 85~90%。
    InstallBudgetMB = 700
    # dsh web 的启动目录，决定新会话默认落在哪个工作区。
    DefaultWorkspace = $script:ResolvedWorkspace
    # 推荐安装位置（仅用于提示与文档，不参与实际路径计算）。
    RecommendedHome = $script:RecommendedHome

    # 启动器自身的信息（与 DSH 版本无关）。
    Version = '1.2.3'
    # 发布仓库。自更新按这里拼 GitHub API 地址。
    RepoOwner = 'JunRutey'
    RepoName = 'dsh-launcher'
    # 桌面快捷方式的名字。
    ShortcutName = 'DSH 工具箱'
}

function Read-TextShared {
    <#
        读取仍被其他进程写入的文件。
        子进程的 stdout 重定向会独占该文件句柄，普通的 ReadAllText 会抛共享冲突；
        这里显式声明 FileShare.ReadWrite，才能在服务运行期间读到它写的行。
    #>
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path $Path)) { return '' }

    $stream = $null
    $reader = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        return $reader.ReadToEnd()
    }
    catch { return '' }
    finally {
        if ($reader) { $reader.Dispose() }
        elseif ($stream) { $stream.Dispose() }
    }
}

function Write-NewText {
    <#
        从已打开的日志文件读取 Position 之后的新增字节并回显，返回新的读取位置。
        以字节偏移增量读取，避免长任务中反复重读整个文件；只输出完整的行，
        把末尾未写完的半行留在下次读取，避免打印出被截断的内容。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$Position
    )

    if (-not (Test-Path $Path)) { return $Position }

    $stream = $null
    $reader = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )

        if ($stream.Length -le $Position) { return $Position }

        $stream.Seek($Position, [System.IO.SeekOrigin]::Begin) | Out-Null
        $buffer = New-Object byte[] ($stream.Length - $Position)
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) { return $Position }

        $chunk = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
        $lastNewline = $chunk.LastIndexOf("`n")
        if ($lastNewline -lt 0) {
            # 没有完整行，等待下一次读取。
            return $Position
        }

        $complete = $chunk.Substring(0, $lastNewline + 1)
        foreach ($line in ($complete -split "`r?`n")) {
            $trimmed = $line.Trim()
            if ($trimmed) { Write-Note $trimmed }
        }

        # 只用完整部分的字节数推进位置，半行留给下次。
        $consumed = [System.Text.Encoding]::UTF8.GetByteCount($complete)
        return ($Position + $consumed)
    }
    catch {
        return $Position
    }
    finally {
        if ($reader) { $reader.Dispose() }
        elseif ($stream) { $stream.Dispose() }
    }
}

function Write-Step    { param([string]$Message) Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok      { param([string]$Message) Write-Host "  OK  $Message" -ForegroundColor Green }
function Write-Note    { param([string]$Message) Write-Host "      $Message" -ForegroundColor DarkGray }
function Write-Warn2   { param([string]$Message) Write-Host "  !!  $Message" -ForegroundColor Yellow }
function Write-Fail    { param([string]$Message) Write-Host "  XX  $Message" -ForegroundColor Red }

function Test-InteractiveConsole {
    <#
        判断当前进程有没有一个真正能按键的控制台。

        为什么必须先判断而不能靠 try/catch 兜底：$Host.UI.RawUI.ReadKey 读的是
        控制台输入缓冲区，stdin 被重定向时它既不抛异常也不返回，而是**无限阻塞**。
        实测（powershell 5.1 与 pwsh 7 都是）stdin 指向空文件时会一直等下去，
        catch 里的回退分支永远不会执行，脚本就挂死了。
        计划任务、`|` 管道、IDE 输出窗口都可能触发这种情况。
    #>
    return (-not [Console]::IsInputRedirected)
}

function Test-HasProperty {
    <#
        对象上是否有某个属性。

        为什么需要：公共库开了 Set-StrictMode -Version Latest，读一个
        不存在的属性会直接抛异常而不是返回 $null。state.json 这类由用户
        或旧版本写出来的 JSON 经常缺字段，必须先判断再取值。
    #>
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $Object) { return $false }
    return (@($Object.PSObject.Properties.Name) -contains $Name)
}

function Read-MenuKey {
    <#
        读取单个按键，不需要回车。返回大写字符；非可打印键返回空串。

        真实控制台下用 $Host.UI.RawUI.ReadKey（5.1 和 7 都可用）；
        没有可按键的控制台时返回空串，由调用方决定退出。
        Read-Host 在这里也不能用：stdin 被重定向到空文件时它读到 EOF 后
        在部分宿主下同样不返回，所以宁可明确返回空串。
    #>
    param([string]$Prompt = '')

    if ($Prompt) { Write-Host $Prompt -NoNewline }

    if (-not (Test-InteractiveConsole)) { return '' }

    try {
        $key = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
        if ($null -eq $key) { return '' }
        if ($key.Character -and -not [char]::IsControl($key.Character)) {
            return ([string]$key.Character).ToUpperInvariant()
        }
        return ''
    }
    catch {
        return ''
    }
}

function Wait-AnyKey {
    <#
        等待任意键，不需要回车。没有可按键的控制台时直接跳过，不阻塞。
    #>
    param([string]$Prompt = '按任意键继续…')

    if ($Prompt) { Write-Host $Prompt -NoNewline -ForegroundColor DarkGray }

    if (-not (Test-InteractiveConsole)) {
        Write-Host ''
        return
    }

    try {
        $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
        Write-Host ''
    }
    catch { Write-Host '' }
}

function Read-ConfirmKey {
    <#
        单键确认，沿用菜单那套“不用回车”的手感。
        返回 'Y' 或 'N'；无法交互时返回 Default，让调用方决定怎么继续。
    #>
    param(
        [string]$Prompt = '确认吗？',
        [ValidateSet('Y', 'N')][string]$Default = 'N'
    )

    if (-not (Test-InteractiveConsole)) { return $Default }

    $hint = if ($Default -eq 'Y') { '[Y/n]' } else { '[y/N]' }
    Write-Host "$Prompt $hint " -NoNewline -ForegroundColor Yellow

    try {
        $key = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
        if ($null -eq $key) { Write-Host ''; return $Default }

        $ch = $key.Character
        Write-Host ''

        if (-not $ch -or [char]::IsControl($ch)) { return $Default }

        switch -Regex ([string]$ch) {
            '^[Yy]$' { return 'Y' }
            '^[Nn]$' { return 'N' }
            default  { return $Default }
        }
    }
    catch {
        Write-Host ''
        return $Default
    }
}

# ---------------------------------------------------------------------------
# 目录体积：进度条每秒采样一次，必须是毫秒级
# ---------------------------------------------------------------------------

function Initialize-DirectorySizeProbe {
    <#
        用 FindFirstFileEx 原生遍历统计目录体积。

        为什么不用 Get-ChildItem -Recurse：实测 4.2 万文件的 runtime 目录
        需要 6.6 秒，EnumerateFiles 要 15 秒。进度条每秒采样一次，用它们
        会自己把自己卡住，还和 npm 抢磁盘 IO——实测会明显拖慢安装。
        FindFirstFileEx 走同一份目录元数据，实测 0.7 秒，可以放进 1 秒节拍。

        类型只注册一次；重复 Add-Type 会因类型已存在而报错。
    #>
    if ('DshDirSize.Probe' -as [type]) { return }

    $cs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace DshDirSize
{
    public static class Probe
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct WIN32_FIND_DATA
        {
            public uint dwFileAttributes;
            public uint ftCreationTimeLow, ftCreationTimeHigh;
            public uint ftLastAccessTimeLow, ftLastAccessTimeHigh;
            public uint ftLastWriteTimeLow, ftLastWriteTimeHigh;
            public uint nFileSizeHigh;
            public uint nFileSizeLow;
            public uint dwReserved0;
            public uint dwReserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string cFileName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)]
            public string cAlternateFileName;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstFileEx(string lpFileName, int fInfoLevelId,
            out WIN32_FIND_DATA lpFindFileData, int fSearchOp, IntPtr lpSearchFilter, int dwAdditionalFlags);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool FindNextFile(IntPtr hFindFile, out WIN32_FIND_DATA lpFindFileData);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool FindClose(IntPtr hFindFile);

        private const int FindExInfoBasic = 1;
        private const int FindExSearchNameMatch = 0;
        private const int FIND_FIRST_EX_LARGE_FETCH = 2;
        private const uint FILE_ATTRIBUTE_DIRECTORY = 0x10;
        private const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x400;

        public static long DirectoryBytes(string root)
        {
            if (string.IsNullOrEmpty(root) || !System.IO.Directory.Exists(root)) return 0;
            long total = 0;
            var stack = new Stack<string>();
            stack.Push(root);
            while (stack.Count > 0)
            {
                string dir = stack.Pop();
                WIN32_FIND_DATA fd;
                IntPtr h = FindFirstFileEx(dir + "\\*", FindExInfoBasic, out fd,
                    FindExSearchNameMatch, IntPtr.Zero, FIND_FIRST_EX_LARGE_FETCH);
                if (h == IntPtr.Zero || h.ToInt64() == -1) continue;
                try
                {
                    do
                    {
                        if (fd.cFileName == "." || fd.cFileName == "..") continue;
                        if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0)
                        {
                            if ((fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
                            stack.Push(System.IO.Path.Combine(dir, fd.cFileName));
                        }
                        else
                        {
                            total += ((long)fd.nFileSizeHigh << 32) + (long)fd.nFileSizeLow;
                        }
                    }
                    while (FindNextFile(h, out fd));
                }
                finally { FindClose(h); }
            }
            return total;
        }
    }
}
'@

    Add-Type -TypeDefinition $cs -Language CSharp
}

function Get-DirectorySizeBytes {
    <#
        目录总字节数。目录不存在返回 0；原生探测不可用时退回 Get-ChildItem。
    #>
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return 0L }

    try {
        Initialize-DirectorySizeProbe
        return [long][DshDirSize.Probe]::DirectoryBytes($Path)
    }
    catch {
        # 受限环境（如禁用 Add-Type）下退回托管实现，慢但正确。
        $sum = 0L
        try {
            foreach ($f in [System.IO.Directory]::EnumerateFiles($Path, '*', [System.IO.SearchOption]::AllDirectories)) {
                try { $sum += (New-Object System.IO.FileInfo $f).Length } catch { }
            }
        }
        catch { }
        return $sum
    }
}

function Get-NpmCachePath {
    <#
        npm 的缓存目录。npm 先把 tarball 下到 _cacache，再解压到 prefix，
        所以下载阶段几乎只有 cache 在长，只看 runtime 会一直是 0%。

        优先问 npm 自己要（用户可能改过 .npmrc），失败则用默认位置。
    #>
    if ($script:__npmCachePath) { return $script:__npmCachePath }

    $fallback = Join-Path $env:LOCALAPPDATA 'npm-cache'
    $resolved = $fallback

    try {
        $stamp = [guid]::NewGuid().ToString('N')
        $out = Join-Path $script:DshLauncher.LogDir "npmcache-$stamp.txt"
        New-Item -ItemType Directory -Path $script:DshLauncher.LogDir -Force | Out-Null

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = '/c npm config get cache > "' + $out + '" 2>nul'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = (Get-Location).Path

        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        if ($p.Start()) {
            if ($p.WaitForExit(15000)) {
                $text = (Read-TextShared -Path $out).Trim()
                if ($text -and (Test-Path $text)) { $resolved = $text }
            }
            else {
                try { $p.Kill() } catch { }
            }
        }
        $p.Dispose()
        Remove-Item $out -Force -ErrorAction SilentlyContinue
    }
    catch { }

    if (-not (Test-Path $resolved)) { $resolved = $fallback }
    $script:__npmCachePath = $resolved
    return $resolved
}

function Write-ProgressBar {
    <#
        单行原地刷新的进度条。

        不用 Write-Progress：它在 5.1 下会占掉额外屏幕行，与 Write-Host
        输出交错时闪烁严重，而且关窗口时可能留下残影。这里用 \r 回到行首
        重写同一行，配合 Write-Host -NoNewline。

        -Percent 传 -1 表示进度未知，只显示已下载量。
    #>
    param(
        [Parameter(Mandatory)][int]$Percent,
        [string]$Detail = '',
        [int]$Width = 30
    )

    $p = [Math]::Max(0, [Math]::Min(100, $Percent))
    $filled = [int][Math]::Round($Width * $p / 100.0)
    $empty = $Width - $filled

    $bar = ('=' * $filled) + (' ' * $empty)
    if ($filled -gt 0 -and $filled -lt $Width) {
        # 进度头部用一个箭头，视觉上更像在前进。
        $bar = ('=' * ($filled - 1)) + '>' + (' ' * $empty)
    }

    $line = if ($Percent -lt 0) { "  [ $bar ]  $Detail" } else { "  [ $bar ]  {0,3}%  $Detail" -f $p }

    # 补空格清掉上一行的尾巴，否则缩短时会有残留字符。
    $pad = [Math]::Max(0, 78 - $line.Length)
    Write-Host ("`r" + $line + (' ' * $pad)) -NoNewline -ForegroundColor DarkGray
}

function ConvertTo-SplatArguments {
    <#
        把 "-Name [value] ..." 形式的字符串数组转成 splatting 用的 hashtable。

        为什么需要这一步：`& $script @Rest` 是数组 splatting，数组里每个元素都会
        被当成位置参数。-NoBrowser 会落到 start-dsh.ps1 的第一个位置参数 [int]$Port
        上，报“无法将值 -NoBrowser 转换为类型 System.Int32”。
        转成 hashtable 后按参数名绑定，命名参数才能保持命名。

        无法归属的裸值直接报错而不是静默丢弃——静默丢弃会让 -Port 3081 这种
        写错的形式看起来像成功执行了默认端口。
    #>
    param([string[]]$Arguments)

    $splat = @{}
    if (-not $Arguments -or $Arguments.Count -eq 0) { return $splat }

    $i = 0
    while ($i -lt $Arguments.Count) {
        $token = $Arguments[$i]

        if ($token -notlike '-*' -or $token.Length -le 1) {
            throw "无法识别的参数：$token（转发给子脚本的参数必须以 - 开头）"
        }

        $name = $token.Substring(1)

        # -Name:value 形式
        if ($name -match '^(?<key>[^:]+):(?<value>.*)$') {
            $splat[$Matches['key']] = $Matches['value']
            $i++
            continue
        }

        # 后面紧跟一个不以 - 开头的值，就当作它的值；否则视为开关
        $nextIsValue = ($i + 1 -lt $Arguments.Count) -and ($Arguments[$i + 1] -notlike '-*')
        if ($nextIsValue) {
            $splat[$name] = $Arguments[$i + 1]
            $i += 2
        }
        else {
            $splat[$name] = $true
            $i++
        }
    }

    return $splat
}

# ---------------------------------------------------------------------------
# semver：比较与范围匹配
# 只覆盖 DSH 实际声明的 forms（>= / ^ / ~ / 精确 / 通配 / || 组合）。
# ---------------------------------------------------------------------------

function ConvertTo-SemverParts {
    param([Parameter(Mandatory)][string]$Version)

    $v = $Version.Trim()
    if ($v.StartsWith('v') -or $v.StartsWith('V')) { $v = $v.Substring(1) }

    $m = [regex]::Match($v, '^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.\-]+))?(?:\+[0-9A-Za-z.\-]+)?$')
    if (-not $m.Success) { throw "无法解析版本号: '$Version'" }

    [pscustomobject]@{
        Major = [int]$m.Groups[1].Value
        Minor = [int]$m.Groups[2].Value
        Patch = [int]$m.Groups[3].Value
        Pre   = if ($m.Groups[4].Success) { $m.Groups[4].Value } else { '' }
    }
}

function Compare-Semver {
    param(
        [Parameter(Mandatory)][string]$Left,
        [Parameter(Mandatory)][string]$Right
    )

    $a = ConvertTo-SemverParts $Left
    $b = ConvertTo-SemverParts $Right

    foreach ($field in 'Major', 'Minor', 'Patch') {
        if ($a.$field -lt $b.$field) { return -1 }
        if ($a.$field -gt $b.$field) { return 1 }
    }

    # semver 规则：有预发布标识的版本小于同号的正式版。
    if ($a.Pre -eq $b.Pre) { return 0 }
    if ($a.Pre -eq '') { return 1 }
    if ($b.Pre -eq '') { return -1 }

    $pa = $a.Pre -split '\.'
    $pb = $b.Pre -split '\.'
    $count = [Math]::Max($pa.Count, $pb.Count)

    for ($i = 0; $i -lt $count; $i++) {
        if ($i -ge $pa.Count) { return -1 }
        if ($i -ge $pb.Count) { return 1 }

        $x = $pa[$i]
        $y = $pb[$i]
        $xIsNum = $x -match '^\d+$'
        $yIsNum = $y -match '^\d+$'

        if ($xIsNum -and $yIsNum) {
            if ([int]$x -lt [int]$y) { return -1 }
            if ([int]$x -gt [int]$y) { return 1 }
        }
        elseif ($xIsNum) { return -1 }   # 数字标识小于字母标识
        elseif ($yIsNum) { return 1 }
        else {
            $c = [string]::CompareOrdinal($x, $y)
            if ($c -lt 0) { return -1 }
            if ($c -gt 0) { return 1 }
        }
    }

    return 0
}

function Test-SemverComparator {
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Comparator
    )

    $c = $Comparator.Trim()
    if ([string]::IsNullOrWhiteSpace($c)) { return $true }
    if ($c -match '^[xX*]$') { return $true }

    $op = ''
    foreach ($candidate in @('>=', '<=', '>', '<', '=', '^', '~')) {
        if ($c.StartsWith($candidate)) {
            $op = $candidate
            $c = $c.Substring($candidate.Length).Trim()
            break
        }
    }

    # 形如 24.x / 24.22.x 的写法：按 [low, high) 处理。
    if ($c -match '[xX*]') {
        $nums = @()
        foreach ($piece in ($c -split '\.')) {
            if ($piece -match '^\d+$') { $nums += [int]$piece } else { break }
        }
        if ($nums.Count -eq 0) { return $true }

        $filled = @($nums + @(0, 0, 0))
        $low = "$($filled[0]).$($filled[1]).$($filled[2])"
        $high = "$([int]$nums[0] + 1).0.0"
        return ((Compare-Semver $Version $low) -ge 0) -and ((Compare-Semver $Version $high) -lt 0)
    }

    $parsed = ConvertTo-SemverParts $c

    switch ($op) {
        '>=' { return (Compare-Semver $Version $c) -ge 0 }
        '>'  { return (Compare-Semver $Version $c) -gt 0 }
        '<=' { return (Compare-Semver $Version $c) -le 0 }
        '<'  { return (Compare-Semver $Version $c) -lt 0 }
        '='  { return (Compare-Semver $Version $c) -eq 0 }
        '^'  {
            if ((Compare-Semver $Version $c) -lt 0) { return $false }
            if ($parsed.Major -gt 0) { $high = "$($parsed.Major + 1).0.0" }
            elseif ($parsed.Minor -gt 0) { $high = "0.$($parsed.Minor + 1).0" }
            else { $high = "0.0.$($parsed.Patch + 1)" }
            return (Compare-Semver $Version $high) -lt 0
        }
        '~'  {
            if ((Compare-Semver $Version $c) -lt 0) { return $false }
            $high = "$($parsed.Major).$($parsed.Minor + 1).0"
            return (Compare-Semver $Version $high) -lt 0
        }
        default { return (Compare-Semver $Version $c) -eq 0 }
    }
}

function Test-SemverSatisfies {
    param(
        [Parameter(Mandatory)][string]$Version,
        [string]$Range = ''
    )

    if ([string]::IsNullOrWhiteSpace($Range)) { return $true }

    foreach ($alternative in ($Range -split '\|\|')) {
        $tokens = @($alternative.Trim() -split '\s+' | Where-Object { $_ })
        if ($tokens.Count -eq 0) { continue }

        $allMatch = $true
        foreach ($token in $tokens) {
            if (-not (Test-SemverComparator -Version $Version -Comparator $token)) {
                $allMatch = $false
                break
            }
        }
        if ($allMatch) { return $true }
    }

    return $false
}

# ---------------------------------------------------------------------------
# npm 调用
# ---------------------------------------------------------------------------

# --- 进程树管理 -------------------------------------------------------------
#
# 为什么需要 Job 对象：npm 是 cmd.exe 派生的 node，node 再派生安装脚本。
# 只 Kill cmd.exe 不会带走 node——实测关掉窗口后 node 仍在后台把 600 MB
# 下完。把进程挂到带 KILL_ON_JOB_CLOSE 的 Job 上，PowerShell 进程一结束
# （关窗、崩溃、被杀），句柄关闭，整个进程树一起结束。

function Initialize-ProcessJobHelpers {
    if ('DshProcessJob.Job' -as [type]) { return }

    $cs = @'
using System;
using System.Runtime.InteropServices;

namespace DshProcessJob
{
    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    public static class Job
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(IntPtr hJob, int JobObjectInfoClass,
            IntPtr lpJobObjectInfo, uint cbJobObjectInfoLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool TerminateJobObject(IntPtr hJob, uint uExitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

        private const int JobObjectExtendedLimitInformation = 9;
        private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;
        private const uint PROCESS_SET_QUOTA = 0x0100;
        private const uint PROCESS_TERMINATE = 0x0001;

        public static IntPtr Create()
        {
            IntPtr h = CreateJobObject(IntPtr.Zero, null);
            if (h == IntPtr.Zero) return IntPtr.Zero;

            var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;

            int len = Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
            IntPtr buf = Marshal.AllocHGlobal(len);
            try
            {
                Marshal.StructureToPtr(info, buf, false);
                if (!SetInformationJobObject(h, JobObjectExtendedLimitInformation, buf, (uint)len))
                {
                    CloseHandle(h);
                    return IntPtr.Zero;
                }
            }
            finally { Marshal.FreeHGlobal(buf); }
            return h;
        }

        public static bool Assign(IntPtr job, int pid)
        {
            if (job == IntPtr.Zero) return false;
            IntPtr hp = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, false, pid);
            if (hp == IntPtr.Zero) return false;
            try { return AssignProcessToJobObject(job, hp); }
            finally { CloseHandle(hp); }
        }

        public static void Terminate(IntPtr job)
        {
            if (job == IntPtr.Zero) return;
            TerminateJobObject(job, 1);
        }

        public static void Close(IntPtr job)
        {
            if (job == IntPtr.Zero) return;
            CloseHandle(job);
        }
    }
}
'@

    Add-Type -TypeDefinition $cs -Language CSharp
}

function Test-CancelKeyPressed {
    <#
        非阻塞地看一眼有没有按下取消键。

        必须先用 Test-InteractiveConsole 判断：stdin 被重定向时
        [Console]::KeyAvailable 会抛 InvalidOperationException，
        而且按键永远不会到来。
    #>
    param([char]$Key = 'C')

    if (-not (Test-InteractiveConsole)) { return $false }

    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]$Key) { return $true }
        }
    }
    catch { return $false }

    return $false
}

function Invoke-NpmText {
    param(
        [Parameter(Mandatory)][string[]]$NpmArguments,
        [switch]$AllowFailure,
        # 只有长任务（npm install）才显示进度条，避免把 npm view 的 JSON 刷屏。
        [switch]$Stream,
        # 进度条要采样的目录。为空则不显示进度。
        [string]$WatchPath = '',
        # 额外要计入的目录（npm cache 等）。
        [string[]]$WatchExtra = @(),
        # 允许按 C 取消。
        [switch]$AllowCancel
    )

    <#
        用 .NET Process 直接启动 npm.cmd 并同步读出输出。
        为什么不用管道写法 `& npm ... 2>&1`：npm 的安装脚本会派生孙进程
        （node-gyp、prebuild 等），孙进程继承了 stdout 写端，PowerShell 的
        管道读取要等所有写端关闭，脚本就会永久卡在安装之后。
        为什么不用 Start-Process：Windows PowerShell 5.1 在带重定向时，
        -PassThru 返回对象的 ExitCode 可能为 $null，无法判定成败。

        取消：进程挂进带 KILL_ON_JOB_CLOSE 的 Job 对象。按 C 时 Terminate
        整个 Job；窗口被关掉时 PowerShell 进程消失、Job 句柄关闭，npm 与它
        派生的 node 一起结束——不会留在后台把 600 MB 下完。
    #>
    $stamp = [guid]::NewGuid().ToString('N')
    New-Item -ItemType Directory -Path $script:DshLauncher.LogDir -Force | Out-Null
    $outFile = Join-Path $script:DshLauncher.LogDir "npm-$stamp.out.log"
    $errFile = Join-Path $script:DshLauncher.LogDir "npm-$stamp.err.log"

    # 把参数拼成命令行，再由 cmd.exe 负责输出重定向。
    # 这样既避开 PowerShell 管道读取会被 npm 孙进程继承句柄拖住的问题，
    # 也避开 .NET 异步流回调（在 Windows PowerShell 5.1 下回调跑在独立
    # runspace，脚本块访问外部变量会让进程异常退出）。
    $argLine = (@($NpmArguments | ForEach-Object {
        if ($_ -match '\s' -and -not ($_ -match '^".*"$')) { '"' + $_ + '"' } else { $_ }
    }) -join ' ')

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'cmd.exe'
    $psi.Arguments = '/c npm ' + $argLine + ' > "' + $outFile + '" 2> "' + $errFile + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = (Get-Location).Path

    $process = $null
    $exitCode = $null
    $jobHandle = [IntPtr]::Zero
    $cancelled = $false
    try {
        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $psi
        if (-not $process.Start()) { throw '无法启动 npm。' }

        # 挂 Job 要在进程刚起来时做，晚了孙进程可能已经脱离。
        try {
            Initialize-ProcessJobHelpers
            $jobHandle = [DshProcessJob.Job]::Create()
            if ($jobHandle -ne [IntPtr]::Zero) {
                $null = [DshProcessJob.Job]::Assign($jobHandle, $process.Id)
            }
        }
        catch { $jobHandle = [IntPtr]::Zero }

        $deadline = (Get-Date).AddSeconds($script:DshLauncher.NpmTimeoutSeconds)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $outPos = 0L
        $errPos = 0L
        $budgetBytes = [long]$script:DshLauncher.InstallBudgetMB * 1MB
        $script:__lastBytes = $null
        $script:__lastSampleSec = -1

        $showProgress = $Stream -and $WatchPath

        # 基线：目录里原本就有的东西（旧 runtime 残留、cache 里的旧包）
        # 不能算进本次下载进度，否则一开局就显示几十个百分点。
        $baselineBytes = 0L
        if ($showProgress) {
            $baselineBytes = Get-DirectorySizeBytes -Path $WatchPath
            foreach ($extra in $WatchExtra) {
                if ($extra) { $baselineBytes += Get-DirectorySizeBytes -Path $extra }
            }
        }

        while (-not $process.HasExited) {
            if ((Get-Date) -gt $deadline) {
                if ($jobHandle -ne [IntPtr]::Zero) { try { [DshProcessJob.Job]::Terminate($jobHandle) } catch { } }
                try { $process.Kill() } catch { }
                throw "npm $($NpmArguments -join ' ') 超时（$($script:DshLauncher.NpmTimeoutSeconds) 秒）。"
            }

            if ($AllowCancel -and (Test-CancelKeyPressed -Key 'C')) {
                $cancelled = $true
                if ($jobHandle -ne [IntPtr]::Zero) { try { [DshProcessJob.Job]::Terminate($jobHandle) } catch { } }
                try { $process.Kill() } catch { }
                break
            }

            if ($showProgress) {
                # 采样本地已落盘体积，按 700 MB 折算。
                # 每 2 秒采一次：原生遍历实测约 0.75 秒，1 秒一次会有一半时间
                # 在扫盘，和 npm 抢 IO 反而拖慢安装。
                $tickSec = [int][math]::Floor($sw.Elapsed.TotalSeconds)
                if (($tickSec % 2) -eq 0 -and $tickSec -ne $script:__lastSampleSec) {
                    $script:__lastSampleSec = $tickSec

                    # npm 分两段写盘：先下到 cache，再解压到 prefix。
                    # 只量 prefix 会在整个下载阶段一直是 0%，所以两处都要算。
                    $bytes = Get-DirectorySizeBytes -Path $WatchPath
                    foreach ($extra in $WatchExtra) {
                        if ($extra) { $bytes += Get-DirectorySizeBytes -Path $extra }
                    }

                    # 只算本次新增的部分。
                    $delta = $bytes - $baselineBytes
                    if ($delta -lt 0) { $delta = 0 }
                    $script:__lastBytes = $delta
                }

                $bytes = if ($null -ne $script:__lastBytes) { $script:__lastBytes } else { 0 }
                $percent = if ($budgetBytes -gt 0) { [int][Math]::Floor($bytes * 100 / $budgetBytes) } else { -1 }
                if ($percent -gt 92) { $percent = 92 }   # 剩下的留给校验
                if ($percent -lt 0) { $percent = 0 }

                $mb = [math]::Round($bytes / 1MB)
                $ts = [timespan]::FromSeconds($tickSec).ToString('mm\:ss')
                Write-ProgressBar -Percent $percent -Detail ("{0} MB / {1} MB   已用时 {2}   按 C 取消" -f $mb, $script:DshLauncher.InstallBudgetMB, $ts)
            }
            elseif ($Stream) {
                # 没有可采样的目录时，退回增量回显 npm 输出。
                $outPos = Write-NewText -Path $outFile -Position $outPos
                $errPos = Write-NewText -Path $errFile -Position $errPos
            }

            Start-Sleep -Milliseconds 1000
        }

        if (-not $cancelled) {
            $process.WaitForExit()
            $exitCode = $process.ExitCode
        }

        if ($showProgress) {
            Write-Host ''
        }
        elseif ($Stream) {
            $null = Write-NewText -Path $outFile -Position $outPos
            $null = Write-NewText -Path $errFile -Position $errPos
            $total = [timespan]::FromSeconds([int][math]::Floor($sw.Elapsed.TotalSeconds)).ToString('mm\:ss')
            Write-Host "      安装结束，总耗时 $total" -ForegroundColor DarkGray
        }
    }
    finally {
        if ($process) { $process.Dispose() }
        if ($jobHandle -ne [IntPtr]::Zero) { try { [DshProcessJob.Job]::Close($jobHandle) } catch { } }
    }

    if ($cancelled) {
        Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
        throw '已取消安装。'
    }

    $outText = if (Test-Path $outFile) { Read-TextShared -Path $outFile } else { '' }
    $errText = if (Test-Path $errFile) { Read-TextShared -Path $errFile } else { '' }
    $text = (@($outText.Trim(), $errText.Trim()) | Where-Object { $_ }) -join "`n"

    Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue

    if ($null -eq $exitCode) { throw "npm $($NpmArguments -join ' ') 的退出码未知，无法判定成败。`n$text" }

    if ($exitCode -ne 0 -and -not $AllowFailure) {
        throw "npm $($NpmArguments -join ' ') 失败（退出码 $exitCode）：`n$text"
    }

    [pscustomobject]@{ Text = $text; ExitCode = $exitCode }
}

function Get-PublishedVersions {
    $result = Invoke-NpmText -NpmArguments @('view', $script:DshLauncher.Package, 'versions', '--json', '--loglevel=error')
    $versions = $result.Text | ConvertFrom-Json
    @($versions)
}

function Get-DistTags {
    $result = Invoke-NpmText -NpmArguments @('view', $script:DshLauncher.Package, 'dist-tags', '--json', '--loglevel=error')
    $result.Text | ConvertFrom-Json
}

function Get-VersionEngines {
    param([Parameter(Mandatory)][string]$Version)

    $spec = "$($script:DshLauncher.Package)@$Version"
    $result = Invoke-NpmText -NpmArguments @('view', $spec, 'engines', '--json', '--loglevel=error') -AllowFailure
    if ($result.ExitCode -ne 0) { return $null }

    try { $parsed = $result.Text | ConvertFrom-Json } catch { return $null }
    if (-not $parsed) { return $null }
    if ($parsed.PSObject.Properties.Name -contains 'node') { return $parsed.node }
    return $null
}

# ---------------------------------------------------------------------------
# Node 兼容性
# ---------------------------------------------------------------------------

function Get-LocalNodeVersion {
    $raw = (& node --version 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "找不到可用的 node，请先安装 Node.js。" }
    return ($raw -join '').Trim().TrimStart('v')
}

function Test-NodeCompatibility {
    param([string]$EnginesNodeRange)

    $nodeVersion = Get-LocalNodeVersion
    $compatible = $true
    if (-not [string]::IsNullOrWhiteSpace($EnginesNodeRange)) {
        $compatible = Test-SemverSatisfies -Version $nodeVersion -Range $EnginesNodeRange
    }

    [pscustomobject]@{
        NodeVersion = $nodeVersion
        Range       = $EnginesNodeRange
        Compatible  = $compatible
    }
}

# ---------------------------------------------------------------------------
# 首次安装：Node 与 npm 的准备工作
# ---------------------------------------------------------------------------

function Test-NodeInstalled {
    <#
        检查 PATH 上是否有可用的 node。
        注意不能只看 Get-Command：刚用 winget 装完 Node 后，当前进程的 PATH
        还是旧快照，需要重新读取注册表里的 PATH 才能看到。
    #>
    $node = Get-Command node -ErrorAction SilentlyContinue
    return [bool]$node
}

function Update-ProcessPath {
    <#
        winget 装完 Node 后，当前进程看不到新 PATH。
        从注册表重新拼一份 PATH 到本进程，免去“请重启终端”的麻烦。
    #>
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    $combined = @($machine, $user) | Where-Object { $_ }
    $env:Path = ($combined -join ';')
}

function Test-WingetAvailable {
    $w = Get-Command winget -ErrorAction SilentlyContinue
    return [bool]$w
}

function Install-NodeViaWinget {
    <#
        用 winget 安装 Node.js LTS。会触发 UAC 提权。
        成功后刷新本进程 PATH 并返回 node 版本；失败抛异常。
    #>
    Write-Step '安装 Node.js'

    if (-not (Test-WingetAvailable)) {
        throw @'
本机没有安装 Node.js，也找不到 winget，无法自动安装。

请手动安装 Node.js 后重新运行本脚本：
  https://nodejs.org/  （下载 LTS 版本即可）

安装完成后关闭本窗口，重新双击运行。
'@
    }

    Write-Note '使用 winget 安装 Node.js LTS，可能弹出管理员授权窗口'
    Write-Note '下载与安装需要几分钟，请耐心等待'

    # winget 是控制台程序，直接用 & 调用并实时继承输出即可；
    # 它不会像 npm 那样派生孙进程持有管道，因此不存在句柄挂起问题。
    & winget install --id OpenJS.NodeJS.LTS --accept-source-agreements --accept-package-agreements --silent --disable-interactivity 2>&1 |
        ForEach-Object { Write-Note ("$_".Trim()) }
    $code = $LASTEXITCODE

    # winget 在“已安装最新版”时返回非 0（0x8A150061），这不算失败。
    if ($code -ne 0) {
        Write-Warn2 "winget 退出码 $code，继续检查 node 是否可用"
    }

    # 刷新当前进程的 PATH，否则新装的 node 看不到。
    Update-ProcessPath

    if (-not (Test-NodeInstalled)) {
        throw @'
Node.js 安装后仍找不到 node 命令。

请关闭本窗口后重新双击运行本脚本；如果仍失败，请手动安装：
  https://nodejs.org/
'@
    }

    $version = Get-LocalNodeVersion
    Write-Ok "Node.js $version 就绪"
    return $version
}

function Initialize-NodeRuntime {
    <#
        确保有一个可用的 Node。没有就装。
        返回 node 版本字符串。
    #>
    if (Test-NodeInstalled) {
        try {
            return (Get-LocalNodeVersion)
        }
        catch {
            Write-Warn2 '检测到 node 命令但无法执行，尝试重新安装'
        }
    }

    return (Install-NodeViaWinget)
}


# ---------------------------------------------------------------------------
# 安装状态
# ---------------------------------------------------------------------------

function Get-DshBinPath {
    Join-Path $script:DshLauncher.Runtime 'node_modules\@deepseek-ai\dsh\lib\bin.js'
}

function Get-InstalledDshVersion {
    $manifest = Join-Path $script:DshLauncher.Runtime 'node_modules\@deepseek-ai\dsh\package.json'
    if (-not (Test-Path $manifest)) { return $null }
    try { return ((Get-Content $manifest -Raw -Encoding UTF8) | ConvertFrom-Json).version } catch { return $null }
}

function Get-DshState {
    if (-not (Test-Path $script:DshLauncher.StateFile)) { return $null }
    try { return ((Get-Content $script:DshLauncher.StateFile -Raw -Encoding UTF8) | ConvertFrom-Json) } catch { return $null }
}

function Save-DshState {
    param(
        [Parameter(Mandatory)][string]$Version,
        [string]$Channel = 'manual'
    )

    # 保留 state.json 里已有的其他字段（例如 shortcutCreated），
    # 否则每次更新版本都会把“快捷方式已创建过”的标记冲掉。
    $existing = Get-DshState
    $payload = [ordered]@{}
    if ($existing) {
        foreach ($p in $existing.PSObject.Properties) { $payload[$p.Name] = $p.Value }
    }
    $payload['version'] = $Version
    $payload['channel'] = $Channel
    $payload['updatedAt'] = (Get-Date).ToString('o')

    [pscustomobject]$payload | ConvertTo-Json | Set-Content -Path $script:DshLauncher.StateFile -Encoding UTF8
}

function Save-DshStateExtra {
    <#
        只往 state.json 里合并几个附属字段，不动版本记录。
    #>
    param([hashtable]$Extra)

    $existing = Get-DshState
    $payload = [ordered]@{}
    if ($existing) {
        foreach ($p in $existing.PSObject.Properties) { $payload[$p.Name] = $p.Value }
    }
    foreach ($k in $Extra.Keys) { $payload[$k] = $Extra[$k] }

    [pscustomobject]$payload | ConvertTo-Json | Set-Content -Path $script:DshLauncher.StateFile -Encoding UTF8
}

function Get-DshRunVersion {
    <#
        启动时实际要用的版本：优先 state.json 的记录，并与磁盘上的实际安装校验。

        注意：state.json 里可能没有 version 字段——比如用户只跑过一次
        （那时只写了 shortcutCreated），或者手工删过。公共库开了
        Set-StrictMode -Version Latest，直接读不存在的属性会抛异常，
        所以必须先判断属性存在再取。
    #>
    $state = Get-DshState
    $installed = Get-InstalledDshVersion

    if ($state -and (Test-HasProperty $state 'version')) {
        $stateVersion = [string]$state.version
        if ($stateVersion -and ($stateVersion -eq $installed)) { return $installed }
    }
    if ($installed) { return $installed }
    return $null
}

# ---------------------------------------------------------------------------
# 安装 / 升级
# ---------------------------------------------------------------------------

function Install-DshVersion {
    param(
        [Parameter(Mandatory)][string]$Version,
        [switch]$Quiet,
        # 允许按 C 取消安装。
        [switch]$AllowCancel
    )

    $runtime = $script:DshLauncher.Runtime
    New-Item -ItemType Directory -Path $runtime -Force | Out-Null

    $manifestPath = Join-Path $runtime 'package.json'
    if (-not (Test-Path $manifestPath)) {
        $seed = [pscustomobject]@{
            name    = 'dsh-launcher-runtime'
            private = $true
            version = '1.0.0'
        }
        $seed | ConvertTo-Json | Set-Content -Path $manifestPath -Encoding UTF8
    }

    $spec = "$($script:DshLauncher.Package)@$Version"
    if (-not $Quiet) { Write-Note "npm install --prefix runtime $spec" }

    # 提前把原生测速类型编译好。Add-Type 冷启动在 5.1 下要 3 秒多，
    # 放在进度条循环里会让第一秒卡住不动。先热身，循环里就只剩 0.7 秒的遍历。
    if (-not $Quiet) {
        try { Initialize-DirectorySizeProbe } catch { }
    }

    # npm 不提供下载体积，进度条按 InstallBudgetMB（700 MB）折算实际落盘大小。
    # 实测装完 runtime 约 620 MB，所以进度会自然停在 85~90%，剩下的留给校验。
    # 进度条同时看 runtime（解压落点）和 npm cache（下载落点），
    # 两者都算才覆盖“先下载、后解压”两个阶段。
    $watchArgs = @{}
    if (-not $Quiet) {
        $watchArgs['WatchPath'] = $runtime
        try { $watchArgs['WatchExtra'] = @(Get-NpmCachePath) } catch { }
    }

    # ----- 先给现有安装留一条后路 -----------------------------------------
    #
    # npm install 是原地覆盖 node_modules：下载到一半断网、磁盘满、用户按 C
    # 取消，都会留下一个装了一半的目录。那时旧版本已经被破坏，用户既没有
    # 新版本也没有旧版本，连 dsh 都起不来。
    #
    # 这里把现有 node_modules 改名成 node_modules.old（同盘改名，瞬间完成，
    # 不占额外空间），装完确认新版本可用了再删掉。任何一步失败就改回来。
    $nodeModules = Join-Path $runtime 'node_modules'
    $backupDir = Join-Path $runtime 'node_modules.old'
    $hadPrevious = Test-Path $nodeModules
    $backedUp = $false

    if ($hadPrevious) {
        try {
            if (Test-Path $backupDir) { Remove-Item $backupDir -Recurse -Force -ErrorAction Stop }
            Move-Item -LiteralPath $nodeModules -Destination $backupDir -Force -ErrorAction Stop
            $backedUp = $true
            if (-not $Quiet) { Write-Note '已保留当前安装用于回滚' }
        }
        catch {
            # 改名失败（多半是文件被占用，比如还有实例在跑）就放弃保护，
            # 但要说清楚后果，让用户决定是否继续。
            if (-not $Quiet) {
                Write-Warn2 "无法备份现有安装（可能被占用）：$($_.Exception.Message)"
                Write-Note '继续更新将直接覆盖，失败后无法自动回滚'
            }
        }
    }

    try {
        $result = Invoke-NpmText -NpmArguments @(
            'install', '--prefix', $runtime, $spec,
            '--no-save', '--no-audit', '--no-fund', '--loglevel=error'
        ) -Stream:(!$Quiet) -AllowCancel:$AllowCancel @watchArgs

        $installed = Get-InstalledDshVersion
        if (-not $installed) { throw '安装后仍读不到 DSH 版本，安装可能已失败。' }
        if ((Compare-Semver $installed $Version) -ne 0) {
            throw "安装版本不一致：期望 $Version，实际 $installed。"
        }
    }
    catch {
        $failure = $_

        # 安装失败：把旧安装还原回去，别让用户两手空空。
        if ($backedUp) {
            if (-not $Quiet) {
                Write-Warn2 '安装未成功，正在还原之前的版本…'
            }
            try {
                if (Test-Path $nodeModules) { Remove-Item $nodeModules -Recurse -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $backupDir -Destination $nodeModules -Force -ErrorAction Stop
                if (-not $Quiet) {
                    $restored = Get-InstalledDshVersion
                    Write-Ok "已还原到 $restored"
                }
            }
            catch {
                if (-not $Quiet) {
                    Write-Fail "还原失败，旧安装仍在 $backupDir，可手动改名回 node_modules"
                }
            }
        }

        throw $failure.Exception.Message
    }

    # 装好了：删掉备份，释放那几百 MB。
    if ($backedUp) {
        try { Remove-Item $backupDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }

    return $installed
}

function Get-VersionsNewestFirst {
    <#
        取全部已发布版本，按 semver 从新到旧排好。
        原来这段排序内联在 Get-LatestPublishedVersion 里，更新时要列全部
        新版本供用户挑，抽出来复用。
    #>
    $candidates = @(Get-PublishedVersions)
    if ($candidates.Count -eq 0) { return @() }

    # 去重后再排：npm 的 versions 偶尔会带重复项。
    $seen = @{}
    $unique = @()
    foreach ($v in $candidates) {
        if (-not $seen.ContainsKey($v)) { $seen[$v] = $true; $unique += $v }
    }

    # Sort-Object 是字符串排序（0.2.10 会排在 0.2.9 前面），
    # 这里用 Compare-Semver 做插入排序，n 只有几十，代价可忽略。
    $ordered = New-Object System.Collections.ArrayList
    foreach ($candidate in $unique) {
        $inserted = $false
        for ($i = 0; $i -lt $ordered.Count; $i++) {
            if ((Compare-Semver $candidate $ordered[$i]) -gt 0) {
                $ordered.Insert($i, $candidate) | Out-Null
                $inserted = $true
                break
            }
        }
        if (-not $inserted) { $ordered.Add($candidate) | Out-Null }
    }

    return @($ordered)
}

function Select-DshVersion {
    <#
        列出所有比当前版本新的已发布版本，让用户用单键选。

        标号规则沿用菜单手感：前 9 个用 1-9，之后用 A-Z（最多 35 个）。
        第一个选项就是最新版，直接按 1 即可；0 取消。
        返回选中的版本号；取消或无新版本返回 $null。

        返回 $null 的两种情况含义不同，调用方要靠 $script:LastSelectHadNewer
        区分：没有更新的版本，还是用户主动取消。
    #>
    param(
        [Parameter(Mandatory)][string]$CurrentVersion,
        [string]$NodeVersion = ''
    )

    $all = Get-VersionsNewestFirst
    if ($all.Count -eq 0) { throw 'npm 上没有取到任何已发布版本。' }

    # 只留比当前新的。
    $newer = @($all | Where-Object { (Compare-Semver $_ $CurrentVersion) -gt 0 })
    if ($newer.Count -eq 0) {
        $script:LastSelectHadNewer = $false
        return $null
    }
    $script:LastSelectHadNewer = $true

    if (-not $NodeVersion) {
        try { $NodeVersion = Get-LocalNodeVersion } catch { $NodeVersion = '' }
    }

    # 超过 35 个（9 数字 + 26 字母）截断，再多列表也看不完。
    $maxPick = 35
    $shown = @($newer | Select-Object -First $maxPick)

    $labels = @('1','2','3','4','5','6','7','8','9')
    # 注意不能写 ([char]'A'..[char]'Z')：PowerShell 会把 char 区间当成
    # ASCII 码数值区间，得到 "65666...90" 这样的数字串。
    # 必须显式按码点生成。
    for ($code = 65; $code -le 90; $code++) { $labels += [string][char]$code }

    Write-Host ''
    Write-Host '  可更新的版本（新的在前）' -ForegroundColor Cyan
    Write-Host ''

    # 这里刻意不逐个查 engines：每查一个版本就是一次 npm 往返，
    # 35 个版本要几十秒。改成选中之后再校验一次，只有不兼容时才会多花时间。
    for ($i = 0; $i -lt $shown.Count; $i++) {
        $v = $shown[$i]
        $label = $labels[$i]
        if ($i -eq 0) {
            Write-Host ("    [{0}]  ★ {1}  （最新）" -f $label, $v) -ForegroundColor Green
        }
        else {
            Write-Host ("    [{0}]    {1}" -f $label, $v) -ForegroundColor White
        }
    }

    if ($newer.Count -gt $shown.Count) {
        Write-Host "    …… 另有 $($newer.Count - $shown.Count) 个更旧的版本未列出" -ForegroundColor DarkGray
    }

    # 取消键不能和标号撞车：标号是 1-9 + A-Z，所以 Q 已经是第 26 个版本了。
    # 用 0 作为取消，并且单独列一行，避免被误认为「第 10 个」。
    $cancelKey = '0'
    Write-Host ''
    Write-Host "    [$cancelKey]    取消（不做任何改动）" -ForegroundColor DarkGray

    Write-Host ''
    Write-Host "    按对应字母/数字键选择，[$cancelKey] 取消" -ForegroundColor DarkGray
    Write-Host ''

    while ($true) {
        $choice = Read-MenuKey -Prompt '  请按键：'
        Write-Host ''

        if ([string]::IsNullOrEmpty($choice)) { return $null }   # 非交互环境，交给调用方
        if ($choice -eq $cancelKey) { return $null }

        $idx = [array]::IndexOf($labels, $choice)
        if ($idx -lt 0 -or $idx -ge $shown.Count) {
            Write-Warn2 "无效选项：$choice"
            continue
        }

        # 选中后才查一次 engines，避免为整张列表付几十次网络往返。
        $candidate = $shown[$idx]
        $engines = $null
        try { $engines = Get-VersionEngines -Version $candidate } catch { $engines = $null }

        if (-not [string]::IsNullOrWhiteSpace($engines) -and $NodeVersion) {
            if (-not (Test-SemverSatisfies -Version $NodeVersion -Range $engines)) {
                Write-Warn2 "$candidate 要求 node $engines，本机 Node $NodeVersion 不满足"
                Write-Note '换一个版本，或先升级 Node.js'
                continue
            }
        }

        return $candidate
    }
}

function Get-LatestPublishedVersion {
    <#
        在 npm 已发布版本里选“最新发行版”。
        -Channel auto   : 全部版本里最大的 semver（含预发布），即真正的最新发布
        -Channel latest : npm 的 latest dist-tag（通常为最近一个稳定线）
        -Channel next   : npm 的 next dist-tag
        -Channel alpha  : npm 的 alpha dist-tag
    #>
    param(
        [ValidateSet('auto', 'latest', 'next', 'alpha')]
        [string]$Channel = 'auto',
        [string]$NodeRange,
        [switch]$Force
    )

    if ($Channel -ne 'auto') {
        $tags = Get-DistTags
        $value = $tags.PSObject.Properties | Where-Object { $_.Name -eq $Channel } | Select-Object -First 1
        if (-not $value) { throw "npm 上没有 '$Channel' 这个 dist-tag。" }
        return [pscustomobject]@{ Version = $value.Value; Channel = $Channel }
    }

    $ordered = Get-VersionsNewestFirst
    if ($ordered.Count -eq 0) { throw "npm 上没有取到任何已发布版本。" }

    $skipped = @()
    foreach ($candidate in $ordered) {
        if ($Force -or [string]::IsNullOrWhiteSpace($NodeRange)) {
            return [pscustomobject]@{ Version = $candidate; Channel = 'auto'; Skipped = $skipped }
        }
        $engines = Get-VersionEngines -Version $candidate
        if ([string]::IsNullOrWhiteSpace($engines)) {
            return [pscustomobject]@{ Version = $candidate; Channel = 'auto'; Skipped = $skipped }
        }
        $nodeVersion = Get-LocalNodeVersion
        if (Test-SemverSatisfies -Version $nodeVersion -Range $engines) {
            return [pscustomobject]@{ Version = $candidate; Channel = 'auto'; Skipped = $skipped }
        }
        $skipped += "$candidate (要求 node $engines)"
    }

    throw "没有找到与本机 Node 兼容的版本。被跳过的版本：$($skipped -join '; ')"
}

function Install-DshIfMissing {
    <#
        首次运行的安装入口：没有可用 DSH 就自动装一个。
        返回装好的版本；已存在则直接返回现有版本。

        -Quiet 用于菜单启动时静默检查，避免已安装时还刷一堆输出。
        -Yes 跳过“是否安装”的确认（用于已确认过的命令行场景）。
    #>
    param(
        [switch]$Quiet,
        [switch]$Yes
    )

    $existing = Get-DshRunVersion
    if ($existing) {
        if (-not $Quiet) { Write-Ok "已安装 $existing" }
        return $existing
    }

    if (-not $Quiet) {
        Write-Warn2 '未检测到已安装的 DSH'
    }

    # 首次安装要下载约 600 MB，必须先问一句再动手。
    if (-not $Yes) {
        $answer = Read-ConfirmKey -Prompt "  是否现在下载并安装 DSH？" -Default 'Y'
        if ($answer -ne 'Y') {
            Write-Note '已取消安装。'
            throw '用户取消了首次安装。'
        }
    }

    # 先确保 Node 可用
    $nodeVersion = Initialize-NodeRuntime
    if (-not $Quiet) { Write-Ok "Node.js $nodeVersion" }

    # 再解析一个与本机 Node 兼容的最新版本
    if (-not $Quiet) { Write-Step '解析最新版本' }
    $latest = Get-LatestPublishedVersion -Channel 'auto'
    if (-not $Quiet) {
        Write-Ok "最新版本 $($latest.Version)"
        foreach ($skip in @($latest.Skipped)) {
            if ($skip) { Write-Note "跳过 $skip" }
        }
    }

    $engines = Get-VersionEngines -Version $latest.Version
    if (-not [string]::IsNullOrWhiteSpace($engines)) {
        $check = Test-NodeCompatibility -EnginesNodeRange $engines
        if (-not $check.Compatible) {
            throw "本机 Node $($check.NodeVersion) 不满足 $($latest.Version) 要求的 '$engines'。请先升级 Node.js。"
        }
    }

    $version = Install-DshVersion -Version $latest.Version -Quiet:$Quiet
    Save-DshState -Version $version -Channel $latest.Channel

    if (-not $Quiet) { Write-Ok "已安装 $version" }
    return $version
}

# ---------------------------------------------------------------------------
# 端口与进程
# ---------------------------------------------------------------------------

function Get-ListeningMap {
    <#
        返回「监听端口 -> PID」的映射表。

        为什么用 netstat 而不是 Get-NetTCPConnection：后者走 CIM/WMI，
        在某些环境（受限会话、CIM 服务异常）下会直接抛「无法从客户端中访问
        CIM 资源」，整个状态查询就废了。netstat 是纯控制台命令，只要系统
        能联网就一定能跑。

        也不用管道读它：沙箱/受限环境里子进程管道会被拦，改为 cmd 重定向到
        临时文件再读，和 npm 调用是同一套思路。
    #>
    $map = @{}
    $tmp = Join-Path $script:DshLauncher.LogDir ("netstat-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".txt")

    try {
        New-Item -ItemType Directory -Path $script:DshLauncher.LogDir -Force | Out-Null

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = '/c netstat -ano -p TCP > "' + $tmp + '" 2>nul'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = (Get-Location).Path

        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        if ($p.Start()) {
            if (-not $p.WaitForExit(20000)) { try { $p.Kill() } catch { } }
        }
        $p.Dispose()

        foreach ($line in (Read-TextShared -Path $tmp) -split "`r?`n") {
            # 形如：  TCP    127.0.0.1:3080    0.0.0.0:0    LISTENING    6724
            if ($line -notmatch 'LISTENING\s+(\d+)\s*$') { continue }
            $procId = [int]$Matches[1]
            if ($line -match '(\d+\.\d+\.\d+\.\d+|\*|\[::\]):(\d+)\s') {
                $port = [int]$Matches[2]
                if (-not $map.ContainsKey($port)) { $map[$port] = $procId }
            }
        }
    }
    catch { }
    finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }

    return $map
}

function Get-DshInstanceRegistryPath {
    <#
        实例登记文件放在用户数据目录下（不是启动器目录），
        这样多个实例目录共用同一份登记，互相看得见。
    #>
    $base = $env:DSH_HOME
    if ([string]::IsNullOrWhiteSpace($base)) { $base = Join-Path $env:USERPROFILE '.dsh' }
    return (Join-Path $base 'launcher-instances.json')
}

function Get-DshInstanceRegistry {
    <#
        读实例登记表：我们启动过的 dsh web 的 PID、端口、目录。

        为什么需要它：判断「这个 PID 是不是 DSH」最准的是命令行，但命令行
        依赖 CIM，某些环境下拿不到。自己启动的实例有记录，查表即可，
        不需要任何系统接口。

        读失败一律返回空数组，不影响主流程。
    #>
    $path = Get-DshInstanceRegistryPath
    if (-not (Test-Path $path)) { return @() }

    try {
        $raw = Read-TextShared -Path $path
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $data = $raw | ConvertFrom-Json
        return @($data)
    }
    catch { return @() }
}

function Save-DshInstanceRegistry {
    <#
        写实例登记表，顺便清掉已经不存在的 PID。
        进程被杀后残留的记录会让下次判断出错，所以每次写入都做一次清理。

        注意不能给 $Entries 加 [Parameter(Mandatory)]：Mandatory 对集合类型
        会拒绝空集合，而「停掉最后一个实例」时传进来的正好是空数组，
        会抛 "无法将自变量绑定到参数 'Entries'，因为它是空集合"。
        空数组在这里是合法输入，表示「一条都不剩」。
    #>
    param([array]$Entries = @())

    $path = Get-DshInstanceRegistryPath
    $listening = Get-ListeningMap

    $alive = @()
    foreach ($e in @($Entries)) {
        if (-not $e) { continue }
        $pid_ = 0
        if ($e.PSObject.Properties.Name -contains 'ProcessId') { $pid_ = [int]$e.ProcessId }
        if ($pid_ -le 0) { continue }

        # 存活判定用「是否还在监听端口」，不用 Get-Process。
        #
        # 原因：实测在受限环境里 Get-Process -Id 对明明活着的进程会返回
        # 空（进程还在监听端口，Get-Process 却查不到），拿它判生死会把
        # 正在跑的实例误删。端口监听表来自 netstat，与进程 API 无关，可靠。
        #
        # 刚登记的条目给一个宽限期：进程刚起来可能还没开始监听，
        # 这时不能判死。
        $startedAt = $null
        if ($e.PSObject.Properties.Name -contains 'StartedAt') {
            try { $startedAt = [datetime]::Parse([string]$e.StartedAt) } catch { $startedAt = $null }
        }
        $isFresh = $startedAt -and ((Get-Date) - $startedAt).TotalSeconds -lt 60

        $port = 0
        if ($e.PSObject.Properties.Name -contains 'Port') { $port = [int]$e.Port }

        # 三种情况都保留：
        #   1. 端口还由这个 PID 监听（活着）
        #   2. 刚登记不久（可能还没开始监听）
        #   3. 端口根本没人监听，但也无法确认它死了 —— 宁可多留一条，
        #      下次启动时 Register-DshInstance 会按 PID 覆盖，不会堆积。
        # 只有「端口被别的 PID 占着」才能确定这个实例已经不在了。
        $portTakenByOther = ($port -gt 0) -and $listening.ContainsKey($port) -and ($listening[$port] -ne $pid_)
        $stillListening = ($port -gt 0) -and $listening.ContainsKey($port) -and ($listening[$port] -eq $pid_)

        if ($stillListening -or $isFresh -or (-not $portTakenByOther)) { $alive += $e }
    }

    try {
        $dir = Split-Path $path -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ($alive.Count -eq 0) {
            Remove-Item $path -Force -ErrorAction SilentlyContinue
        }
        else {
            ConvertTo-Json -InputObject @($alive) -Depth 5 | Set-Content -Path $path -Encoding UTF8
        }
    }
    catch { }
}

function Register-DshInstance {
    <#
        启动成功后登记一个实例。

        #>
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [Parameter(Mandatory)][int]$Port,
        # 参数名不能叫 Home：$HOME 是只读自动变量，变量名不区分大小写，
        # 绑定 -Home 会直接报 "Cannot overwrite variable Home"。
        [string]$LauncherHome = '',
        [string]$DshHome = ''
    )

    $entries = @(Get-DshInstanceRegistry | Where-Object { $_.ProcessId -ne $ProcessId })
    $entries += [pscustomobject]@{
        ProcessId = $ProcessId
        Port      = $Port
        Home      = $LauncherHome
        DshHome   = $DshHome
        StartedAt = (Get-Date).ToString('o')
    }
    Save-DshInstanceRegistry -Entries $entries
}

function Unregister-DshInstance {
    <#
        停止成功后移除登记。
    #>
    param([Parameter(Mandatory)][int]$ProcessId)

    # 移除后可能一条都不剩，$entries 会是空数组。
    # Save-DshInstanceRegistry 的参数已不是 Mandatory，接受空数组
    # （语义是「一条都不剩」，会删掉登记文件）。
    $entries = @(Get-DshInstanceRegistry | Where-Object { $_.ProcessId -ne $ProcessId })
    Save-DshInstanceRegistry -Entries $entries
}

function Get-ProcessCommandLine {
    <#
        取进程命令行，用来判断它是不是 DSH。

        优先 CIM（最准）；CIM 不可用时退回 PowerShell 的 Path 属性，
        只能拿到可执行文件路径，判定会宽松一些——宁可漏判成“不是 DSH”
        而拒绝终止，也不能误杀用户的别的程序。
    #>
    param([Parameter(Mandatory)][int]$ProcessId)

    try {
        $info = Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction Stop
        if ($info -and $info.CommandLine) { return [string]$info.CommandLine }
    }
    catch { }

    try {
        $p = Get-Process -Id $ProcessId -ErrorAction Stop
        return [string]$p.Path
    }
    catch { }

    return ''
}

function Test-DshCommandLine {
    <#
        命令行是否属于一个 dsh web 实例。
        同时要求出现 dsh 标识与 web/bin.js 入口，避免把 dsh 的其它子命令
        或恰好名字里带 dsh 的程序当成服务进程。
    #>
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
    return ($CommandLine -match 'dsh' -and $CommandLine -match '(web|lib[\\/]bin\.js|@deepseek-ai[\\/]dsh)')
}

function Get-DshInstances {
    <#
        枚举本机所有正在运行的 DSH Web 实例。

        多开之后同时可能有好几个，所以这里返回列表而不是单个。
        每个实例带上端口、PID、命令行，调用方据此显示和终止。
    #>
    $map = Get-ListeningMap
    if ($map.Count -eq 0) { return @() }

    # 我们启动过的实例有记录，优先用它判断归属。
    # 这条路径不依赖 CIM/命令行，在受限环境里也能认出自己的实例。
    $registry = Get-DshInstanceRegistry

    $instances = @()
    $seen = @{}

    foreach ($port in ($map.Keys | Sort-Object)) {
        $procId = $map[$port]
        if ($seen.ContainsKey($procId)) {
            # 同一个进程监听多个端口（DSH 会开 inspector 端口），
            # 归并到主实例上，只把端口追加进去。
            $existing = $instances | Where-Object { $_.ProcessId -eq $procId } | Select-Object -First 1
            if ($existing) { $existing.Ports += $port }
            continue
        }

        $cmdLine = Get-ProcessCommandLine -ProcessId $procId
        $registered = $registry | Where-Object { $_.ProcessId -eq $procId } | Select-Object -First 1
        $isDsh = (Test-DshCommandLine -CommandLine $cmdLine) -or [bool]$registered
        if (-not $isDsh) { continue }

        $seen[$procId] = $true
        $name = ''
        try { $name = (Get-Process -Id $procId -ErrorAction Stop).ProcessName } catch { $name = 'node' }

        $startTime = $null
        $memoryMb = 0
        try {
            $pr = Get-Process -Id $procId -ErrorAction Stop
            $startTime = $pr.StartTime
            $memoryMb = [math]::Round($pr.WorkingSet64 / 1MB)
        }
        catch { }

        $instances += [pscustomobject]@{
            ProcessId   = $procId
            Name        = $name
            Ports       = @($port)
            Port        = $port
            CommandLine = $cmdLine
            Home        = if ($registered) { $registered.Home } else { '' }
            Registered  = [bool]$registered
            StartTime   = $startTime
            MemoryMb    = $memoryMb
            IsDsh       = $true
        }
    }

    return @($instances | Sort-Object -Property Port)
}

function Get-PortOwner {
    <#
        单个端口的占用者。端口空闲返回 $null。
        保留这个轻量接口给只需要判断“端口有没有被占”的调用方。
    #>
    param([Parameter(Mandatory)][int]$Port)

    $map = Get-ListeningMap
    if (-not $map.ContainsKey($Port)) { return $null }

    $procId = $map[$Port]
    $cmdLine = Get-ProcessCommandLine -ProcessId $procId

    $name = ''
    try { $name = (Get-Process -Id $procId -ErrorAction Stop).ProcessName } catch { $name = '未知' }

    [pscustomobject]@{
        ProcessId   = $procId
        Name        = $name
        CommandLine = $cmdLine
        IsDsh       = (Test-DshCommandLine -CommandLine $cmdLine)
    }
}

function Test-PortFree {
    <#
        端口是否可用。先看 netstat 的监听表，再实际 connect 一次兜底
        （有些程序监听在别的地址族上，netstat 的 -p TCP 可能漏掉）。
    #>
    param([Parameter(Mandatory)][int]$Port)

    $map = Get-ListeningMap
    if ($map.ContainsKey($Port)) { return $false }

    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $client.Connect('127.0.0.1', $Port)
        return $false
    }
    catch { return $true }
    finally { if ($client) { $client.Close() } }
}

function Find-FreePort {
    <#
        从起始端口往后找第一个空闲端口，用于多开。
        找到 $MaxTries 个都还占着就放弃，避免无限循环。
    #>
    param(
        [Parameter(Mandatory)][int]$StartPort,
        [int]$MaxTries = 20
    )

    for ($i = 0; $i -lt $MaxTries; $i++) {
        $candidate = $StartPort + $i
        if (Test-PortFree -Port $candidate) { return $candidate }
    }

    return 0
}

function Stop-DshProcess {
    <#
        按 PID 精确终止一个 DSH 实例。

        多开之后不能再「按端口停」——同一个端口可能属于任意一个实例，
        而且终止一个不该影响其他实例。这里只认 PID。
    #>
    param([Parameter(Mandatory)][int]$ProcessId)

    # 两条路证明它确实是我们的实例，任一成立即可：
    #   1. 命令行里带 dsh web 标识（需要 CIM）
    #   2. 是我们自己登记过的 PID（不需要任何系统接口）
    $cmdLine = Get-ProcessCommandLine -ProcessId $ProcessId
    $registered = @(Get-DshInstanceRegistry | Where-Object { $_.ProcessId -eq $ProcessId }).Count -gt 0
    if (-not (Test-DshCommandLine -CommandLine $cmdLine) -and -not $registered) {
        throw "PID $ProcessId 看起来不是 DSH 进程，已停止操作以免误杀。"
    }

    try {
        Stop-Process -Id $ProcessId -Force -ErrorAction Stop
    }
    catch {
        throw "无法停止 PID $ProcessId：$($_.Exception.Message)"
    }

    # 从登记表里移除，避免残留记录影响下次判断。
    # 这一步失败不能影响「停止成功」的判定——进程已经停了，登记表只是
    # 辅助信息，下次写入时会自然清理掉。
    try { Unregister-DshInstance -ProcessId $ProcessId } catch { }

    # 等进程真正消失。
    # 判据同样不用 Get-Process（受限环境下对活进程也可能返回空），
    # 而是看 netstat 里还有没有这个 PID 在监听。
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 200
        $map = Get-ListeningMap
        $stillThere = @($map.Values | Where-Object { $_ -eq $ProcessId }).Count -gt 0
        if (-not $stillThere) { return $true }
    }

    throw "PID $ProcessId 在停止后仍然存在。"
}


# ---------------------------------------------------------------------------
# 启动服务
# ---------------------------------------------------------------------------

function Start-DshWebServer {
    <#
        以分离进程启动 dsh web，轮询 stdout 直到拿到带 token 的 URL。
        返回 URL 与进程对象；进程不会随本脚本退出而结束。
    #>
    param(
        [Parameter(Mandatory)][string]$BinPath,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Workspace,
        [string]$DshHome = '',
        [int]$WaitSeconds = 90
    )

    New-Item -ItemType Directory -Path $script:DshLauncher.LogDir -Force | Out-Null
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $stdoutLog = Join-Path $script:DshLauncher.LogDir "dsh-web-$stamp.log"
    $stderrLog = Join-Path $script:DshLauncher.LogDir "dsh-web-$stamp.err.log"

    $nodeExe = (Get-Command node -ErrorAction Stop).Source

    $startArgs = @{
        FilePath               = $nodeExe
        ArgumentList           = @("`"$BinPath`"", 'web', '--no-open', '--port', "$Port")
        WorkingDirectory       = $Workspace
        RedirectStandardOutput = $stdoutLog
        RedirectStandardError  = $stderrLog
        WindowStyle            = 'Hidden'
        PassThru               = $true
    }

    # Start-Process 没法给子进程单独设环境变量，但子进程会继承父进程的。
    # 这里临时改本进程的 DSH_HOME，启动后立刻还原，效果一样且不碰
    # BeginOutputReadLine（那个在 5.1 下会让进程静默退出，见 CONTRIBUTING）。
    $previousDshHome = $env:DSH_HOME
    $hadPreviousDshHome = Test-Path Env:\DSH_HOME
    try {
        if (-not [string]::IsNullOrWhiteSpace($DshHome)) {
            $env:DSH_HOME = $DshHome
        }
        $process = Start-Process @startArgs
    }
    finally {
        if ($hadPreviousDshHome) { $env:DSH_HOME = $previousDshHome }
        else { Remove-Item Env:\DSH_HOME -ErrorAction SilentlyContinue }
    }

    Write-Note "日志: $stdoutLog"

    $url = $null
    $deadline = (Get-Date).AddSeconds($WaitSeconds)

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400

        if (Test-Path $stdoutLog) {
            $text = Read-TextShared -Path $stdoutLog
            $match = [regex]::Match($text, 'dsh web:\s*(http://\S+)')
            if ($match.Success) { $url = $match.Groups[1].Value; break }
        }

        if ($process.HasExited) { break }
    }

    if (-not $url) {
        $detail = ''
        if (Test-Path $stderrLog) {
            $detail = (Read-TextShared -Path $stderrLog).Trim()
        }
        if (-not $detail -and (Test-Path $stdoutLog)) {
            $detail = (Read-TextShared -Path $stdoutLog).Trim()
        }
        $exited = if ($process.HasExited) { "（进程已退出，退出码 $($process.ExitCode)）" } else { '（进程仍在运行但未输出 URL）' }
        throw "启动 dsh web 失败 $exited`n$detail"
    }

    [pscustomobject]@{
        Url        = $url
        Process    = $process
        StdoutLog  = $stdoutLog
        StderrLog  = $stderrLog
    }
}

function Get-DshHomeChoices {
    <#
        算出可用的数据目录策略。

        DSH 自己的规则是：显式配置 > $DSH_HOME > ~\.dsh。
        多开时用户可能希望每个实例用独立的会话/插件配置，也可能希望共用，
        所以两种都提供，启动时让用户选。
    #>
    $shared = Join-Path $env:USERPROFILE '.dsh'
    $isolated = Join-Path $script:DshLauncher.Home '.dsh'

    return @(
        [pscustomobject]@{
            Key   = 'S'
            Mode  = 'shared'
            Label = '共用'
            Path  = $shared
            Desc  = '所有实例共享会话与插件配置（默认）'
        },
        [pscustomobject]@{
            Key   = 'I'
            Mode  = 'isolated'
            Label = '独立'
            Path  = $isolated
            Desc  = "只给当前目录用，适合多开做隔离测试"
        }
    )
}

function Select-DshHome {
    <#
        启动时询问数据目录策略。非交互或 -Yes 时返回共用（保持原行为）。
        返回选中的路径；空串表示不设 DSH_HOME，交给 DSH 自己决定。
    #>
    param([switch]$Yes, [string]$Preferred = '')

    if ($Yes -or -not (Test-InteractiveConsole)) { return '' }

    $choices = Get-DshHomeChoices

    # 只有在“多开场景”下才值得问：要么已经跑着别的实例，要么当前目录
    # 本身就是 -a…-z 实例目录。单实例首次启动保持原来的静默行为，
    # 不给用户凭空加一步。
    $isInstanceDir = ((Split-Path $script:DshLauncher.Home -Leaf) -match '-[a-z]$')
    $hasOtherInstances = (@(Get-DshInstances).Count -gt 0)
    if (-not $isInstanceDir -and -not $hasOtherInstances) { return '' }

    Write-Host ''
    Write-Host '  数据目录' -ForegroundColor Cyan
    Write-Host ''
    foreach ($c in $choices) {
        Write-Host ("    [{0}]  {1}：{2}" -f $c.Key, $c.Label, $c.Path) -ForegroundColor White
        Write-Host ("         {0}" -f $c.Desc) -ForegroundColor DarkGray
    }
    Write-Host ''
    Write-Host '    按字母键选择，[回车] 用共用' -ForegroundColor DarkGray

    while ($true) {
        $choice = Read-MenuKey -Prompt '  请按键：'
        Write-Host ''

        if ([string]::IsNullOrEmpty($choice)) { return '' }

        foreach ($c in $choices) {
            if ($choice -eq $c.Key) {
                if ($c.Mode -eq 'isolated') {
                    if (-not (Test-Path $c.Path)) {
                        New-Item -ItemType Directory -Path $c.Path -Force | Out-Null
                    }
                    Write-Ok "使用独立数据目录 $($c.Path)"
                    return $c.Path
                }
                Write-Ok '使用共用数据目录'
                return ''
            }
        }

        Write-Warn2 "无效选项：$choice（可用 S / I）"
    }
}

function Open-DshUrl {
    param([Parameter(Mandatory)][string]$Url)

    try {
        Start-Process $Url | Out-Null
        return $true
    }
    catch {
        Write-Warn2 "无法自动打开浏览器：$($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# 启动器自身：桌面快捷方式
# ---------------------------------------------------------------------------

function Test-LauncherAtRecommendedHome {
    <#
        当前是不是在推荐位置运行。

        “推荐位置”现在是一个家族：dsh-launcher、dsh-launcher-a …
        dsh-launcher-z，用于多开。只要在这个家族里就不再迁移。
    #>
    $home_ = $script:DshLauncher.Home
    if (Test-SamePath $home_ $script:DshLauncher.RecommendedHome) { return $true }

    $parent = Split-Path $script:DshLauncher.RecommendedHome -Parent
    if (-not (Test-SamePath (Split-Path $home_ -Parent) $parent)) { return $false }

    return ((Split-Path $home_ -Leaf) -match '^dsh-launcher(-[a-z])?$')
}

function Get-ExistingLauncherHomes {
    <#
        列出文档目录下所有已存在的启动器目录（含 -a … -z 后缀）。
        用于目录冲突时让用户选择“用现有的”还是“新建一个”。
    #>
    $parent = Split-Path $script:DshLauncher.RecommendedHome -Parent
    if (-not (Test-Path $parent)) { return @() }

    $result = @()
    try {
        foreach ($dir in [System.IO.Directory]::GetDirectories($parent)) {
            $leaf = Split-Path $dir -Leaf
            if ($leaf -notmatch '^dsh-launcher(-[a-z])?$') { continue }
            if (-not (Test-Path (Join-Path $dir 'dsh-common.ps1'))) { continue }

            $ver = ''
            try {
                $text = [System.IO.File]::ReadAllText((Join-Path $dir 'dsh-common.ps1'), [System.Text.Encoding]::UTF8)
                $m = [regex]::Match($text, "Version\s*=\s*'([0-9]+\.[0-9]+\.[0-9]+[^']*)'")
                if ($m.Success) { $ver = $m.Groups[1].Value }
            }
            catch { }

            $hasRuntime = Test-Path (Join-Path $dir 'runtime\node_modules\@deepseek-ai\dsh\package.json')
            $result += [pscustomobject]@{
                Path       = $dir
                Name       = $leaf
                Version    = $ver
                HasRuntime = $hasRuntime
            }
        }
    }
    catch { }

    return @($result | Sort-Object -Property Name)
}

function Get-NextLauncherHome {
    <#
        找一个还没被占用的实例目录名：dsh-launcher-a、-b … -z。
        全占了返回空串，由调用方决定怎么办。
    #>
    $parent = Split-Path $script:DshLauncher.RecommendedHome -Parent
    for ($code = 97; $code -le 122; $code++) {
        $suffix = [string][char]$code
        $candidate = Join-Path $parent ("dsh-launcher-$suffix")
        if (-not (Test-Path $candidate)) { return $candidate }
    }
    return ''
}

function Copy-LauncherFiles {
    <#
        把受管脚本从 $Source 复制到 $Target。
        只碰脚本，绝不动 runtime / logs / workspace / state.json。
        返回成功复制的文件数。
    #>
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Target
    )

    if (-not (Test-Path $Target)) { New-Item -ItemType Directory -Path $Target -Force | Out-Null }

    $copied = 0
    foreach ($name in $script:LauncherManagedFiles) {
        $src = Join-Path $Source $name
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { continue }
        Copy-Item -LiteralPath $src -Destination (Join-Path $Target $name) -Force -ErrorAction Stop
        $copied++
    }
    return $copied
}

function Test-LauncherHomeUsable {
    <#
        目录里四个关键文件都在，才算一个能跑的启动器目录。
    #>
    param([Parameter(Mandatory)][string]$Path)

    foreach ($name in @('dsh-common.ps1', 'dsh-launcher.ps1', 'dsh-launcher.cmd', 'start-dsh.ps1')) {
        if (-not (Test-Path (Join-Path $Path $name))) { return $false }
    }
    return $true
}

function Select-LauncherHome {
    <#
        决定这次从哪个目录跑。

        场景（用户要的多开）：
          * 已经在 dsh-launcher / dsh-launcher-x 里 -> 就地不动。
          * 目标目录不存在 -> 直接建过去。
          * 目标已存在 -> 问用户：用现有的更新，还是新建 dsh-launcher-a/b/... 装一个。

        返回值：
          [pscustomobject]@{ Path; Action; Cleanup }
          Path 为空表示放弃迁移，就地继续。
          Action: none / moved / reuse / new
    #>
    param([switch]$Quiet, [switch]$Yes)

    $result = [pscustomobject]@{ Path = ''; Action = 'none'; Cleanup = $false }

    if (Test-LauncherAtRecommendedHome) { return $result }

    $source = $script:DshLauncher.Home
    $primary = $script:DshLauncher.RecommendedHome

    # 源目录在目标里面（或反之）时搬了会自己套自己。
    if ($primary.StartsWith($source.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $result }

    # ----- 目标不存在：直接搬过去 -----
    if (-not (Test-Path $primary)) {
        if (-not $Quiet) {
            Write-Step '迁移到固定位置'
            Write-Note "从 $source"
            Write-Note "到 $primary"
        }
        try {
            $n = Copy-LauncherFiles -Source $source -Target $primary
            if ($n -eq 0 -or -not (Test-LauncherHomeUsable -Path $primary)) {
                if (-not $Quiet) { Write-Warn2 '迁移未完成，就地继续' }
                return $result
            }
            $result.Path = $primary
            $result.Action = 'moved'
            $result.Cleanup = $true
            if (-not $Quiet) { Write-Ok "已迁移 $n 个脚本文件" }
            return $result
        }
        catch {
            if (-not $Quiet) { Write-Warn2 "迁移失败，就地继续：$($_.Exception.Message)" }
            return $result
        }
    }

    # ----- 目标已存在：让用户选 -----
    $existing = Get-ExistingLauncherHomes
    $primaryInfo = $existing | Where-Object { Test-SamePath $_.Path $primary } | Select-Object -First 1
    $primaryVersion = if ($primaryInfo) { $primaryInfo.Version } else { '' }

    if (-not $Quiet) {
        Write-Host ''
        Write-Host '  检测到已有启动器目录' -ForegroundColor Cyan
        Write-Host ''
        foreach ($e in $existing) {
            $mark = if (Test-SamePath $e.Path $primary) { '（主目录）' } else { '' }
            $rt = if ($e.HasRuntime) { '已装 DSH' } else { '未装 DSH' }
            $verText = if ($e.Version) { $e.Version } else { '?' }
            Write-Host ("    {0,-18} v{1,-10} {2} {3}" -f $e.Name, $verText, $rt, $mark) -ForegroundColor White
        }
        Write-Host ''
    }

    # -Yes 或非交互时按默认走：目标版本不低就用它，否则覆盖。
    if ($Yes -or -not (Test-InteractiveConsole)) {
        $cmp = if ($primaryVersion) { Compare-Semver $primaryVersion $script:DshLauncher.Version } else { -1 }
        if ($cmp -ge 0) {
            if (-not $Quiet) { Write-Ok "沿用现有目录（v$primaryVersion）" }
            $result.Path = $primary
            $result.Action = 'reuse'
            return $result
        }
        try {
            $n = Copy-LauncherFiles -Source $source -Target $primary
            if ($n -gt 0 -and (Test-LauncherHomeUsable -Path $primary)) {
                if (-not $Quiet) { Write-Ok "已用当前版本覆盖 $n 个脚本文件" }
                $result.Path = $primary
                $result.Action = 'moved'
                $result.Cleanup = $true
            }
        }
        catch {
            if (-not $Quiet) { Write-Warn2 "覆盖失败，就地继续：$($_.Exception.Message)" }
        }
        return $result
    }

    Write-Host '    [U] 用现有目录更新    [N] 新建实例目录    [Q] 取消迁移' -ForegroundColor DarkGray
    Write-Host ''

    while ($true) {
        $choice = Read-MenuKey -Prompt '  请按键：'
        Write-Host ''
        if ([string]::IsNullOrEmpty($choice)) { return $result }

        if ($choice -eq 'Q') {
            Write-Note '已取消迁移，就地继续。'
            return $result
        }

        if ($choice -eq 'U') {
            $cmp = if ($primaryVersion) { Compare-Semver $primaryVersion $script:DshLauncher.Version } else { -1 }
            if ($cmp -ge 0) {
                Write-Ok "沿用现有目录（v$primaryVersion，不低于当前）"
                $result.Path = $primary
                $result.Action = 'reuse'
                return $result
            }
            try {
                $n = Copy-LauncherFiles -Source $source -Target $primary
                if ($n -gt 0 -and (Test-LauncherHomeUsable -Path $primary)) {
                    Write-Ok "已更新 $n 个脚本文件到现有目录"
                    $result.Path = $primary
                    $result.Action = 'moved'
                    $result.Cleanup = $true
                }
                else {
                    Write-Warn2 '更新未完成，就地继续'
                }
            }
            catch { Write-Warn2 "更新失败：$($_.Exception.Message)" }
            return $result
        }

        if ($choice -eq 'N') {
            $newHome = Get-NextLauncherHome
            if (-not $newHome) {
                Write-Warn2 'dsh-launcher-a 到 -z 都被占用了，无法再新建'
                continue
            }
            try {
                $n = Copy-LauncherFiles -Source $source -Target $newHome
                if ($n -eq 0 -or -not (Test-LauncherHomeUsable -Path $newHome)) {
                    Write-Warn2 '新建目录未完成，就地继续'
                    return $result
                }
                Write-Ok "已新建实例目录 $(Split-Path $newHome -Leaf)"
                $result.Path = $newHome
                $result.Action = 'new'
                $result.Cleanup = $true
            }
            catch { Write-Warn2 "新建失败：$($_.Exception.Message)" }
            return $result
        }

        Write-Warn2 "无效选项：$choice（可用 U / N / Q）"
    }
}

function Get-DesktopShortcutName {
    <#
        快捷方式名字。

        主目录（dsh-launcher）用「DSH 工具箱」；实例目录（-a…-z）带后缀，
        否则多开时几个目录会抢同一个 .lnk，最后一个覆盖前面所有的。
    #>
    $leaf = Split-Path $script:DshLauncher.Home -Leaf
    if ($leaf -match '^dsh-launcher-([a-z])$') {
        return "$($script:DshLauncher.ShortcutName) ($($Matches[1]))"
    }
    return $script:DshLauncher.ShortcutName
}

function Get-DesktopShortcutPath {
    <#
        桌面路径必须用 GetFolderPath 取，不能用 $env:USERPROFILE\Desktop 拼。
        桌面被 OneDrive 接管时注册表里的路径会指向 OneDrive\Desktop，
        拼出来的路径在用户眼里根本不存在。
    #>
    $desktop = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($desktop)) { return '' }
    return (Join-Path $desktop ((Get-DesktopShortcutName) + '.lnk'))
}

function Test-SamePath {
    param([string]$A, [string]$B)
    if ([string]::IsNullOrWhiteSpace($A) -or [string]::IsNullOrWhiteSpace($B)) { return $false }
    return ($A.TrimEnd('\') -ieq $B.TrimEnd('\'))
}

function Ensure-DesktopShortcut {
    <#
        确保桌面上有一个指向本目录的快捷方式。每次启动都调用，可重复执行。

        返回状态字符串，供调用方决定是否提示：
          exists         已存在且指向正确，什么都没做
          created        新建成功
          fixed          存在但指向错了（目录被搬过），已修正
          missing-entry  本目录没有 dsh-launcher.cmd，建了也用不了
          no-desktop     取不到桌面路径
          failed         创建/修正失败

        和 v1.2.1 及以前的区别：以前用户删掉快捷方式后就再也不会补
        （靠 state.json 里的 shortcutCreated 标记判断「用户主动删的」）。
        现在每次启动都检测，删了就补回来——用户要的是「一直有」，
        而不是「只建一次」。
    #>
    param([switch]$Quiet)

    $target = Join-Path $script:DshLauncher.Home 'dsh-launcher.cmd'
    if (-not (Test-Path $target)) { return 'missing-entry' }

    try { $lnkPath = Get-DesktopShortcutPath } catch { return 'no-desktop' }
    if ([string]::IsNullOrWhiteSpace($lnkPath)) { return 'no-desktop' }

    # 已存在：确认指向对不对。指错了（目录被整体搬走过）就修正。
    if (Test-Path $lnkPath) {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $existing = $shell.CreateShortcut($lnkPath)
            if (Test-SamePath $existing.TargetPath $target) { return 'exists' }
        }
        catch { }

        try {
            $shell = New-Object -ComObject WScript.Shell
            $lnk = $shell.CreateShortcut($lnkPath)
            $lnk.TargetPath = $target
            $lnk.WorkingDirectory = $script:DshLauncher.Home
            $lnk.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
            $lnk.Description = Get-DesktopShortcutName
            $lnk.Save()
            if (-not $Quiet) { Write-Ok '桌面快捷方式指向已更新' }
            return 'fixed'
        }
        catch { return 'failed' }
    }

    # 不存在：建一个。每次启动都会走到这里检查一次。
    try {
        $shell = New-Object -ComObject WScript.Shell
        $lnk = $shell.CreateShortcut($lnkPath)
        $lnk.TargetPath = $target
        $lnk.WorkingDirectory = $script:DshLauncher.Home
        $lnk.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
        $lnk.Description = Get-DesktopShortcutName
        $lnk.Save()

        Save-DshStateExtra -Extra @{ shortcutCreated = $true }
        if (-not $Quiet) { Write-Ok "已在桌面创建快捷方式：$(Get-DesktopShortcutName)" }
        return 'created'
    }
    catch {
        if (-not $Quiet) { Write-Warn2 "创建桌面快捷方式失败：$($_.Exception.Message)" }
        return 'failed'
    }
}

function Unblock-LauncherFiles {
    <#
        从浏览器/GitHub 下载的 zip 解压出来的文件带“来自其他计算机”标记（MOTW），
        双击 .cmd 会被 SmartScreen 拦。这里对脚本目录下的文件静默解除锁定。
    #>
    param([switch]$Quiet)

    try { $items = Get-ChildItem -Path $script:DshLauncher.Home -File -ErrorAction SilentlyContinue } catch { return 0 }
    $count = 0
    foreach ($item in $items) {
        if ($item.Extension -notin @('.ps1', '.cmd', '.bat', '.md')) { continue }
        try {
            $zone = Get-Content -LiteralPath $item.FullName -Stream Zone.Identifier -ErrorAction SilentlyContinue
            if ($zone) {
                Unblock-File -LiteralPath $item.FullName -ErrorAction SilentlyContinue
                $count++
            }
        }
        catch { }
    }

    if ($count -gt 0 -and -not $Quiet) { Write-Note "已解除 $count 个文件的下载锁定" }
    return $count
}

function Invoke-LauncherRelocate {
    <#
        迁移入口：需要的话把启动器搬到 文档\dsh-launcher（或 -a…-z 实例目录），
        然后在**同一个进程里**接续执行，不中断。

        为什么可以原地接续而不是重启：dot-source 时 $PSScriptRoot 指向被加载
        脚本自身的位置（已实测）。所以搬完之后重新 dot-source 新位置的
        dsh-common.ps1，$script:DshLauncher 里所有路径就会重新按新目录算出来，
        当前进程直接接着往下跑即可。

        这解决了 v1.1.0 的问题：那时迁移完会起一个新的 cmd 进程就退出，
        用户看到窗口一闪、或者原窗口报错中断。

        返回 $true 表示「路径已切换，调用方应当**继续**执行」（不是退出）。
        返回 $false 表示没搬家，照常继续。
    #>
    param(
        [switch]$Quiet,
        [switch]$Yes
    )

    $decision = Select-LauncherHome -Quiet:$Quiet -Yes:$Yes
    if (-not $decision.Path) { return $false }

    $target = $decision.Path
    $commonPath = Join-Path $target 'dsh-common.ps1'
    if (-not (Test-Path $commonPath)) {
        if (-not $Quiet) { Write-Warn2 "新位置缺少 dsh-common.ps1，就地继续" }
        return $false
    }

    # 源目录先不删，切换完之后再处理。
    #
    # 为什么不能现在删：当前进程的工作目录就在源目录里（用户双击 .cmd 时
    # cmd 的 cwd 是脚本所在目录），Windows 不允许删除正被作为工作目录的
    # 文件夹，实测会报 "because it is in use"。所以先记下来，等切换完成、
    # 把工作目录挪走之后再删。
    $cleanupSource = ''
    if ($decision.Cleanup) {
        $candidate = $script:DshLauncher.Home
        if (-not (Test-SamePath $candidate $target) -and (Test-Path $candidate)) {
            $cleanupSource = $candidate
        }
    }

    # 重新加载新位置的公共库：$PSScriptRoot 会变成新目录，
    # $script:DshLauncher 等路径常量全部重新计算。
    try {
        . $commonPath
    }
    catch {
        if (-not $Quiet) { Write-Warn2 "切换到新位置失败，就地继续：$($_.Exception.Message)" }
        return $false
    }

    if (-not $Quiet) {
        Write-Ok "当前目录已切换到 $target"
    }

    # 切换完成后清理源目录：先把工作目录挪开，否则删不掉。
    if ($cleanupSource) {
        try {
            $currentLocation = (Get-Location).Path
            if ($currentLocation.StartsWith($cleanupSource.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -or
                (Test-SamePath $currentLocation $cleanupSource)) {
                Set-Location $target
            }
            Remove-Item -LiteralPath $cleanupSource -Recurse -Force -ErrorAction Stop
            if (-not $Quiet) { Write-Note "已清理源目录 $cleanupSource" }
        }
        catch {
            if (-not $Quiet) {
                Write-Warn2 "源目录未能自动删除（可能仍被占用），可手动删除：$cleanupSource"
            }
        }
    }

    return $true
}

# ---------------------------------------------------------------------------
# 启动器自身：版本与自更新
# ---------------------------------------------------------------------------

$script:LauncherManagedFiles = @(
    'dsh-launcher.cmd',
    'dsh-launcher.ps1',
    'dsh-common.ps1',
    'start-dsh.ps1',
    'status-dsh.ps1',
    'update-dsh.ps1',
    'stop-dsh.ps1',
    'build-release.ps1',
    'README.md',
    'CHANGELOG.md',
    'CONTRIBUTING.md',
    'LICENSE'
)

function Test-LauncherUpdateConfigured {
    return (-not [string]::IsNullOrWhiteSpace($script:DshLauncher.RepoOwner))
}

function Get-LauncherLatestRelease {
    <#
        取发布的启动器最新 release。未配置仓库时返回 $null。
        只读 GitHub 的公开 API，失败一律返回 $null 而不是抛异常——
        更新检查失败不该阻断主流程。
    #>
    param([switch]$AllowFailure)

    if (-not (Test-LauncherUpdateConfigured)) { return $null }

    $uri = "https://api.github.com/repos/$($script:DshLauncher.RepoOwner)/$($script:DshLauncher.RepoName)/releases/latest"
    try {
        $headers = @{
            'User-Agent' = 'dsh-launcher'
            'Accept'     = 'application/vnd.github+json'
        }
        $release = Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 20 -ErrorAction Stop
        $tag = [string]$release.tag_name
        if ($tag -match '^v?(.+)$') { $version = $Matches[1] } else { return $null }

        [pscustomobject]@{
            Version  = $version
            Tag      = $tag
            HtmlUrl  = [string]$release.html_url
            Assets   = @($release.assets)
        }
    }
    catch {
        if ($AllowFailure) { return $null }
        throw "查询启动器最新版本失败：$($_.Exception.Message)"
    }
}

function Get-LauncherAssetUrl {
    <#
        从 release 资产里挑源码包。约定命名为 *-src.zip。
    #>
    param([Parameter(Mandatory)]$Release)

    $asset = @($Release.Assets) | Where-Object { $_.name -like '*-src.zip' } | Select-Object -First 1
    if (-not $asset) {
        throw "release $($Release.Tag) 里没有 *-src.zip 资产，无法更新。"
    }
    return $asset.browser_download_url
}

function Invoke-LauncherApplyPackage {
    <#
        把一个已下载的启动器源码包应用到当前目录。

        拆成独立函数有两个原因：一是下载与应用关注点不同；二是这样
        可以用本地 zip 单独验证“解压-校验-备份-覆盖-回滚”这条最容易出事的路径，
        不必依赖网络和真实 release。

        回滚策略：先全量备份受管文件到 backup\<当前版本>\，覆盖阶段任何异常
        都从备份还原。备份目录保留不删，用户手动回退时也用得上。
    #>
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [string]$ExpectedVersion = ''
    )

    $current = $script:DshLauncher.Version
    $stage = Join-Path $env:TEMP ("dsh-launcher-stage-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $backupRoot = Join-Path $script:DshLauncher.Home "backup\$current"

    # 只有真的动过文件才允许回滚。否则一旦 backup\ 里留着更早的备份，
    # 一个在校验阶段就被拒绝的坏包会把当前正常的版本倒退回旧备份。
    $wroteAnything = $false

    try {
        # ----- 解压 -------------------------------------------------------
        Write-Step '解压'
        New-Item -ItemType Directory -Path $stage -Force | Out-Null
        Expand-Archive -LiteralPath $ZipPath -DestinationPath $stage -Force -ErrorAction Stop

        # GitHub 源码包会多包一层 <repo>-<version>\ 目录。
        $root = $stage
        $sub = @(Get-ChildItem -Path $stage -Directory -ErrorAction SilentlyContinue)
        if ($sub.Count -eq 1 -and -not (Test-Path (Join-Path $stage 'dsh-common.ps1'))) {
            $root = $sub[0].FullName
        }

        $verify = Join-Path $root 'dsh-common.ps1'
        if (-not (Test-Path $verify)) {
            throw '下载包里找不到 dsh-common.ps1，包结构不对，已放弃更新（未改动任何文件）。'
        }
        Write-Ok '包结构校验通过'

        # ----- 备份 -------------------------------------------------------
        Write-Step '备份当前版本'
        New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
        $backedUp = 0
        $backupFailed = @()
        foreach ($name in $script:LauncherManagedFiles) {
            $src = Join-Path $script:DshLauncher.Home $name
            if (-not (Test-Path $src -PathType Leaf)) { continue }
            try {
                Copy-Item -LiteralPath $src -Destination (Join-Path $backupRoot $name) -Force -ErrorAction Stop
                $backedUp++
            }
            catch {
                # 单个文件备份失败不该阻断整个更新——那会让“有文件被占用”
                # 变成“连更新都做不了”。记下来，写入阶段再自然暴露。
                $backupFailed += $name
            }
        }
        Write-Ok "已备份 $backedUp 个文件到 backup\$current"
        if ($backupFailed.Count -gt 0) {
            Write-Warn2 "以下文件未能备份：$($backupFailed -join ', ')"
        }

        # 一个都没备份成功就不能往下走，否则出错时无从回滚。
        if ($backedUp -eq 0) {
            throw '备份阶段一个文件都没成功，放弃更新。'
        }

        # ----- 覆盖 -------------------------------------------------------
        Write-Step '写入新版本'
        $written = 0
        foreach ($name in $script:LauncherManagedFiles) {
            $from = Join-Path $root $name
            if (-not (Test-Path $from)) { continue }
            $wroteAnything = $true
            Copy-Item -LiteralPath $from -Destination (Join-Path $script:DshLauncher.Home $name) -Force
            $written++
        }
        if ($written -eq 0) { throw '新版本里没有可写入的文件。' }
        Write-Ok "已更新 $written 个文件"

        # 新来的文件同样可能带下载锁定
        $null = Unblock-LauncherFiles -Quiet

        Write-Host ''
        Write-Host '  启动器已更新' -ForegroundColor Green
        if ($ExpectedVersion) {
            Write-Host "  版本: $current -> $ExpectedVersion"
        }
        else {
            Write-Host "  旧版本: $current"
        }
        Write-Host ''
        Write-Note '重新打开启动器即可使用新版本。'
        return 0
    }
    catch {
        Write-Fail $_.Exception.Message

        if (-not $wroteAnything) {
            Write-Note '没有写入任何文件，无需回滚。'
            return 1
        }

        if (Test-Path $backupRoot) {
            Write-Step '回滚'
            $restored = 0
            foreach ($name in $script:LauncherManagedFiles) {
                $bak = Join-Path $backupRoot $name
                if (Test-Path $bak) {
                    try {
                        Copy-Item -LiteralPath $bak -Destination (Join-Path $script:DshLauncher.Home $name) -Force -ErrorAction Stop
                        $restored++
                    }
                    catch { }
                }
            }
            if ($restored -gt 0) { Write-Ok "已回滚 $restored 个文件" }
            else { Write-Warn2 '备份目录为空，未能回滚，请从 GitHub 重新下载。' }
        }
        else {
            Write-Warn2 "找不到备份目录 backup\$current，未能回滚。"
        }
        return 1
    }
    finally {
        Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-LauncherUpdate {
    <#
        从 GitHub 下载启动器源码包并覆盖脚本文件。

        为什么可以自更新：PowerShell 启动时把整个 .ps1 读进内存再执行，
        运行期间改文件不会影响正在跑的这一份。覆盖 .cmd 后当前进程的命令
        提示符不受影响，下次双击才用新文件。
    #>
    param([switch]$Check, [switch]$Force)

    Write-Step '检查启动器更新'

    if (-not (Test-LauncherUpdateConfigured)) {
        Write-Warn2 '这个构建没有配置发布仓库（RepoOwner 为空），跳过自更新。'
        Write-Note '从 GitHub 发布页手动下载新版本覆盖即可。'
        return 0
    }

    $current = $script:DshLauncher.Version
    Write-Note "当前启动器版本 $current"

    try { $release = Get-LauncherLatestRelease } catch {
        Write-Fail $_.Exception.Message
        return 1
    }
    if (-not $release) {
        Write-Warn2 '取不到最新发布信息（网络或仓库不可达）'
        return 1
    }

    Write-Ok "最新启动器版本 $($release.Version)"

    $cmp = Compare-Semver $release.Version $current
    if ($cmp -le 0 -and -not $Force) {
        Write-Host ''
        Write-Host '  启动器已是最新' -ForegroundColor Green
        Write-Host ''
        return 0
    }

    if ($Check) {
        Write-Host ''
        Write-Host '  发现新版本（-Check 模式，未下载）' -ForegroundColor Yellow
        Write-Host "  当前: $current"
        Write-Host "  最新: $($release.Version)"
        Write-Host ''
        return 0
    }

    $url = Get-LauncherAssetUrl -Release $release
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $zipPath = Join-Path $env:TEMP "dsh-launcher-$($release.Version)-$stamp.zip"

    try {
        Write-Step '下载新版本'
        $oldProgress = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'
        try {
            Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -TimeoutSec 120 -ErrorAction Stop
        }
        finally { $ProgressPreference = $oldProgress }

        $sizeKb = [math]::Round((Get-Item $zipPath).Length / 1KB, 1)
        Write-Ok "已下载 $sizeKb KB"
    }
    catch {
        Write-Fail "下载失败：$($_.Exception.Message)"
        Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
        return 1
    }

    try {
        return (Invoke-LauncherApplyPackage -ZipPath $zipPath -ExpectedVersion $release.Version)
    }
    finally {
        Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
    }
}
