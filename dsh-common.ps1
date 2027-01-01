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

# 启动时那次更新检查的结果。菜单每次按键都会重画，绝不能每次都去联网，
# 所以查一次存这里，Show-Menu 只读缓存。
$script:__updateCheck = $null

# Select-DshVersion 的返回状态：用来区分「没有更新的版本」和「用户主动取消」，
# 这两种情况都返回 $null，但提示语完全不同。
$script:LastSelectHadNewer = $true

# DSH 版本清单（package.json）的进程内缓存。菜单每次重画、启动检查、状态
# 查询都会问一次当前版本，这里记住「文件最后写入时间 -> 版本号」，
# 时间没变就直接用缓存，不读盘。
$script:__versionCache = @{}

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
    # 注意：这里**故意没有**下载体积预算。
    #
    # npm 不提供下载总量，而它写盘是两段式：先把 tarball 落进 _cacache（压缩态），
    # 再解压到 prefix（膨胀后）。实测同一版本压缩态 182 MB、解压后 635 MB，
    # 膨胀比 3.5 倍，两段相加再除一个常数分母得不到任何有意义的东西：
    # 分母取 700 MB 时，下载阶段只能爬到 26%，解压阶段直接冲到 92% 顶格。
    # 所以进度只报「已落盘多少字节」，不报百分比，也就不需要这个常数。
    # dsh web 的启动目录，决定新会话默认落在哪个工作区。
    DefaultWorkspace = $script:ResolvedWorkspace
    # 推荐安装位置（仅用于提示与文档，不参与实际路径计算）。
    RecommendedHome = $script:RecommendedHome

    # 启动器自身的信息（与 DSH 版本无关）。
    Version = '2.4.1'
    # 历史列表记住多少个"以前用过的版本"供回退。每个只占一行 JSON，
    # 留 10 个足够覆盖一次不满意的大更新，又不至于把 state.json 撑大。
    # 注意：这里只记版本号，不保留每个版本的安装文件。本机只缓存紧邻
    # 当前版本的上一版（runtime\previous），更早的版本回退时从 npm 拉取。
    VersionHistoryLimit = 10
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
        回显日志新增的完整行（进度条模式下 npm 输出的增量显示）。
        读取逻辑在 Get-NewCompleteLines，这里只负责打印。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$Position
    )

    $result = Get-NewCompleteLines -Path $Path -Position $Position
    if ($result.Text) {
        foreach ($line in ($result.Text -split "`r?`n")) {
            $trimmed = $line.Trim()
            if ($trimmed) { Write-Note $trimmed }
        }
    }
    return $result.Position
}

function Get-NewCompleteLines {
    <#
        从日志文件读取 Position 之后的完整行，返回文本与新读取位置。
        以字节偏移增量读取，避免长任务中反复重读整个文件；只返回完整的行，
        把末尾未写完的半行留在下次读取，避免打印出被截断的内容。

        Write-NewText（回显）与 Start-DshWebServer（增量找 URL）共用这条
        读取路径：后者以前每 400 ms 把整个日志从头读一遍，而 DSH 启动阶段
        的输出可达几十 MB，等于把同一份文件反复读了上百次。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$Position
    )

    if (-not (Test-Path $Path)) { return [pscustomobject]@{ Text = ''; Position = $Position } }

    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )

        if ($stream.Length -le $Position) { return [pscustomobject]@{ Text = ''; Position = $Position } }

        $stream.Seek($Position, [System.IO.SeekOrigin]::Begin) | Out-Null
        $buffer = New-Object byte[] ($stream.Length - $Position)
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) { return [pscustomobject]@{ Text = ''; Position = $Position } }

        $chunk = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
        $lastNewline = $chunk.LastIndexOf("`n")
        if ($lastNewline -lt 0) {
            # 没有完整行，等待下一次读取。
            return [pscustomobject]@{ Text = ''; Position = $Position }
        }

        $complete = $chunk.Substring(0, $lastNewline + 1)

        # 只用完整部分的字节数推进位置，半行留给下次。
        $consumed = [System.Text.Encoding]::UTF8.GetByteCount($complete)
        return [pscustomobject]@{ Text = $complete; Position = ($Position + $consumed) }
    }
    catch {
        return [pscustomobject]@{ Text = ''; Position = $Position }
    }
    finally {
        if ($stream) { $stream.Dispose() }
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

function Test-IsElevated {
    <#
        当前进程是否以管理员（提升后的令牌）运行。

        为什么不能用组员身份判断：UAC 下即使是 Administrators 组成员，
        默认令牌也是「已过滤」的未提升令牌，必须检查令牌里的角色。
    #>
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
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
        返回 npm 用来存放下载产物（tarball）的目录：<cache>\_cacache。

        npm 先把 tarball 下到 _cacache，再解压到 prefix，所以下载阶段几乎
        只有 _cacache 在长，只看 runtime 会是 0。

        为什么不再返回整个 cache 根：根目录下还有 _npx（npx 自己的安装区，
        实测 1.2 GB）和 _prebuilds、_logs。这些和 npm install 无关，用户在
        另一个窗口跑 npx 时会让计数器的数字无故上涨。基线虽然扣过一次，
        但安装过程中新长出来的仍然会被算进"本次已落盘"。

        优先问 npm 自己要（用户可能改过 .npmrc），失败则用默认位置。
    #>
    if ($script:__npmCachePath) { return $script:__npmCachePath }

    $fallback = Join-Path (Join-Path $env:LOCALAPPDATA 'npm-cache') '_cacache'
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

    # npm 给的是 cache 根，再补上 _cacache；万一它已经带了就原样用。
    if ($resolved -and (Split-Path $resolved -Leaf) -ne '_cacache') {
        $resolved = Join-Path $resolved '_cacache'
    }

    if (-not $resolved -or -not (Test-Path $resolved)) { $resolved = $fallback }
    $script:__npmCachePath = $resolved
    return $resolved
}

function Format-ByteSize {
    <#
        把字节数变成人能读的一小串：820 KB / 182 MB / 1.4 GB。

        小于 1 MB 时按 KB 报且不带小数——npm install 开头几秒只写了几百 KB，
        这段时间要能让用户看见"在动"，所以下限给到 KB 而不是直接归零。
    #>
    param([Parameter(Mandatory)][long]$Bytes)

    if ($Bytes -lt 0) { $Bytes = 0 }

    if ($Bytes -lt 1MB) { return ('{0} KB' -f [math]::Round($Bytes / 1KB)) }
    if ($Bytes -lt 1GB) { return ('{0:0} MB' -f ($Bytes / 1MB)) }
    return ('{0:0.0} GB' -f ($Bytes / 1GB))
}

function Get-ConsoleDisplayWidth {
    <#
        当前控制台一行能放多少列。拿不到就按 80 算。

        注意 [Console]::WindowWidth 在没有真实控制台（输出被重定向、后台任务）
        时会抛"句柄无效"，所以必须兜住，不能直接读。
    #>
    param([int]$Default = 80)

    try {
        $w = [Console]::WindowWidth
        if ($w -gt 0) { return [int]$w }
    }
    catch { }
    return $Default
}

function Measure-DisplayWidth {
    <#
        字符串在终端里占多少列。

        为什么不能直接用 .Length：中文、全角标点在控制台里各占 2 列。
        "已落盘 182 MB   已用时 03:12   按 C 取消" 数出来 38 个字符，
        实际要占 47 列，差出来的正是这 9 个汉字。
    #>
    param([string]$Text = '')

    $width = 0
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        $wide = ($code -ge 0x1100 -and $code -le 0x115F) -or   # 朝鲜文字母
                ($code -ge 0x2E80 -and $code -le 0xA4CF) -or   # CJK 部首、假名、汉字
                ($code -ge 0xAC00 -and $code -le 0xD7A3) -or   # 谚文音节
                ($code -ge 0xF900 -and $code -le 0xFAFF) -or   # 兼容汉字
                ($code -ge 0xFE30 -and $code -le 0xFE4F) -or   # CJK 兼容形式
                ($code -ge 0xFF00 -and $code -le 0xFF60) -or   # 全角 ASCII、全角标点
                ($code -ge 0xFFE0 -and $code -le 0xFFE6)       # 全角符号
        if ($wide) { $width += 2 } else { $width += 1 }
    }
    return $width
}

function Write-VolumeLine {
    <#
        单行原地刷新的"已落盘体积"计数器。

        为什么不是进度条：npm 的写盘是"压缩态下载 → 3.5 倍膨胀解压"两段，
        总量没有可信的分母（见 $script:DshLauncher 里的说明）。硬凑百分比
        只会出现"下载阶段爬到 26% → 解压阶段瞬间顶格"这种骗人的跳变。
        只报真实落盘字节数，用户照样能判断要等多久，而且永远不会显示错。

        不用 Write-Progress：它在 5.1 下会占掉额外屏幕行，与 Write-Host
        输出交错时闪烁严重，而且关窗口时可能留下残影。这里用 \r 回到行首
        重写同一行，配合 Write-Host -NoNewline。

        两条必须守住的规矩，否则这一行会像口香糖一样粘在屏幕上：

          1. 宽度按**显示列数**算，而且不超过控制台宽度。
             以前按 String.Length 补空格到 78，中文按 2 列算实际是 87 列，
             在 80 列窗口里直接折成两行；\r 只能回到第二行行首，第一行
             于是永久留在屏幕上，按任意键回菜单也擦不掉。
          2. 每次重写都把整行补满（补到与上次等宽甚至更宽），
             这样上一帧的尾巴会被空格盖掉。

        -Hint 为空时不显示尾部提示（安装到收尾阶段已经按不动 C 了）。
        传 -Width 可指定可用列数；不传则自动按控制台宽度取。
    #>
    param(
        [Parameter(Mandatory)][long]$Bytes,
        [string]$Elapsed = '',
        [string]$Hint = '',
        [int]$Width = 0
    )

    if ($Width -le 0) { $Width = Get-ConsoleDisplayWidth }

    # 留一列余量：正好顶满宽度时，不少控制台仍会自动换行。
    $limit = [Math]::Max(20, $Width - 1)

    # 从长到短依次尝试，取第一个放得下的。放不下就砍掉尾部提示，
    # 再放不下就砍掉用时，绝不允许折行。
    $head = "  已落盘 $(Format-ByteSize -Bytes $Bytes)"
    $candidates = @(
        (($head, "已用时 $Elapsed", $Hint) | Where-Object { $_ }) -join '   '
        (($head, "已用时 $Elapsed") | Where-Object { $_ }) -join '   '
        $head
    )

    $line = $candidates[0]
    foreach ($candidate in $candidates) {
        if ((Measure-DisplayWidth -Text $candidate) -le $limit) { $line = $candidate; break }
    }

    # 仍然超宽（窗口特别窄）：硬截断，宁可少几个字也不能折行。
    if ((Measure-DisplayWidth -Text $line) -gt $limit) {
        $cut = ''
        foreach ($ch in $line.ToCharArray()) {
            if ((Measure-DisplayWidth -Text ($cut + $ch)) -gt $limit) { break }
            $cut += $ch
        }
        $line = $cut
    }

    # 按显示列数补空格，清掉上一帧的尾巴。
    $pad = [Math]::Max(0, $limit - (Measure-DisplayWidth -Text $line))
    Write-Host ("`r" + $line + (' ' * $pad)) -NoNewline -ForegroundColor DarkGray
}

function Clear-VolumeLine {
    <#
        把原地刷新的那一行彻底擦掉。

        为什么必须显式擦：进度行是用 -NoNewline 写的，光标停在行中间。
        只写一个换行符的话，内容是"结束"了，但那一行仍然带着最后一次
        的读数留在屏幕上（用户回菜单后还能看到"按 C 取消"），因为再没有
        任何东西会覆盖它。

        擦法：回到行首，用空格铺满整行，再回到行首。不换行，交给调用方决定
        后面要不要空行。
    #>
    param([int]$Width = 0)

    if ($Width -le 0) { $Width = Get-ConsoleDisplayWidth }
    $blank = ' ' * [Math]::Max(1, $Width - 1)
    Write-Host ("`r" + $blank + "`r") -NoNewline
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
# 只 Kill cmd.exe 不会带走 node——实测关掉窗口后 node 仍在后台把几百 MB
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

        必须用 $Host.UI.RawUI 而不是 [Console]：菜单按键（Read-MenuKey）
        走的就是 RawUI 这套 API，在用户实际使用的控制台里实测可用；
        [Console]::KeyAvailable / [Console]::ReadKey 在部分 pwsh + 终端组合下
        读不到缓冲的按键（按键被吞，按 Q/C 毫无反应）。

        也必须先用 Test-InteractiveConsole 判断：stdin 被重定向时
        RawUI.KeyAvailable 会抛异常，而且按键永远不会到来。
    #>
    param([char]$Key = 'C')

    if (-not (Test-InteractiveConsole)) { return $false }

    try {
        while ($Host.UI.RawUI.KeyAvailable) {
            $k = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
            $ch = $k.Character
            if ($ch -and -not [char]::IsControl($ch) -and
                ([char]::ToUpperInvariant($ch) -eq [char]::ToUpperInvariant($Key))) {
                return $true
            }
        }
    }
    catch { return $false }

    return $false
}

function Invoke-NpmText {
    param(
        [Parameter(Mandatory)][string[]]$NpmArguments,
        [switch]$AllowFailure,
        # 只有长任务（npm install）才显示体积计数器，避免把 npm view 的 JSON 刷屏。
        [switch]$Stream,
        # 体积计数器要采样的目录。为空则不显示进度。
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
        $script:__lastBytes = $null
        $script:__lastSampleSec = -1

        $showProgress = $Stream -and $WatchPath

        # 基线：目录里原本就有的东西（旧 runtime 残留、cache 里的旧包）
        # 不能算进本次落盘量，否则一开局就凭空多出几百 MB。
        $baselineBytes = 0L
        if ($showProgress) {
            $baselineBytes = Get-DirectorySizeBytes -Path $WatchPath
            foreach ($extra in $WatchExtra) {
                if ($extra) { $baselineBytes += Get-DirectorySizeBytes -Path $extra }
            }
        }

        $cancelHint = if ($AllowCancel) { '按 C 取消' } else { '' }

        # 进度行一旦画过就必须擦掉，所以记一个"画过"的标记；中途抛异常时
        # 也要靠它在 finally 里善后，不能只在正常结束的分支里处理。
        $volumeLineShown = $false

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
                # 采样本地已落盘体积，只报字节数，不折算百分比（分母没有可信来源）。
                # 每 2 秒采一次：原生遍历实测约 0.75 秒，1 秒一次会有一半时间
                # 在扫盘，和 npm 抢 IO 反而拖慢安装。
                $tickSec = [int][math]::Floor($sw.Elapsed.TotalSeconds)
                if (($tickSec % 2) -eq 0 -and $tickSec -ne $script:__lastSampleSec) {
                    $script:__lastSampleSec = $tickSec

                    # npm 分两段写盘：先下到 cache，再解压到 prefix。
                    # 只量 prefix 会在整个下载阶段一直是 0，所以两处都要算。
                    $bytes = Get-DirectorySizeBytes -Path $WatchPath
                    foreach ($extra in $WatchExtra) {
                        if ($extra) { $bytes += Get-DirectorySizeBytes -Path $extra }
                    }

                    # 只算本次新增的部分。
                    $delta = $bytes - $baselineBytes
                    if ($delta -lt 0) { $delta = 0 }

                    # 取高水位。npm 解压完会清掉一部分临时文件，cache 也可能被
                    # 回收，体积回落时数字不该往回跳——本行报的是"已完成多少"。
                    if ($null -eq $script:__lastBytes -or $delta -gt $script:__lastBytes) {
                        $script:__lastBytes = $delta
                    }
                }

                $bytes = if ($null -ne $script:__lastBytes) { $script:__lastBytes } else { 0 }
                $ts = [timespan]::FromSeconds($tickSec).ToString('mm\:ss')
                Write-VolumeLine -Bytes $bytes -Elapsed $ts -Hint $cancelHint
                $volumeLineShown = $true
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
            # 擦掉那一行再换行。只写换行的话，最后一次的读数会作为普通屏幕
            # 内容留下来，用户回到菜单还能看到"已落盘 … 按 C 取消"。
            if ($volumeLineShown) {
                Clear-VolumeLine
                $volumeLineShown = $false   # 已善后，finally 不要再擦一次
            }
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
        # 非正常路径（超时 throw、取消 break 之前抛错）也要擦掉残留行。
        # 这里只做清理，不写换行——错误信息由上层输出。
        if ($volumeLineShown) {
            try { Clear-VolumeLine; Write-Host '' } catch { }
        }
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

    # 带上本次落盘字节数，调用方可以直接报"新增 XXX MB"，不必再扫一遍盘。
    $written = if ($null -ne $script:__lastBytes) { [long]$script:__lastBytes } else { 0L }
    [pscustomobject]@{ Text = $text; ExitCode = $exitCode; Bytes = $written }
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

function Get-DshRuntimeVersionAt {
    <#
        读取某个 npm prefix（runtime 或上一版缓存）里实际装着的 DSH 版本。

        进程内缓存：重复读盘没有必要——先只取清单文件的最后写入时间
        （元数据查询，几乎零成本），没变就直接返回缓存；变了（更新/回退
        换过安装）才重新读盘解析。
    #>
    param([Parameter(Mandatory)][string]$Root)

    $manifest = Join-Path $Root 'node_modules\@deepseek-ai\dsh\package.json'
    if (-not (Test-Path -LiteralPath $manifest)) { return $null }

    $stamp = $null
    try { $stamp = (Get-Item -LiteralPath $manifest -ErrorAction Stop).LastWriteTimeUtc.Ticks } catch { return $null }

    if ($script:__versionCache.ContainsKey($manifest)) {
        $cached = $script:__versionCache[$manifest]
        if ($cached.Stamp -eq $stamp) { return $cached.Version }
    }

    try { $version = [string](((Get-Content -LiteralPath $manifest -Raw -Encoding UTF8) | ConvertFrom-Json).version) } catch { return $null }

    $script:__versionCache[$manifest] = [pscustomobject]@{ Stamp = $stamp; Version = $version }
    return $version
}

function Get-InstalledDshVersion {
    return (Get-DshRuntimeVersionAt -Root $script:DshLauncher.Runtime)
}

function Get-DshReportedVersion {
    <#
        真正启动一次某个 prefix 里的 dsh --version，验证入口文件不只能被
        读到，还能在本机 Node 上跑起来。安装和本地缓存切换都以它为准，
        校验不过就不能提交回退缓存轮换。
    #>
    param([Parameter(Mandatory)][string]$Root)

    $bin = Join-Path $Root 'node_modules\@deepseek-ai\dsh\lib\bin.js'
    if (-not (Test-Path -LiteralPath $bin)) { throw "找不到 DSH 入口文件: $bin" }

    # 不要把输出接给 Select-Object -First 1：提前截断管道会让 node 拿到
    # 关闭的 stdout，退出码变成 -1，正常输出反而被误判成失败。
    $output = @(& node $bin --version 2>&1)
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) { throw "运行 dsh --version 失败（退出码 $exitCode）" }
    $reported = ''
    if ($output.Count -gt 0) { $reported = ([string]$output[0]).Trim() }
    return $reported
}

function Get-DshRollbackCachePath {
    <#
        本机上一版安装的存放位置。放在 runtime 里面，继续享受 runtime/ 的
        gitignore 规则；只保留紧邻当前版本的那一份，不按历史列表逐版留。
    #>
    return (Join-Path $script:DshLauncher.Runtime 'previous')
}

function Get-DshRollbackCacheVersion {
    <#
        返回本机缓存中可用的上一版版本号；缓存不存在、缺入口文件或版本号
        不合法时返回 $null，让调用方退回 npm 安装，而不是切到一个坏目录。
    #>
    $cache = Get-DshRollbackCachePath
    $version = Get-DshRuntimeVersionAt -Root $cache
    if ([string]::IsNullOrWhiteSpace([string]$version)) { return $null }

    $bin = Join-Path $cache 'node_modules\@deepseek-ai\dsh\lib\bin.js'
    if (-not (Test-Path -LiteralPath $bin)) { return $null }

    try { $null = ConvertTo-SemverParts ([string]$version) } catch { return $null }
    return [string]$version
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

    # ----- 版本历史 -------------------------------------------------------
    #
    # 记录“这次被换下来的版本”，供回退列表使用。这里只存版本号（一行 JSON），
    # 不表示每个历史版本都留有完整文件；完整安装只缓存紧邻当前版本的上一版。
    # 规则：
    #   * 上一个记录版本排到历史最前；
    #   * 新版本自己从历史里剔掉（它现在是用着的那个）；
    #   * 去重、按上限截断。
    #
    # 于是更新 0.2.9 -> 0.3.0 之后历史是 [0.2.9]；回退到 0.2.9 之后
    # 历史变成 [0.3.0]——再按一次 R 就回到 0.3.0，来回切换不会把历史弄丢。
    #
    # 这里只读 state.json 里记的版本，不用磁盘上的版本：调用方（update /
    # start）都是在安装**之后**才写 state，此时磁盘已经是新版本了。
    $previous = ''
    if ($existing -and (Test-HasProperty $existing 'version')) {
        $previous = [string]$existing.version
    }

    $history = @()
    if ($existing -and (Test-HasProperty $existing 'history')) {
        $history = @($existing.history)
    }

    $newHistory = @()
    if ($previous -and $previous -ne $Version) { $newHistory += $previous }
    foreach ($entry in $history) {
        $hv = [string]$entry
        if ([string]::IsNullOrWhiteSpace($hv)) { continue }
        if ($hv -eq $Version) { continue }
        if ($newHistory -contains $hv) { continue }
        $newHistory += $hv
    }

    $limit = [int]$script:DshLauncher.VersionHistoryLimit
    if ($limit -gt 0 -and $newHistory.Count -gt $limit) {
        $newHistory = @($newHistory | Select-Object -First $limit)
    }

    $payload['version'] = $Version
    $payload['channel'] = $Channel
    $payload['updatedAt'] = (Get-Date).ToString('o')
    # 显式 @() 包一层：只有一个元素时 ConvertTo-Json 仍要写出数组。
    $payload['history'] = @($newHistory)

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

function Get-DshVersionHistory {
    <#
        以前用过、被换下来的版本，最近的在前。这里只提供候选版本号；
        目标是否在本机有完整文件，由 Get-DshRollbackCacheVersion 另外判断，
        没有命中就由 Install-DshVersion 从 npm 拉取。

        只由 Save-DshState 维护。这里额外过滤两种条目，避免用户手改
        state.json 或旧版 state 缺字段时把选择器弄脏：
          * 等于当前版本的（它已经是现在用的那个）
          * 解析不出 semver 的垃圾值
    #>
    $state = Get-DshState
    if (-not $state -or -not (Test-HasProperty $state 'history')) { return @() }

    $current = ''
    if (Test-HasProperty $state 'version') { $current = [string]$state.version }

    $result = @()
    foreach ($entry in @($state.history)) {
        $v = ([string]$entry).Trim()
        if ([string]::IsNullOrWhiteSpace($v)) { continue }
        if ($v -eq $current) { continue }
        try { $null = ConvertTo-SemverParts $v } catch { continue }
        if ($result -contains $v) { continue }
        $result += $v
    }
    return @($result)
}

function Select-DshRollbackVersion {
    <#
        列出可回退的历史版本，让用户单键选一个。

        返回选中的版本号；没有历史或用户取消返回 $null。
        标号规则沿用其它选择器：1-9，之后 A-Z。

        这里不预先校验 Node 兼容性：历史版本本来就在这台机器上跑过，
        理论上仍然兼容；真不兼容会在安装/启动时明确报错，比现在为了
        一次列表付几十次 npm 往返划算。

        列表同时标明来源：只有紧邻当前版本的上一版有本机完整文件，可直接
        互换；更早的历史版本只留了版本号，选中后从 npm 下载。
    #>
    param([string]$CurrentVersion = '')

    if (-not $CurrentVersion) {
        $CurrentVersion = [string](Get-DshRunVersion)
    }

    $history = @(Get-DshVersionHistory)
    if ($history.Count -eq 0) { return $null }

    $labels = @('1', '2', '3', '4', '5', '6', '7', '8', '9')
    for ($code = 65; $code -le 90; $code++) { $labels += [string][char]$code }

    $shown = @($history | Select-Object -First $labels.Count)
    $cachedVersion = Get-DshRollbackCacheVersion

    Write-Host ''
    Write-Host '  可回退的版本（最近的在前）' -ForegroundColor Cyan
    Write-Host ''
    $currentText = if ([string]::IsNullOrWhiteSpace($CurrentVersion)) { '未安装' } else { $CurrentVersion }
    Write-Host "    当前  $currentText" -ForegroundColor Green
    Write-Host ''
    for ($i = 0; $i -lt $shown.Count; $i++) {
        $fromCache = $false
        if ($cachedVersion) {
            try { $fromCache = ((Compare-Semver ([string]$cachedVersion) ([string]$shown[$i])) -eq 0) } catch { }
        }
        if ($fromCache) {
            Write-Host ("    [{0}]    {1}  （本机缓存，直接切换）" -f $labels[$i], $shown[$i]) -ForegroundColor Green
        }
        else {
            Write-Host ("    [{0}]    {1}  （从 npm 下载）" -f $labels[$i], $shown[$i]) -ForegroundColor White
        }
    }
    Write-Host ''
    Write-Host '    [0]    取消（不做任何改动）' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '    按对应字母/数字键选择，[0] 取消' -ForegroundColor DarkGray
    Write-Host ''

    while ($true) {
        $choice = Read-MenuKey -Prompt '  请按键：'
        Write-Host ''

        if ([string]::IsNullOrEmpty($choice)) { return $null }
        if ($choice -eq '0') { return $null }

        $idx = [array]::IndexOf($labels, $choice)
        if ($idx -lt 0 -or $idx -ge $shown.Count) {
            Write-Warn2 "无效选项：$choice"
            continue
        }
        return $shown[$idx]
    }
}

function Restore-DshCachedVersion {
    <#
        把本机保留的上一版与当前安装互换：
          当前 B + 缓存 A  ->  当前 A + 缓存 B
        只做同盘目录改名，不下载、不复制，也不会同时留下第三份完整安装。
        改名失败时尽量还原到交换前的布局，避免用户既进不去新版也回不了旧版。
    #>
    param(
        [Parameter(Mandatory)][string]$Version,
        [switch]$Quiet
    )

    $runtime = $script:DshLauncher.Runtime
    $cacheDir = Get-DshRollbackCachePath
    $nodeModules = Join-Path $runtime 'node_modules'
    $cachedModules = Join-Path $cacheDir 'node_modules'
    # 用唯一临时名，避免和 npm 安装用的 node_modules.old 抢同一个路径。
    $parkedModules = Join-Path $runtime ('node_modules.rollback-' + [guid]::NewGuid().ToString('N'))

    if (-not $Quiet) { Write-Note "发现本机保留的上一版 $Version，直接从本地切换（不访问 npm）" }

    $hadActive = Test-Path -LiteralPath $nodeModules
    if ($hadActive) {
        try { Move-Item -LiteralPath $nodeModules -Destination $parkedModules -ErrorAction Stop }
        catch {
            throw "无法暂存当前安装（文件可能被占用）：$($_.Exception.Message) 请先停止 DSH 再回退。"
        }
    }

    try {
        Move-Item -LiteralPath $cachedModules -Destination $nodeModules -ErrorAction Stop
    }
    catch {
        $failure = $_.Exception.Message
        if ($hadActive) {
            try { Move-Item -LiteralPath $parkedModules -Destination $nodeModules -ErrorAction Stop }
            catch {
                throw "无法切换到本机保留的 $Version：$failure 原安装停在 $parkedModules，未能自动还回：$($_.Exception.Message)"
            }
        }
        throw "无法切换到本机保留的 $Version：$failure"
    }

    if ($hadActive) {
        try {
            Move-Item -LiteralPath $parkedModules -Destination $cachedModules -ErrorAction Stop
        }
        catch {
            $failure = $_.Exception.Message
            $reverted = $false
            $revertFailure = ''
            try {
                Move-Item -LiteralPath $nodeModules -Destination $cachedModules -ErrorAction Stop
                Move-Item -LiteralPath $parkedModules -Destination $nodeModules -ErrorAction Stop
                $reverted = $true
            }
            catch { $revertFailure = $_.Exception.Message }

            if ($reverted) {
                throw "无法把切换前的版本放入本机缓存，已恢复原安装：$failure"
            }
            throw "已切到 $Version，但缓存轮换失败：$failure；复原失败：$revertFailure 原安装停在 $parkedModules"
        }
    }

    return [string](Get-DshRuntimeVersionAt -Root $runtime)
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
    $cacheDir = Get-DshRollbackCachePath
    $activeVersion = Get-InstalledDshVersion
    $cachedVersion = Get-DshRollbackCacheVersion

    # 目标就是当前版本：这是重装/修复，走 npm，不碰现有的上一版缓存。
    $targetIsActive = $false
    if ($activeVersion) {
        try { $targetIsActive = ((Compare-Semver ([string]$Version) ([string]$activeVersion)) -eq 0) } catch { }
    }

    # 目标正好是本机保留的上一版：交换当前安装与缓存，不访问 npm。
    $cachedIsTarget = $false
    if (-not $targetIsActive -and $cachedVersion) {
        try { $cachedIsTarget = ((Compare-Semver ([string]$Version) ([string]$cachedVersion)) -eq 0) } catch { }
    }
    if ($cachedIsTarget) {
        # 清单和入口文件都在还不等于能跑：先在缓存目录里试跑一次。
        # 能跑才交换；缓存坏了就继续走 npm 重新安装，不拿坏副本当退路。
        $cacheProbeOk = $false
        try {
            $cacheReported = Get-DshReportedVersion -Root $cacheDir
            $cacheProbeOk = ((Compare-Semver ([string]$cacheReported) ([string]$Version)) -eq 0)
        }
        catch { $cacheProbeOk = $false }

        if ($cacheProbeOk) {
            return (Restore-DshCachedVersion -Version $Version -Quiet:$Quiet)
        }
        if (-not $Quiet) {
            Write-Warn2 "本机保留的 $Version 无法通过启动校验，改从 npm 重新安装"
        }
    }

    # 从 npm 安装另一个版本时，安装成功后应把“离开的当前版本”保留为新的
    # 唯一上一版。重装当前版本不算换版本，保留原来的上一版。
    $isSwitch = -not $targetIsActive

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

    # 进度只报"已落盘多少字节"，不报百分比——两段式写盘没有可信的总量分母，
    # 原因见 $script:DshLauncher 顶部的注释。
    # 采样同时看 runtime（解压落点）和 npm cache（下载落点），
    # 两者都算才覆盖"先下载、后解压"两个阶段。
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
    # 不占额外空间），装完确认新版本可用了，再把它轮换成唯一的上一版缓存。
    # 任何一步失败就改回来。暂存失败必须中止：否则直接原地覆盖既保不住当前
    # 版本，也无法保证“上一版”缓存与当前安装相邻。
    $nodeModules = Join-Path $runtime 'node_modules'
    $backupDir = Join-Path $runtime 'node_modules.old'
    $hadPrevious = Test-Path $nodeModules
    $backedUp = $false

    if ($hadPrevious) {
        try {
            if (Test-Path $backupDir) { Remove-Item $backupDir -Recurse -Force -ErrorAction Stop }
            Move-Item -LiteralPath $nodeModules -Destination $backupDir -Force -ErrorAction Stop
            $backedUp = $true
            if (-not $Quiet) { Write-Note '已暂存当前安装，更新失败时可恢复' }
        }
        catch {
            throw "无法暂存当前安装（文件可能被占用）：$($_.Exception.Message) 请先停止 DSH 再更新。"
        }
    }

    # 真正换版本时，旧缓存先改名暂存，不立刻删除：万一下载/校验失败，
    # 当前安装和上一份回退缓存都能原样恢复。等新版本装好、当前版本成功
    # 写入缓存后，这份更老的缓存才会被清掉。
    $oldCacheStash = ''
    if ($isSwitch -and (Test-Path -LiteralPath $cacheDir)) {
        $oldCacheStash = Join-Path $runtime ('previous.old-' + [guid]::NewGuid().ToString('N'))
        try {
            Move-Item -LiteralPath $cacheDir -Destination $oldCacheStash -ErrorAction Stop
        }
        catch {
            $failure = $_.Exception.Message
            $restoreNote = ''
            if ($backedUp) {
                try {
                    Move-Item -LiteralPath $backupDir -Destination $nodeModules -Force -ErrorAction Stop
                    $backedUp = $false
                }
                catch { $restoreNote = " 当前安装仍暂存在 $backupDir，未能自动还回：$($_.Exception.Message)" }
            }
            throw "无法暂存旧的本机回退缓存 $cacheDir：$failure$restoreNote"
        }
    }

    try {
        $result = Invoke-NpmText -NpmArguments @(
            'install', '--prefix', $runtime, $spec,
            '--no-save', '--no-audit', '--no-fund', '--loglevel=error'
        ) -Stream:(!$Quiet) -AllowCancel:$AllowCancel @watchArgs

        # 回显本次实际新增的体积。进度行滚动时用户看不清最终值，
        # 落成一条静态的 OK 行便于事后核对（也顺手验证了采样没跑偏）。
        if (-not $Quiet -and $result.Bytes -gt 0) {
            Write-Ok ("安装完成，本次新增 {0}" -f (Format-ByteSize -Bytes $result.Bytes))
        }

        $installed = Get-InstalledDshVersion
        if (-not $installed) { throw '安装后仍读不到 DSH 版本，安装可能已失败。' }
        if ((Compare-Semver $installed $Version) -ne 0) {
            throw "安装版本不一致：期望 $Version，实际 $installed。"
        }

        # 在轮换任何旧备份和上一版缓存之前先跑一次入口，确保失败时还能
        # 把更新前的安装和缓存原样还原，而不是提交一个跑不起来的新版本。
        $reported = Get-DshReportedVersion -Root $runtime
        if ((Compare-Semver $reported $installed) -ne 0) {
            throw "版本自检不一致：安装清单 $installed，dsh --version 报告 $reported"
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
        elseif (Test-Path -LiteralPath $nodeModules) {
            # 首次安装失败时没有旧版本可还原，也要清掉 npm 留下的半成品。
            try { Remove-Item -LiteralPath $nodeModules -Recurse -Force -ErrorAction Stop } catch { }
        }

        # 再把更新前就存在的上一版缓存放回原位（如果有）。
        if ($oldCacheStash -and (Test-Path -LiteralPath $oldCacheStash)) {
            try {
                Move-Item -LiteralPath $oldCacheStash -Destination $cacheDir -Force -ErrorAction Stop
            }
            catch {
                if (-not $Quiet) {
                    Write-Warn2 "旧的本机回退缓存未能放回，仍在 $oldCacheStash：$($_.Exception.Message)"
                }
            }
        }

        throw $failure.Exception.Message
    }

    # 装好了：把刚离开的当前版本轮换成唯一的上一版缓存；重装同一版本时
    # 直接删掉临时备份。轮换成功后，更老的那份缓存（已在下载前改名暂存）
    # 才真正删除。
    $cacheRotated = $false
    if ($backedUp) {
        if ($isSwitch) {
            $previousLabel = if (-not [string]::IsNullOrWhiteSpace([string]$activeVersion)) { [string]$activeVersion } else { '旧安装' }
            if (-not $Quiet) { Write-Note "正在保留上一版本 $previousLabel 供本机回退…" }
            try {
                New-Item -ItemType Directory -Path $cacheDir -Force -ErrorAction Stop | Out-Null
                Move-Item -LiteralPath $backupDir -Destination (Join-Path $cacheDir 'node_modules') -Force -ErrorAction Stop
                $cacheRotated = $true
                if (-not $Quiet) { Write-Ok "已保留上一版本 $previousLabel 供本机回退；更早版本回退时从 npm 下载" }
            }
            catch {
                # 新版本已经装好并验过了，这里失败不回滚新版本，但要如实说明
                # 缓存没轮换成功以及旧安装还占在哪里。
                if (-not $Quiet) {
                    Write-Warn2 "上一版本未能放入本机回退缓存，旧安装仍在 $backupDir：$($_.Exception.Message)"
                }
            }
        }
        else {
            if (-not $Quiet) { Write-Note '正在删除临时安装备份…' }
            try {
                Remove-Item $backupDir -Recurse -Force -ErrorAction Stop
                if (-not $Quiet) { Write-Ok '已删除临时安装备份，磁盘空间已释放' }
            }
            catch {
                # 删不掉不是失败：新版本已经装好并验过了，只是多占几百 MB。
                if (-not $Quiet) {
                    Write-Warn2 "临时安装备份未能删除，可手动删除：$backupDir"
                }
            }
        }
    }

    if ($oldCacheStash -and (Test-Path -LiteralPath $oldCacheStash)) {
        if ($isSwitch -and $backedUp -and -not $cacheRotated) {
            if (-not $Quiet) {
                Write-Warn2 "上一版缓存未能完成轮换；更老的缓存暂未删除，仍在 $oldCacheStash"
            }
        }
        else {
            try {
                Remove-Item -LiteralPath $oldCacheStash -Recurse -Force -ErrorAction Stop
            }
            catch {
                if (-not $Quiet) {
                    Write-Warn2 "更老的版本缓存未能删除，仍在 $oldCacheStash：$($_.Exception.Message)"
                }
            }
        }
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

    # 首次安装要下载几百 MB，必须先问一句再动手。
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
        必须同时出现 DSH 包的 lib\bin.js 入口和紧随其后的 web 子命令。
        不能只查关键字 dsh / web：插件路径（例如
        dsh-mobile-plugin\lib\sidecar-facade-worker.cjs，或 profiles\web）
        也含这些词，会把插件子进程误认成独立实例。
    #>
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
    return ($CommandLine -match '(?i)(?:^|\s)"?[^"]*?@deepseek-ai[\\/]dsh[\\/]lib[\\/]bin\.js"?\s+web(?:\s|$)')
}

function Get-DshOwnedServices {
    <#
        找出当前启动器 runtime 启动的 DSH Web 服务。

        单实例模式下正常情况下结果只有 0 或 1 个。仍按列表返回，是为了
        升级前由旧版多开留下的服务也能被状态查询和停止命令收尾。

        只认命令行里明确出现当前 runtime 的可执行入口，且子命令是 web；
        不依赖全局登记表，也不把插件的内部监听端口当成新实例。
    #>
    $map = Get-ListeningMap
    if ($map.Count -eq 0) { return @() }

    $binPath = Get-DshBinPath
    $services = @()
    $seen = @{}

    foreach ($port in ($map.Keys | Sort-Object)) {
        $procId = [int]$map[$port]
        if ($seen.ContainsKey($procId)) { continue }

        $cmdLine = Get-ProcessCommandLine -ProcessId $procId
        if (-not (Test-DshCommandLine -CommandLine $cmdLine)) { continue }
        if ($cmdLine.IndexOf($binPath, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }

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

        # 主端口以启动参数为准：同一个进程还会监听 inspector、插件 RPC 等
        # 内部端口，不能把 netstat 里碰到的第一个或全部端口当成业务端口。
        $mainPort = $port
        $portMatch = [regex]::Match($cmdLine, '(?i)(?:^|\s)--port\s+"?(\d+)"?(?:\s|$)')
        if ($portMatch.Success) { $mainPort = [int]$portMatch.Groups[1].Value }

        # 局域网绑定地址和 TLS 都从实际启动参数读取，不再依赖外部登记。
        $lanAddress = ''
        $hostMatch = [regex]::Match($cmdLine, '(?i)(?:^|\s)--host\s+(?:"([^"]+)"|(\S+))')
        if ($hostMatch.Success) {
            if ($hostMatch.Groups[1].Success) { $lanAddress = $hostMatch.Groups[1].Value }
            else { $lanAddress = $hostMatch.Groups[2].Value }
        }
        $useTls = ($cmdLine -match '(?i)(?:^|\s)--tls-cert(?:\s|$)')

        $services += [pscustomobject]@{
            ProcessId  = $procId
            Name       = $name
            Port       = $mainPort
            CommandLine = $cmdLine
            LanAddress = $lanAddress
            UseTls     = $useTls
            Scheme     = if ($useTls) { 'https' } else { 'http' }
            StartTime  = $startTime
            MemoryMb   = $memoryMb
        }
    }

    return @($services | Sort-Object -Property Port)
}

function Get-DshServiceUrl {
    <#
        从最近一次 dsh-web 启动日志中取回带 token 的访问地址。
        只用于“服务已在运行，再次按 S”时复用已有服务；日志文件只有启动
        成功并打印过 URL 才会有匹配项。

        只看最近 5 份日志，且每份只读开头 128 KB——「dsh web:」横幅一定
        写在文件最前面。以前这里会把 logs 目录里的每份历史日志从头读到尾，
        日志一多就是一次纯粹的磁盘大读取。
    #>
    param([Parameter(Mandatory)]$Service)

    $dir = $script:DshLauncher.LogDir
    if (-not (Test-Path -LiteralPath $dir)) { return '' }

    $logs = @(Get-ChildItem -LiteralPath $dir -File -Filter 'dsh-web-*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^dsh-web-\d{8}-\d{6}\.log$' } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 5)

    foreach ($log in $logs) {
        $text = Read-TextHeadShared -Path $log.FullName -MaxBytes 128KB
        $match = [regex]::Match($text, 'dsh web:\s*(https?://\S+)')
        if ($match.Success) { return $match.Groups[1].Value }
    }
    return ''
}

function Read-TextHeadShared {
    <#
        只读文件开头的若干字节（共享读，允许别的进程同时写着这个文件）。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$MaxBytes = 128KB
    )

    if (-not (Test-Path $Path)) { return '' }

    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
        $len = [int][Math]::Min($stream.Length, $MaxBytes)
        if ($len -le 0) { return '' }

        $buffer = New-Object byte[] $len
        $read = $stream.Read($buffer, 0, $len)
        if ($read -le 0) { return '' }
        return [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
    }
    catch { return '' }
    finally {
        if ($stream) { $stream.Dispose() }
    }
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

function Stop-DshProcess {
    <#
        按 PID 精确终止当前启动器 runtime 启动的 DSH Web 服务。

        不接受“只要路径里有 dsh/web 就杀”：命令行入口必须是当前 runtime
        的 @deepseek-ai/dsh/lib/bin.js 且子命令是 web。插件 sidecar 即使
        由 DSH 派生、也监听自己的内部端口，也不会被当成可停目标。
    #>
    param([Parameter(Mandatory)][int]$ProcessId)

    $cmdLine = Get-ProcessCommandLine -ProcessId $ProcessId
    if (-not (Test-DshCommandLine -CommandLine $cmdLine)) {
        throw "PID $ProcessId 不是由 dsh web 启动的服务，已停止操作以免误杀。"
    }
    $binPath = Get-DshBinPath
    if ($cmdLine.IndexOf($binPath, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw "PID $ProcessId 不属于当前启动器目录的 runtime，已停止操作以免误杀。"
    }

    try {
        Stop-Process -Id $ProcessId -Force -ErrorAction Stop
    }
    catch {
        # 服务以管理员身份运行时，普通权限的窗口拿不到它的终止句柄。
        $hint = if (-not (Test-IsElevated)) { '（若该服务是以管理员身份启动的，请用管理员窗口运行 stop-dsh.ps1）' } else { '' }
        throw "无法停止 PID $ProcessId：$($_.Exception.Message)$hint"
    }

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

function Get-LanAddresses {
    <#
        列出可用于局域网访问的 IPv4 私有地址。

        为什么用 NetworkInterface 而不是 Get-NetIPAddress：后者走 CIM，
        实测 2033 ms；前者是纯 .NET，163 ms。而且 CIM 在某些受限环境会直接
        抛"无法访问 CIM 资源"，这个功能和端口检测一样不能依赖它
        （参见 Get-ListeningMap 的注释）。

        过滤规则：
          * 只要 OperationalStatus = Up 的网卡（拔掉的、禁用的都跳过）
          * 排除 Loopback 类型和 127.0.0.0/8
          * 排除 169.254.0.0/16 链路本地地址——那是 APIPA 自协商的，
            同网段里别的机器未必能路由到，拿它当"局域网地址"是误导。
            实测本机有 5 个这种地址（各种虚拟网卡 / PdaNet / 未连接的以太网），
            而真正的局域网地址只有 1 个。
          * 只保留 RFC1918 私有段：10/8、172.16/12、192.168/16

        返回按"像局域网的程度"排序的列表：私有段优先，无线/有线次之。
    #>
    $result = @()

    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            if ($nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback) { continue }

            $props = $null
            try { $props = $nic.GetIPProperties() } catch { continue }
            if (-not $props) { continue }

            foreach ($unicast in $props.UnicastAddresses) {
                if ($unicast.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }

                $ip = $unicast.Address.ToString()
                if ($ip -like '127.*') { continue }

                $octets = @($ip.Split('.') | ForEach-Object { [int]$_ })
                if ($octets.Count -ne 4) { continue }

                # 链路本地（APIPA）
                if ($octets[0] -eq 169 -and $octets[1] -eq 254) { continue }

                $isPrivate = ($octets[0] -eq 10) -or
                             ($octets[0] -eq 172 -and $octets[1] -ge 16 -and $octets[1] -le 31) -or
                             ($octets[0] -eq 192 -and $octets[1] -eq 168)
                if (-not $isPrivate) { continue }

                $result += [pscustomobject]@{
                    IP          = $ip
                    Name        = $nic.Name
                    Type        = [string]$nic.NetworkInterfaceType
                    Prefix      = $unicast.PrefixLength
                    IsWireless  = ($nic.NetworkInterfaceType -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211)
                }
            }
        }
    }
    catch { }

    # 无线优先：笔记本最常见的局域网接入方式，用户心里的"局域网地址"多半是它。
    return @($result | Sort-Object -Property @{ Expression = 'IsWireless'; Descending = $true }, IP)
}

function Get-AccessChoices {
    <#
        启动时给用户挑的「从哪个地址访问」列表。

        原来的菜单把这件事拆成两个键：[S] 只监听本机、[L] 绑局域网地址。
        但那是一次启动的两个互斥选项，摆成两个菜单项会让人以为它们是两件
        不同的事，还得先想清楚自己要哪个再按——所以并到启动流程里问。

        第一项永远是回环（默认），之后每个局域网地址一项。
        每项返回 Key / Label / HostAddress / Desc：
          HostAddress 空串 = 不传 --host（dsh 自己绑回环）
    #>
    param([switch]$Https)

    $scheme = if ($Https) { 'https' } else { 'http' }

    $choices = @(
        [pscustomobject]@{
            Key         = '1'
            HostAddress = ''
            UrlHost     = '127.0.0.1'
            Label       = '仅本机'
            Desc        = "$scheme`://127.0.0.1:<端口>，只在这台电脑上能打开（默认）"
        }
    )

    $index = 2
    foreach ($a in @(Get-LanAddresses)) {
        $choices += [pscustomobject]@{
            Key         = [string]$index
            HostAddress = $a.IP
            UrlHost     = $a.IP
            Label       = $a.IP
            Desc        = "$($a.Name) — 同一局域网内的手机/电脑也能打开"
        }
        $index++
    }

    return @($choices)
}

function Show-AccessPrompt {
    <#
        「从哪里访问」的实际渲染与读键。抽出来是为了 -Lan 多候选时复用。

        标号按**这一屏**从 1 重新排：-Lan 只在多网卡场景进来，传进来的列表
        不含「仅本机」，如果沿用 Get-AccessChoices 里的原始 Key，屏幕上会
        出现「[2] [3] 而没有 [1]」，按 1 还会被判无效。
    #>
    param(
        [Parameter(Mandatory)][array]$Choices,
        [switch]$AllowLoopback
    )

    $rows = @()
    $i = 0
    foreach ($c in $Choices) {
        $i++
        $rows += [pscustomobject]@{ Key = [string]$i; HostAddress = $c.HostAddress; Label = $c.Label; Desc = $c.Desc }
    }

    Write-Host ''
    Write-Host '  从哪里访问' -ForegroundColor Cyan
    Write-Host ''
    foreach ($c in $rows) {
        Write-Host ("    [{0}]  {1}" -f $c.Key, $c.Label) -ForegroundColor White
        Write-Host ("         {0}" -f $c.Desc) -ForegroundColor DarkGray
    }
    Write-Host ''
    if ($AllowLoopback) {
        Write-Host '    按数字键选择，[回车] 用仅本机' -ForegroundColor DarkGray
    }
    else {
        Write-Host '    按数字键选择' -ForegroundColor DarkGray
    }

    $default = $rows[0].HostAddress

    while ($true) {
        $key = Read-MenuKey -Prompt '  请按键：'
        Write-Host ''

        if ([string]::IsNullOrEmpty($key)) { return $default }

        foreach ($c in $rows) {
            if ($key -eq $c.Key) { return $c.HostAddress }
        }
        Write-Warn2 "无效选项：$key（可用 1-$($rows.Count)）"
    }
}

function Select-AccessAddress {
    <#
        决定这次绑哪个地址，返回 HostAddress（空串 = 仅本机）。

        -LanHost 显式给了具体地址就照办，不问。
        -Lan 表示"别问，挑一个局域网地址"——脚本/计划任务和原来的 [L] 用它。

        交互流程改成两步：
          1. 「是否开放局域网访问？」Yes/No，N = 仅本机。这个选择刻意不
             记忆（README 的约定：记成默认会让服务长期暴露在局域网上）。
          2. 选 Y 且找到多个候选网卡时才列出地址挑一个——绑错网卡等于没开，
             这一步省不掉；只有一个候选时直接用，不再打扰。
        -Yes / 非交互控制台：不问，按仅本机走（与以前的默认一致）。
    #>
    param(
        [switch]$Lan,
        [string]$LanHost = '',
        [switch]$Https,
        [switch]$Yes
    )

    if (-not [string]::IsNullOrWhiteSpace($LanHost)) { return $LanHost.Trim() }

    $lanChoices = @(@(Get-AccessChoices -Https:$Https) | Where-Object { $_.HostAddress })

    # -Lan：不问，直接用一个局域网地址；没有候选就退回回环。
    if ($Lan) {
        if ($lanChoices.Count -eq 0) {
            Write-Warn2 '没找到可用的局域网地址（可能没连网线也没连 Wi-Fi），仍用回环地址'
            return ''
        }
        if ($lanChoices.Count -eq 1) {
            Write-Note "局域网地址: $($lanChoices[0].HostAddress)（$($lanChoices[0].Desc.Split(' —')[0])）"
            return $lanChoices[0].HostAddress
        }
        if ($Yes -or -not (Test-InteractiveConsole)) { return $lanChoices[0].HostAddress }
        # 有多个候选时还是要问一句：绑错网卡等于没开。
        return (Show-AccessPrompt -Choices $lanChoices -AllowLoopback:$false)
    }

    if ($Yes -or -not (Test-InteractiveConsole)) { return '' }

    Write-Host ''
    Write-Host '  局域网访问' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '    开放后同一局域网内的手机/电脑也能打开服务。' -ForegroundColor DarkGray
    Write-Host '    这个选择只在本次启动生效，不会记住。' -ForegroundColor DarkGray
    Write-Host ''

    $answer = Read-ConfirmKey -Prompt '  是否开放局域网访问？' -Default 'N'
    if ($answer -ne 'Y') { return '' }

    if ($lanChoices.Count -eq 0) {
        Write-Warn2 '没找到可用的局域网地址（可能没连网线也没连 Wi-Fi），仍用仅本机'
        return ''
    }
    if ($lanChoices.Count -eq 1) {
        Write-Note "局域网地址: $($lanChoices[0].HostAddress)（$($lanChoices[0].Desc.Split(' —')[0])）"
        return $lanChoices[0].HostAddress
    }
    # 有多个候选网卡：绑错网卡等于没开，列出来挑一个。
    return (Show-AccessPrompt -Choices $lanChoices -AllowLoopback:$false)
}

function Select-AccessScheme {
    <#
        决定这次用 HTTP 还是 HTTPS，返回 $true 表示用 HTTPS。

        为什么要有这一问：

          HTTPS 是"能不能在浏览器里录音"的前提，但同时有两个代价——
          首次启用会把一张本地 CA 装进你的受信任根（Windows 会弹一次
          确认框），并且浏览器会对器局域网地址显示为"受信任"。这属于
          改动了系统信任设置，不能替用户静默决定，所以要问。

        默认值：
          * -NoTls 明确关掉
          * -Tls 明确打开
          * 都没有时按上次的选择（记在 state.json），默认 HTTPS。
            之所以默认 HTTPS：录音是这套启动器的主要用途之一，
            而 HTTP 下局域网地址一定录不了音，是个"看上去能用、实际不能用"
            的状态，比多问一句更糟。
    #>
    param(
        [switch]$Tls,
        [switch]$NoTls,
        [switch]$Yes
    )

    if ($NoTls) { return $false }
    if ($Tls) { return $true }

    # 记住上次的选择：用户既然特意关过，下次不要再问一遍。
    $state = Get-DshState
    $defaultHttps = $true
    if ($state -and (Test-HasProperty $state 'tlsEnabled')) {
        $defaultHttps = [bool]$state.tlsEnabled
    }

    if ($Yes -or -not (Test-InteractiveConsole)) { return $defaultHttps }

    Write-Host ''
    Write-Host '  连接方式' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '    HTTPS（推荐）：浏览器视为安全连接，局域网设备也能录音/调用麦克风。' -ForegroundColor DarkGray
    Write-Host '    首次启用会把本启动器的本地 CA 加入当前用户的受信任根，' -ForegroundColor DarkGray
    Write-Host '    Windows 会弹一次「安全警告」框，需要你点「是」。' -ForegroundColor DarkGray
    Write-Host '    选 N 则纯 HTTP：不装任何证书，但局域网地址无法录音（127.0.0.1 除外）。' -ForegroundColor DarkGray
    Write-Host ''

    $hint = if ($defaultHttps) { 'Y' } else { 'N' }
    $answer = Read-ConfirmKey -Prompt '  是否启用 HTTPS？' -Default $hint
    return ($answer -eq 'Y')
}

function Start-DshWebServer {
    <#
        以分离进程启动 dsh web，轮询 stdout 直到拿到带 token 的 URL。
        返回 URL 与进程对象；进程不会随本脚本退出而结束。

        -Host 为空时沿用 dsh 的默认绑定（只监听回环），行为与以前完全一致。
        指定局域网地址时额外做两件事，缺一不可：

          1. 给 dsh 传 --host <ip>。它只接受"某个本机网卡的具体地址"，
             通配地址（0.0.0.0）会被明确拒绝，所以这里必须是具体 IP。
          2. 设置 DSHW_TRUSTED_HOSTS，把 <ip>:<port> 和 <ip> 声明为受信 authority。
             不设的话页面能打开（HTTP 200），但所有 /api/* 一律 401——
             实测 dsh-whale-widget 插件自带一层信任栅栏，Host 不是回环
             又没在 DSHW_TRUSTED_HOSTS 里声明时，它直接返回 403/401。
             这个环境变量是子进程继承的，不需要改 dsh 配置。

        注意绑到具体局域网 IP 之后回环就不可达了（实测 127.0.0.1 直接 refused），
        这是 Windows 的绑定语义，不是本脚本能绕过的。所以 --host 只在你明确
        要局域网访问时才会传，默认仍是回环。
    #>
    param(
        [Parameter(Mandatory)][string]$BinPath,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Workspace,
        # 要绑定的本机网卡地址；空串 = 不传 --host（默认回环）。
        [string]$HostAddress = '',
        # TLS：给出这两个路径就启用 HTTPS，空串 = 纯 HTTP。
        # 由 Initialize-DshTls 生成，这里只管把参数传给 dsh。
        [string]$TlsCertPath = '',
        [string]$TlsKeyPath = '',
        # 以普通权限（非提升令牌）启动服务。只在管理员窗口里且用户选择了
        # 普通权限时由调用方传入；普通窗口传了也无害（子进程本来就普通）。
        [switch]$DeElevated,
        [int]$WaitSeconds = 90
    )

    New-Item -ItemType Directory -Path $script:DshLauncher.LogDir -Force | Out-Null
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $stdoutLog = Join-Path $script:DshLauncher.LogDir "dsh-web-$stamp.log"
    $stderrLog = Join-Path $script:DshLauncher.LogDir "dsh-web-$stamp.err.log"

    # 确认 node 在 PATH 上。实际执行走 cmd.exe，靠的就是 PATH 解析，
    # 所以这里只是提前给出可读的报错，不再拿它的路径去拼命令行。
    $null = Get-Command node -ErrorAction Stop

    $argList = @("`"$BinPath`"", 'web', '--no-open', '--port', "$Port")
    if (-not [string]::IsNullOrWhiteSpace($HostAddress)) {
        $argList += @('--host', $HostAddress)
    }

    # HTTPS。两个参数必须成对出现，否则 dsh 会直接报错退出，
    # 所以这里额外挡一层：只给一个就当没给，由调用方负责报错。
    if (-not [string]::IsNullOrWhiteSpace($TlsCertPath) -and
        -not [string]::IsNullOrWhiteSpace($TlsKeyPath)) {
        $argList += @('--tls-cert', $TlsCertPath, '--tls-key', $TlsKeyPath)
    }

    # 由 cmd.exe 负责重定向，而不是 Start-Process -RedirectStandardOutput。
    #
    # 为什么：Start-Process 的重定向会用**独占**方式打开日志文件，而本脚本
    # 要用 Read-TextShared（FileShare.ReadWrite）去读它，两边一碰就失败，
    # 结果就是服务明明起来了、URL 也写进日志了，这里却一直读不到，最后
    # 白等满 $WaitSeconds 秒再报"未输出 URL"。
    # 实测复现：日志里已有 dsh web: http://192.168.101.32:3185/?token=…
    # 但解析结果为空。cmd 的 > 重定向允许别的进程共享读，和 Invoke-NpmText
    # 用的是同一条路。
    $cmdLine = '/c node ' + ((@($argList) | ForEach-Object {
        if ($_ -match '^\s|\s$') {
            '"' + $_ + '"'
        }
        elseif ($_ -match '\s' -and -not ($_ -match '^".*"$')) {
            '"' + $_ + '"'
        }
        else { $_ }
    }) -join ' ') + ' > "' + $stdoutLog + '" 2> "' + $stderrLog + '"'

    $startArgs = @{
        FilePath         = 'cmd.exe'
        ArgumentList     = $cmdLine
        WorkingDirectory = $Workspace
        WindowStyle      = 'Hidden'
        PassThru         = $true
    }

    # DSHW_TRUSTED_HOSTS：局域网绑定时要声明为受信 authority，否则页面能开
    # 但所有 /api/* 一律 401/403。两种形式都声明：带端口的（插件的权威比对
    # 用 host:port）和不带端口的（只比对 hostname 的路径用）。
    #   * 普通启动：子进程继承父进程环境，临时改本进程变量、启动后还原。
    #   * 普通权限启动（-DeElevated）：子进程环境块单独构造，变量直接并入。
    $trustedHosts = ''
    if (-not [string]::IsNullOrWhiteSpace($HostAddress)) {
        $declared = @("$HostAddress`:$Port", $HostAddress)
        $existingTrusted = [string]$env:DSHW_TRUSTED_HOSTS
        $trustedHosts = if ($existingTrusted) { $existingTrusted.Trim() + ',' + ($declared -join ',') } else { $declared -join ',' }
    }

    $process = $null
    if ($DeElevated) {
        # 管理员窗口里以普通权限启动：借 explorer 的非提升令牌派生 cmd/node。
        # 启动失败（找不到 explorer、令牌操作被策略拦截）时退回当前权限，
        # 并明确说出来——权限变了不能默默吞掉。
        Write-Note '以普通权限启动 DSH 服务（借用 explorer 的非提升令牌）'
        try {
            $extras = @{}
            if ($trustedHosts) { $extras['DSHW_TRUSTED_HOSTS'] = $trustedHosts }
            $deElevatedPid = Start-ProcessUnelevated `
                -CommandLine ('"' + $env:ComSpec + '" ' + $cmdLine) `
                -WorkingDirectory $Workspace `
                -ExtraEnvironment $extras
            try { $process = [System.Diagnostics.Process]::GetProcessById($deElevatedPid) } catch { $process = $null }
        }
        catch {
            Write-Warn2 "以普通权限启动失败：$($_.Exception.Message)"
            Write-Warn2 '改用当前窗口权限继续启动'
            $process = Start-Process @startArgs
        }
    }
    else {
        # Start-Process 没法给子进程单独设环境变量，但子进程会继承父进程的。
        # 这里临时改本进程的 DSHW_TRUSTED_HOSTS，启动后立刻还原，效果一样且不碰
        # BeginOutputReadLine（那个在 5.1 下会让进程静默退出，见 CONTRIBUTING）。
        $previousTrusted = $env:DSHW_TRUSTED_HOSTS
        $hadPreviousTrusted = Test-Path Env:\DSHW_TRUSTED_HOSTS
        try {
            if ($trustedHosts) { $env:DSHW_TRUSTED_HOSTS = $trustedHosts }
            $process = Start-Process @startArgs
        }
        finally {
            if ($hadPreviousTrusted) { $env:DSHW_TRUSTED_HOSTS = $previousTrusted }
            else { Remove-Item Env:\DSHW_TRUSTED_HOSTS -ErrorAction SilentlyContinue }
        }
    }

    Write-Note "日志: $stdoutLog"

    $url = $null
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    # 增量扫描：每轮只读日志新增的完整行，不在轮询里反复重读整个文件
    # （DSH 启动输出可达几十 MB，整读会放大成百次的磁盘读）。
    $scanPos = 0L

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 400

        $scanned = Get-NewCompleteLines -Path $stdoutLog -Position $scanPos
        if ($scanned.Text) {
            $scanPos = $scanned.Position
            # https? 都要认：启用 TLS 后 dsh 打印的是 https://…
            $match = [regex]::Match($scanned.Text, 'dsh web:\s*(https?://\S+)')
            if ($match.Success) { $url = $match.Groups[1].Value; break }
        }

        if ($process -and $process.HasExited) { break }
    }

    if (-not $url) {
        # 兜底：URL 可能落在增量扫描的间隙里（比如进程刚退出、最后一行
        # 后面没有更多输出），下结论前把整个日志完整读一遍再找一次。
        $finalText = Read-TextShared -Path $stdoutLog
        $finalMatch = [regex]::Match($finalText, 'dsh web:\s*(https?://\S+)')
        if ($finalMatch.Success) { $url = $finalMatch.Groups[1].Value }
    }

    if (-not $url) {
        $detail = ''
        if (Test-Path $stderrLog) {
            $detail = (Read-TextShared -Path $stderrLog).Trim()
        }
        if (-not $detail -and (Test-Path $stdoutLog)) {
            $detail = (Read-TextShared -Path $stdoutLog).Trim()
        }
        $exited = if ($process -and $process.HasExited) { "（进程已退出，退出码 $($process.ExitCode)）" } else { '（进程仍在运行但未输出 URL）' }
        throw "启动 dsh web 失败 $exited`n$detail"
    }

    # 现在 $process 是 cmd.exe 的外壳 PID（为了能共享读日志，见上面的注释），
    # 而登记/停止/内存统计要的都是**真正的 node PID**。从 netstat 反查：
    # 这个端口上正在 LISTENING 的那个才是我们的服务。
    $servicePid = 0
    for ($i = 0; $i -lt 25; $i++) {
        $map = Get-ListeningMap
        if ($map.ContainsKey($Port)) { $servicePid = [int]$map[$Port]; break }
        Start-Sleep -Milliseconds 200
    }
    if ($servicePid -le 0) {
        throw "服务已打印 URL（$url），但在端口 $Port 上找不到监听进程，无法登记实例。"
    }

    [pscustomobject]@{
        Url        = $url
        HostAddress = $HostAddress
        # 真正的服务进程（node）。Process 保留外壳，便于失败时收尾。
        ServiceId  = $servicePid
        Process    = $process
        StdoutLog  = $stdoutLog
        StderrLog  = $stderrLog
    }
}

# ---------------------------------------------------------------------------
# 管理员窗口里以普通权限启动子进程
# ---------------------------------------------------------------------------
#
# 场景：启动器窗口以管理员运行、但用户选择了普通权限的 DSH 服务。子进程
# 默认继承父进程的提升令牌，要用 CreateProcessWithTokenW 借一个非提升令牌
# 来派生。令牌从 explorer.exe 借：它是用户登录 shell，一定以未提升令牌在跑，
# 且和当前用户同属一个会话。

function Initialize-DeElevateHelpers {
    if ('DshDeElevate.Native' -as [type]) { return }

    $cs = @'
using System;
using System.Runtime.InteropServices;

namespace DshDeElevate
{
    public static class Native
    {
        public static int LastError;

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr h);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr hProcess, uint dwDesiredAccess, out IntPtr hToken);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool DuplicateTokenEx(IntPtr hExistingToken, uint dwDesiredAccess, IntPtr lpTokenAttributes, int impersonationLevel, int tokenType, out IntPtr phNewToken);

        [DllImport("advapi32.dll", SetLastError = true, EntryPoint = "CreateProcessWithTokenW", CharSet = CharSet.Unicode)]
        private static extern bool CreateProcessWithToken(IntPtr hToken, uint dwLogonFlags, string lpApplicationName, string lpCommandLine, uint dwCreationFlags, [MarshalAs(UnmanagedType.LPWStr)] string lpEnvironment, string lpCurrentDirectory, ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO
        {
            public uint cb;
            public string lpReserved;
            public string lpDesktop;
            public string lpTitle;
            public uint dwX;
            public uint dwY;
            public uint dwXSize;
            public uint dwYSize;
            public uint dwXCountChars;
            public uint dwYCountChars;
            public uint dwFillAttribute;
            public uint dwFlags;
            public ushort wShowWindow;
            public ushort cbReserved2;
            public IntPtr lpReserved2;
            public IntPtr hStdInput;
            public IntPtr hStdOutput;
            public IntPtr hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_INFORMATION
        {
            public IntPtr hProcess;
            public IntPtr hThread;
            public int dwProcessId;
            public int dwThreadId;
        }

        private const uint TOKEN_ASSIGN_PRIMARY = 0x0001;
        private const uint TOKEN_DUPLICATE = 0x0002;
        private const uint TOKEN_IMPERSONATE = 0x0004;
        private const uint TOKEN_QUERY = 0x0008;
        private const uint PROCESS_QUERY_INFORMATION = 0x0400;
        private const int SecurityImpersonation = 2;
        private const int TokenPrimary = 1;
        private const uint LOGON_WITH_PROFILE = 0x00000001;
        private const uint CREATE_UNICODE_ENVIRONMENT = 0x00000400;
        private const uint STARTF_USESHOWWINDOW = 0x00000001;
        private const ushort SW_HIDE = 0;

        public static int LaunchUnelevated(int shellPid, string commandLine, string workingDirectory, string environmentBlock)
        {
            LastError = 0;
            IntPtr shell = OpenProcess(PROCESS_QUERY_INFORMATION, false, shellPid);
            if (shell == IntPtr.Zero) { LastError = Marshal.GetLastWin32Error(); return -1; }

            IntPtr token = IntPtr.Zero;
            IntPtr dup = IntPtr.Zero;
            IntPtr procHandle = IntPtr.Zero;
            IntPtr threadHandle = IntPtr.Zero;
            try
            {
                if (!OpenProcessToken(shell, TOKEN_ASSIGN_PRIMARY | TOKEN_DUPLICATE | TOKEN_QUERY, out token))
                { LastError = Marshal.GetLastWin32Error(); return -1; }

                if (!DuplicateTokenEx(token, TOKEN_ASSIGN_PRIMARY | TOKEN_DUPLICATE | TOKEN_QUERY | TOKEN_IMPERSONATE, IntPtr.Zero, SecurityImpersonation, TokenPrimary, out dup))
                { LastError = Marshal.GetLastWin32Error(); return -1; }

                var si = new STARTUPINFO();
                si.cb = (uint)Marshal.SizeOf(typeof(STARTUPINFO));
                si.dwFlags = STARTF_USESHOWWINDOW;
                si.wShowWindow = SW_HIDE;

                PROCESS_INFORMATION pi;
                if (!CreateProcessWithToken(dup, LOGON_WITH_PROFILE, null, commandLine, CREATE_UNICODE_ENVIRONMENT, environmentBlock,
                        string.IsNullOrEmpty(workingDirectory) ? null : workingDirectory, ref si, out pi))
                { LastError = Marshal.GetLastWin32Error(); return -1; }

                procHandle = pi.hProcess;
                threadHandle = pi.hThread;
                return pi.dwProcessId;
            }
            finally
            {
                if (procHandle != IntPtr.Zero) CloseHandle(procHandle);
                if (threadHandle != IntPtr.Zero) CloseHandle(threadHandle);
                if (dup != IntPtr.Zero) CloseHandle(dup);
                if (token != IntPtr.Zero) CloseHandle(token);
                CloseHandle(shell);
            }
        }
    }
}
'@

    Add-Type -TypeDefinition $cs -Language CSharp
}

function Start-ProcessUnelevated {
    <#
        以普通权限（非提升令牌）启动一个进程，返回子进程 PID。

        令牌借自 explorer.exe：用户登录 shell 永远以未提升令牌运行。要求调用
        方本身是管理员进程（CreateProcessWithTokenW 需要 SeIncreaseQuotaPrivilege），
        普通窗口没有调用的必要——它的子进程本来就是普通权限。

        -CommandLine 是完整命令行（第一个 token 是可执行文件）。
        -ExtraEnvironment 合并进子进程环境块（默认继承当前进程的全部环境）。
    #>
    param(
        [Parameter(Mandatory)][string]$CommandLine,
        [string]$WorkingDirectory = '',
        [hashtable]$ExtraEnvironment = @{}
    )

    Initialize-DeElevateHelpers

    $shell = @(Get-Process -Name explorer -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($shell.Count -eq 0 -or -not $shell[0]) {
        throw '找不到 explorer.exe（用户登录 shell），无法借用非提升令牌。'
    }

    # 环境块：UTF-16 的 "NAME=VALUE" 串，以单个 null 分隔、双 null 结尾。
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($entry in [System.Environment]::GetEnvironmentVariables().GetEnumerator()) {
        if ($entry.Key -ieq 'DSHW_TRUSTED_HOSTS') { continue }   # 让额外变量接管
        $lines.Add(('{0}={1}' -f $entry.Key, $entry.Value))
    }
    foreach ($key in $ExtraEnvironment.Keys) {
        $lines.Add(('{0}={1}' -f $key, $ExtraEnvironment[$key]))
    }
    $envBlock = (($lines -join [string][char]0) + [char]0 + [char]0)

    $childPid = [DshDeElevate.Native]::LaunchUnelevated([int]$shell[0].Id, $CommandLine, $WorkingDirectory, $envBlock)
    if ($childPid -le 0) {
        throw "借用非提升令牌启动失败（Win32 错误码 $([DshDeElevate.Native]::LastError)）。"
    }
    return [int]$childPid
}

# ---------------------------------------------------------------------------
# 进程锁定（keep-alive 守护）
# ---------------------------------------------------------------------------
#
# 「进程锁定」：启动完成后，启动它的这个窗口留在原地盯着 DSH 进程；
# 服务意外退出就按本次启动用的同一组参数（端口 / 绑定地址 / TLS / 工作区）
# 自动拉起，并且不打开浏览器——新拉起的实例 token 会换，新地址直接打印
# 在窗口里。窗口一关监视就结束；服务本身是分离进程，不受影响。
#
# 检测必须便宜：主判据用 Get-Process 看 PID 还在不在（纯内存查询，不产生
# 磁盘读），要跑一次 netstat 的端口监听核查只作为每 30 秒一次的背巡——
# 兜住「进程还在但端口已经没了」的僵死情况，也顺带认领外部重启的新 PID。

function Select-KeepAliveEnabled {
    <#
        决定这次启动是否启用进程锁定。

        返回 Enabled（是否启用）与 Authoritative（这个选择是否来自用户的
        明确意愿）。只有 Authoritative 的结果才写进 state.json：
          * -KeepAlive / -NoKeepAlive 显式给出 -> 照办并记录；
          * 交互控制台 -> 问一句，默认沿用上次的选择；
          * 脚本/计划任务（-Yes 或非交互）且没给开关 -> 不启用也不记录，
            免得自动化流程被一个不会退出的监视循环卡住。
    #>
    param(
        [switch]$KeepAlive,
        [switch]$NoKeepAlive,
        [switch]$Yes
    )

    if ($NoKeepAlive) { return [pscustomobject]@{ Enabled = $false; Authoritative = $true } }
    if ($KeepAlive)   { return [pscustomobject]@{ Enabled = $true;  Authoritative = $true } }

    $default = $false
    $state = Get-DshState
    if ($state -and (Test-HasProperty $state 'keepAlive')) { $default = [bool]$state.keepAlive }

    if ($Yes -or -not (Test-InteractiveConsole)) {
        return [pscustomobject]@{ Enabled = $false; Authoritative = $false }
    }

    Write-Host ''
    Write-Host '  进程锁定' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '    启用后本窗口会一直监视 DSH 进程：服务意外退出（崩溃、被误杀）时' -ForegroundColor DarkGray
    Write-Host '    按本次启动的设置自动拉起，不自动打开浏览器。' -ForegroundColor DarkGray
    Write-Host '    监视期间请保持本窗口开启；按 Q 随时结束监视（服务继续运行）。' -ForegroundColor DarkGray
    Write-Host ''

    $hint = if ($default) { 'Y' } else { 'N' }
    $answer = Read-ConfirmKey -Prompt '  是否启用进程锁定？' -Default $hint
    return [pscustomobject]@{ Enabled = ($answer -eq 'Y'); Authoritative = $true }
}

function Select-AdminLaunch {
    <#
        决定这次 DSH 服务用什么权限跑，返回 Yes（要管理员权限）与
        Authoritative（选择是否来自用户的明确意愿，只有它才写进 state.json）。

          * -Admin / -NoAdmin 显式给出 -> 照办并记录；
          * 交互控制台 -> 问一句，默认沿用上次的选择（state.json 的 runElevated）；
          * 脚本/计划任务（-Yes 或非交互）且没给开关 -> 不问也不记录，
            按当前窗口令牌原样继承，绝不中途重开窗口打断自动化。

        Yes 的含义由当前窗口权限决定（调用方负责执行）：
          窗口非管理员 + Yes -> 提权重开启动脚本；
          窗口已是管理员 + 非 Yes -> DSH 服务改用普通权限（非提升令牌）启动。
    #>
    param(
        [switch]$Admin,
        [switch]$NoAdmin,
        [switch]$Yes
    )

    $currentlyElevated = Test-IsElevated

    if ($NoAdmin) { return [pscustomobject]@{ Yes = $false; Authoritative = $true } }
    if ($Admin)   { return [pscustomobject]@{ Yes = $true;  Authoritative = $true } }

    $default = $false
    $state = Get-DshState
    if ($state -and (Test-HasProperty $state 'runElevated')) { $default = [bool]$state.runElevated }

    if ($Yes -or -not (Test-InteractiveConsole)) {
        return [pscustomobject]@{ Yes = $currentlyElevated; Authoritative = $false }
    }

    Write-Host ''
    Write-Host '  管理员权限' -ForegroundColor Cyan
    Write-Host ''
    if ($currentlyElevated) {
        Write-Host '    当前窗口已是管理员权限。' -ForegroundColor DarkGray
        Write-Host '    选 N 会以普通权限启动 DSH 服务（本窗口保持管理员）。' -ForegroundColor DarkGray
    }
    else {
        Write-Host '    选 Y 会弹出 UAC 授权，并在新的管理员窗口里继续启动。' -ForegroundColor DarkGray
        Write-Host '    注意：DSH 会话里执行的命令也会继承管理员权限，确有需要再选。' -ForegroundColor DarkGray
    }
    Write-Host ''

    $hint = if ($default) { 'Y' } else { 'N' }
    $answer = Read-ConfirmKey -Prompt '  是否以管理员权限启动 DSH？' -Default $hint
    return [pscustomobject]@{ Yes = ($answer -eq 'Y'); Authoritative = $true }
}

function Test-ProcessAlive {
    <#
        进程是否还在。Get-Process 是纯内存查询，适合放进周期检测里反复调用。
    #>
    param([Parameter(Mandatory)][int]$ProcessId)

    try {
        $null = Get-Process -Id $ProcessId -ErrorAction Stop
        return $true
    }
    catch { return $false }
}

function Write-KeepAliveStatusLine {
    <#
        监视期的单行原地刷新状态。规矩与 Write-VolumeLine 相同：
        宽度按显示列数算、整行补满覆盖上一帧、绝不折行。
    #>
    param(
        [Parameter(Mandatory)][timespan]$Elapsed,
        [int]$Restarts = 0
    )

    $width = Get-ConsoleDisplayWidth
    $limit = [Math]::Max(20, $width - 1)
    $ts = $Elapsed.ToString('hh\:mm\:ss')

    $candidates = @(
        ("  锁定监视中  已运行 {0}  自动拉起 {1} 次  按 Q 结束监视（服务继续运行）" -f $ts, $Restarts),
        ("  锁定监视中  已运行 {0}  自动拉起 {1} 次  按 Q 结束监视" -f $ts, $Restarts),
        ("  锁定监视中  已运行 {0}" -f $ts)
    )

    $line = $candidates[$candidates.Count - 1]
    foreach ($candidate in $candidates) {
        if ((Measure-DisplayWidth -Text $candidate) -le $limit) { $line = $candidate; break }
    }

    $pad = [Math]::Max(0, $limit - (Measure-DisplayWidth -Text $line))
    Write-Host ("`r" + $line + (' ' * $pad)) -NoNewline -ForegroundColor DarkGray
}

function Invoke-DshKeepAliveWatch {
    <#
        进程锁定监视循环。只活在启动它的这个控制台里，不注册任何系统组件。

        拉起策略：
          * 发现进程退出，或连续两次端口背巡都查不到监听 -> 等端口释放，
            按原参数重新 Start-DshWebServer；不打开浏览器，新的带 token
            地址直接打印（token 每次启动都会换，旧地址作废）。
          * 连续 $MaxConsecutiveFailures 次拉起失败就停止监视——多半是
            配置或端口出了需要人看的问题，无脑重试只会刷屏。
          * 按 Q 结束监视，服务继续运行。
    #>
    param(
        # Start-DshWebServer 的参数（BinPath/Port/Workspace/HostAddress/TLS/WaitSeconds）。
        [Parameter(Mandatory)][hashtable]$LaunchArgs,
        [Parameter(Mandatory)][int]$Port,
        # 刚启动（或复用）的服务 PID，监视从它开始；0 表示未知，靠端口背巡认领。
        [int]$ServiceId = 0,
        [int]$PollSeconds = 5,
        [int]$MaxConsecutiveFailures = 3
    )

    $restarts = 0
    $failures = 0
    $portMissStreak = 0
    $currentPid = [int]$ServiceId
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastPollMs = -1.0
    $lastPortMs = -1.0

    Write-Note ('监视间隔 {0} 秒，端口核查 30 秒一次；关掉本窗口即结束监视（服务继续运行）' -f $PollSeconds)
    Write-Host ''

    while ($true) {
        Start-Sleep -Milliseconds 400

        # 退出键：随时可按，服务不受影响。
        if (Test-CancelKeyPressed -Key 'Q') {
            Clear-VolumeLine
            Write-Host ''
            Write-Note '已结束进程锁定监视，服务继续运行'
            return [pscustomobject]@{ Restarts = $restarts; EndedBy = 'user' }
        }

        $nowMs = $sw.Elapsed.TotalMilliseconds
        $doPoll = ($lastPollMs -lt 0) -or (($nowMs - $lastPollMs) -ge ($PollSeconds * 1000))
        $doPort = ($lastPortMs -lt 0) -or (($nowMs - $lastPortMs) -ge 30000)

        if (-not $doPoll -and -not $doPort) {
            Write-KeepAliveStatusLine -Elapsed $sw.Elapsed -Restarts $restarts
            continue
        }

        $dead = $false
        if ($doPoll) {
            $lastPollMs = $nowMs
            # 主判据：进程还在不在。
            if ($currentPid -gt 0 -and -not (Test-ProcessAlive -ProcessId $currentPid)) { $dead = $true }
        }

        if ($doPort) {
            $lastPortMs = $nowMs
            try { $map = Get-ListeningMap } catch { $map = @{} }
            if ($map.ContainsKey($Port)) {
                $portMissStreak = 0
                # 端口被别人接手（例如用户在别处重启过服务）：认领新 PID 继续盯。
                $portPid = [int]$map[$Port]
                if ($portPid -ne $currentPid) { $currentPid = $portPid; $dead = $false }
            }
            else {
                # netstat 偶发失败会返回空表，连续两次查不到才认定端口没了。
                $portMissStreak++
                if ($portMissStreak -ge 2) { $dead = $true }
            }
        }

        if (-not $dead) {
            Write-KeepAliveStatusLine -Elapsed $sw.Elapsed -Restarts $restarts
            continue
        }

        # ---- 需要拉起 ------------------------------------------------------
        Clear-VolumeLine
        Write-Host ''
        Write-Step "检测到 DSH 服务退出，按原设置自动拉起（端口 $Port）"

        # 端口可能还处在释放过程中，最多等 10 秒。
        for ($i = 0; $i -lt 20; $i++) {
            if (Test-PortFree -Port $Port) { break }
            Start-Sleep -Milliseconds 500
        }

        try {
            $launch = Start-DshWebServer @LaunchArgs
            $restarts++
            $failures = 0
            $portMissStreak = 0
            $currentPid = [int]$launch.ServiceId
            # 给新进程留出绑定时间：端口核查与进程检测的计时都从现在起算，
            # 避免刚拉起就被判成「端口没人听」再触发一次。
            $lastPortMs = $sw.Elapsed.TotalMilliseconds
            $lastPollMs = $lastPortMs
            Write-Ok "已自动拉起 (PID $($launch.ServiceId))"
            Write-Note "新地址（token 已更换，旧地址作废）: $($launch.Url)"
        }
        catch {
            $failures++
            Write-Fail "自动拉起失败（第 $failures 次）：$($_.Exception.Message)"
            if ($failures -ge $MaxConsecutiveFailures) {
                Write-Warn2 "连续 $failures 次拉起失败，停止监视。请查看 logs 目录下的 dsh-web-*.log。"
                return [pscustomobject]@{ Restarts = $restarts; EndedBy = 'failures' }
            }
            Write-Note "稍后自动重试（最多再试 $($MaxConsecutiveFailures - $failures) 次）"
        }
    }
}

# ---------------------------------------------------------------------------
# 局域网 HTTPS
# ---------------------------------------------------------------------------
#
# 为什么需要 HTTPS：
#
#   Chrome 只在"安全上下文"（secure context）里向网页开放 getUserMedia，
#   也就是 navigator.mediaDevices。通过局域网 IP + http:// 打开的页面不是
#   安全上下文（只有 http://localhost 和 127.0.0.1 被特例放行），于是
#   navigator.mediaDevices 直接是 undefined、录音按钮一点就报错。
#   同一台机器上用 127.0.0.1 能录音、换到手机上的 192.168.x.x 就不能，
#   正是这个原因。
#
#   把服务换成 https、并让浏览器信任这张证书，局域网地址就同属安全上下文，
#   录音、剪贴板、Service Worker 这些受限 API 随即可用。
#
# 证书策略：本地自建 CA 签发，而不是"一条自签叶子证书"。
#
#   直接自签叶子证书也能跑 HTTPS，但有两个坑：
#
#     1. 叶子证书一旦重新签发（换了 IP、过期重生成），浏览器要重新信任一次；
#        而 CA 只要信任一次，之后按需重签叶子都不用再动浏览器。
#     2. 叶子的 SAN 里必须列全"可能被访问的地址"。局域网 IP 是 DHCP 给的，
#        换路由器、换网络都会变；用 CA 就能在每次启动时按当前 IP 重签，
#        而不用重新走一遍"信任证书"的步骤。
#
#   所以这里生成两样东西，都放在 <launcher>\tls\ 下：
#
#     dsh-ca.crt          本地 CA 的公钥（PEM），用来装进信任根
#     dsh-ca.key          本地 CA 的私钥（PKCS#1 PEM），只在本机签叶子用
#     dsh-lan.crt         服务器证书链（叶子 + CA，PEM）——交给 dsh --tls-cert
#     dsh-lan.key         服务器私钥（PKCS#1 PEM）——交给 dsh --tls-key
#
#   私钥文件只放在当前用户目录里，并用 ACL 收窄到本人可读。

$script:DshTlsDirName = 'tls'

function Get-DshTlsDir {
    Join-Path $script:DshLauncher.Home $script:DshTlsDirName
}

function Get-DshTlsPaths {
    $dir = Get-DshTlsDir
    [pscustomobject]@{
        Dir       = $dir
        CaCrt     = Join-Path $dir 'dsh-ca.crt'
        CaKey     = Join-Path $dir 'dsh-ca.key'
        ServerCrt = Join-Path $dir 'dsh-lan.crt'
        ServerKey = Join-Path $dir 'dsh-lan.key'
        StateFile = Join-Path $dir 'dsh-tls.json'
    }
}

function ConvertTo-DerLength {
    <#
        DER 长度字段。短形式（<128）一字节，长形式 0x80|n 后跟 n 字节大端。
        自己写是因为 Windows PowerShell 5.1 里拿不到现成的 DER 编码器。
    #>
    param([Parameter(Mandatory)][int]$Length)

    if ($Length -lt 128) { return , ([byte[]]@([byte]$Length)) }

    $bytes = @()
    $value = $Length
    while ($value -gt 0) {
        $bytes = @([byte]($value -band 0xFF)) + $bytes
        $value = [math]::Floor($value / 256)
    }
    return , ([byte[]](@([byte](0x80 -bor $bytes.Count)) + $bytes))
}

function New-DerTlv {
    <#
        DER 的 tag-length-value 三元组。
    #>
    param(
        [Parameter(Mandatory)][byte]$Tag,
        [Parameter(Mandatory)][byte[]]$Content
    )

    $lenBytes = ConvertTo-DerLength -Length $Content.Length
    $out = New-Object byte[] (1 + $lenBytes.Length + $Content.Length)
    $out[0] = $Tag
    [Array]::Copy($lenBytes, 0, $out, 1, $lenBytes.Length)
    [Array]::Copy($Content, 0, $out, (1 + $lenBytes.Length), $Content.Length)
    return , $out
}

function New-DerInteger {
    <#
        DER INTEGER。入参是大端字节序的绝对值（即 RFC 3447 里各参数的自然序）。
        RSAParameters 给的是小端序，调用方负责先翻转。
    #>
    param([Parameter(Mandatory)][byte[]]$Value)

    # 去掉前导 0，但至少留一字节。
    $i = 0
    while ($i -lt ($Value.Length - 1) -and $Value[$i] -eq 0) { $i++ }
    $body = New-Object byte[] ($Value.Length - $i)
    [Array]::Copy($Value, $i, $body, 0, $body.Length)

    # 最高位是 1 时 DER 要求补一个 0x00，否则会被读成负数。
    if (($body[0] -band 0x80) -ne 0) {
        $body = [byte[]](@([byte]0) + $body)
    }

    return , (New-DerTlv -Tag 0x02 -Content $body)
}

function ConvertTo-Pkcs1Pem {
    <#
        把 RSA 私钥序列化成 PKCS#1 的 "RSA PRIVATE KEY" PEM。

        为什么不直接用现成 API：Windows PowerShell 5.1 跑在 .NET Framework 上，
        RSACng / RSACryptoServiceProvider 都没有 ExportPkcs8PrivateKeyPem，
        也没有 ExportRSAPrivateKey；ImportPkcs8PrivateKey 同样没有。
        而 cmd.exe 选中 node 走的是系统默认的 powershell 还是 pwsh 由用户环境决定，
        两条路都必须能出可用的私钥，所以这里自己拼 DER。

        生成的 PEM 用 node crypto.createPrivateKey 与 openssl 双向验证过。

        关键点：RSAParameters 的各字段**本身就是大端序**（实测 P*Q 与
        Modulus 按大端直接相乘相等），所以这里直接当大端用，绝不能再翻转。
        早先版本多做了一次 ConvertTo-BigEndianBytes，结果写出的私钥虽然
        能被 node 解析，模数却和证书对不上，dsh 启动时报
        "certificate and key pair: key values mismatch"。
    #>
    param([Parameter(Mandatory)][System.Security.Cryptography.RSAParameters]$Parameters)

    # PKCS#1 RSAPrivateKey ::= SEQUENCE { version, n, e, d, p, q, dp, dq, qi }
    $fields = @(
        (New-DerInteger -Value ([byte[]]@(0))),
        (New-DerInteger -Value $Parameters.Modulus),
        (New-DerInteger -Value $Parameters.Exponent),
        (New-DerInteger -Value $Parameters.D),
        (New-DerInteger -Value $Parameters.P),
        (New-DerInteger -Value $Parameters.Q),
        (New-DerInteger -Value $Parameters.DP),
        (New-DerInteger -Value $Parameters.DQ),
        (New-DerInteger -Value $Parameters.InverseQ)
    )

    $total = ($fields | ForEach-Object { $_.Length } | Measure-Object -Sum).Sum
    $seq = New-Object byte[] $total
    $offset = 0
    foreach ($f in $fields) {
        [Array]::Copy($f, 0, $seq, $offset, $f.Length)
        $offset += $f.Length
    }

    $der = New-DerTlv -Tag 0x30 -Content $seq
    $base64 = [Convert]::ToBase64String($der)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("-----BEGIN RSA PRIVATE KEY-----`n")
    for ($i = 0; $i -lt $base64.Length; $i += 64) {
        $n = [Math]::Min(64, $base64.Length - $i)
        [void]$sb.Append($base64.Substring($i, $n)).Append("`n")
    }
    [void]$sb.Append("-----END RSA PRIVATE KEY-----`n")
    return $sb.ToString()
}

function ConvertTo-Pem {
    <#
        Base64 -> PEM。$Label 例如 'CERTIFICATE' / 'PRIVATE KEY'。
        用 LF 换行：node 的 PEM 解析两种都吃，但 LF 不会在跨工具复制时
        被当成 CRLF 双重转义。
    #>
    param(
        [Parameter(Mandatory)][byte[]]$Bytes,
        [Parameter(Mandatory)][string]$Label
    )

    $base64 = [Convert]::ToBase64String($Bytes)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("-----BEGIN $Label-----`n")
    for ($i = 0; $i -lt $base64.Length; $i += 64) {
        $n = [Math]::Min(64, $base64.Length - $i)
        [void]$sb.Append($base64.Substring($i, $n)).Append("`n")
    }
    [void]$sb.Append("-----END $Label-----`n")
    return $sb.ToString()
}

function Protect-DshTlsFile {
    <#
        把私钥文件的 ACL 收窄到"当前用户 + SYSTEM"。

        默认继承的 ACL 通常还带着 Users/Everyone 的可读权限，局域网里
        别的账户（或共享目录里的其他机器）能直接拷走私钥，等同于把
        这张 CA 的签发权交出去。这里显式断开继承，只留必要的主体。
    #>
    param([Parameter(Mandatory)][string]$Path)

    try {
        $acl = Get-Acl -Path $Path
        $acl.SetAccessRuleProtection($true, $false)

        foreach ($rule in @($acl.Access)) {
            $acl.RemoveAccessRule($rule) | Out-Null
        }

        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        foreach ($who in @($me, 'NT AUTHORITY\SYSTEM')) {
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $who, 'FullControl', 'Allow'))) | Out-Null
        }

        Set-Acl -Path $Path -AclObject $acl
    }
    catch {
        # 受限环境（或非 NTFS）下改不动 ACL 不算致命：证书照样能用。
        # 但不能静默——私钥留在宽权限下是要说清楚的。
        Write-Warn2 "没能收窄 $([System.IO.Path]::GetFileName($Path)) 的访问权限：$($_.Exception.Message)"
    }
}

function Write-DshTlsFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content,
        [switch]$Secret
    )

    # UTF8 无 BOM：带 BOM 的 PEM 会让 node 当成非法内容。
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
    if ($Secret) { Protect-DshTlsFile -Path $Path }
}

function Get-LocalHostNames {
    <#
        证书 SAN 里的 DNS 名字。
        只放本机名和 localhost：泛化的 "*.lan" 之类既不被浏览器认可，
        也会让证书看起来比实际需要的更宽。
    #>
    $names = @('localhost')
    try {
        $hostName = [System.Net.Dns]::GetHostName()
        if ($hostName) { $names += $hostName }
    }
    catch { }
    try {
        $fqdn = [System.Net.Dns]::GetHostEntry([System.Net.Dns]::GetHostName()).HostName
        if ($fqdn) { $names += $fqdn }
    }
    catch { }

    return @($names | Where-Object { $_ } | Select-Object -Unique)
}

function New-DshLocalCa {
    <#
        新建本地 CA。只在没有可用 CA 时调用一次。

        用 CertificateRequest 而不是 New-SelfSignedCertificate：
        后者虽好写，但它的 -TextExtension 语法不接受 IP 类型的 SAN
        （实测报 "IP=127.0.0.1: 参数错误 0x80070057"），而 IP 正是这里
        最需要的扩展项。CertificateRequest + SubjectAlternativeNameBuilder
        在 PS 5.1 与 7 上都可用（.NET Framework 4.7.2+ 起）。
    #>
    $paths = Get-DshTlsPaths

    $rsa = [System.Security.Cryptography.RSA]::Create(3072)
    try {
        $req = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest(
            'CN=DSH Launcher Local CA, O=DSH Launcher',
            $rsa,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)

        # 基本约束：CA=TRUE 且 pathlen=1（允许它签叶子，不允许再签下级 CA）。
        $req.CertificateExtensions.Add(
            (New-Object System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension($true, $true, 1, $true)))

        # 用途：签证书 + 签 CRL。
        # 枚举之间用 -bor 在 PowerShell 里会去找 op_BitwiseOr 而失败，
        # 所以先转整数按位或、再转回枚举。
        $caUsage = [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags](
            [int][System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign -bor
            [int][System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::CrlSign -bor
            [int][System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature)
        $req.CertificateExtensions.Add(
            (New-Object System.Security.Cryptography.X509Certificates.X509KeyUsageExtension($caUsage, $true)))

        # 主题唯一标识：没有它，Windows 在同一主题有多张 CA 时可能选错。
        $req.CertificateExtensions.Add(
            (New-Object System.Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension($req.PublicKey, $false)))

        $cert = $req.CreateSelfSigned(
            [DateTimeOffset]::Now.AddDays(-1),
            [DateTimeOffset]::Now.AddYears(10))

        # CA 私钥要能长期复用，所以落盘保存。
        # 一律写 PKCS#1：ConvertFrom-PemPrivateKey 只实现这一条解析路径，
        # 两个 PowerShell 版本写出的文件格式因此完全一致。
        $keyPem = ConvertTo-Pkcs1Pem -Parameters $rsa.ExportParameters($true)

        Write-DshTlsFile -Path $paths.CaCrt -Content (ConvertTo-Pem -Bytes $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert) -Label 'CERTIFICATE')
        Write-DshTlsFile -Path $paths.CaKey -Content $keyPem -Secret

        return $cert
    }
    finally {
        $rsa.Dispose()
    }
}

function Get-DshLocalCa {
    <#
        读取已存在的本地 CA（公钥 + 私钥）。

        三者缺一就不能用来签叶子：证书不见了、私钥不见了、或者两者不配对
        （用户手工拷过文件）都会让签出来的链无法验证。任一情况返回 $null，
        交给调用方重新生成。
    #>
    $paths = Get-DshTlsPaths
    if (-not (Test-Path $paths.CaCrt)) { return $null }
    if (-not (Test-Path $paths.CaKey)) { return $null }

    try {
        $pem = [System.IO.File]::ReadAllText($paths.CaCrt)
        $cert = ConvertFrom-PemCertificate -Pem $pem
        if (-not $cert) { return $null }

        $keyPem = [System.IO.File]::ReadAllText($paths.CaKey)
        $rsa = ConvertFrom-PemPrivateKey -Pem $keyPem
        if (-not $rsa) { return $null }

        # X509Certificate2.CopyWithPrivateKey(RSA) 是扩展方法，PowerShell 不会
        # 自动把它当实例方法解析，必须直接调静态类。
        $withKey = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::CopyWithPrivateKey($cert, $rsa)
        return $withKey
    }
    catch { return $null }
    finally {
        if ($rsa) { $rsa.Dispose() }
    }
}

function ConvertFrom-PemCertificate {
    <#
        取 PEM 里第一张证书。5.1 上 X509Certificate2 没有 ImportFromPem，
        统一走 CreateFromCertPem 的等价路径：剥掉头尾再 FromBase64String。
    #>
    param([Parameter(Mandatory)][string]$Pem)

    $m = [regex]::Match($Pem, '(?s)-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----')
    if (-not $m.Success) { return $null }
    $b64 = ($m.Groups[1].Value -replace '\s', '')
    $der = [Convert]::FromBase64String($b64)
    return (New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(, $der))
}

function ConvertFrom-PemPrivateKey {
    <#
        读 RSA 私钥。

        不用 ImportRSAPrivateKey / ImportPkcs8PrivateKey：这两个 API 是
        .NET Core 3.0 才有的，Windows PowerShell 5.1 跑在 .NET Framework 上
        根本没有这两个方法（实测 MethodNotFound）。而 cmd 决定用 pwsh 还是
        powershell 取决于用户机器，两条路都要能读。

        所以这里自己解析 DER。格式是固定的——本脚本写出去的一律是 PKCS#1，
        在 5.1 和 7 上都是同一个格式，这里也就只需要一条解析路径：

          RSAPrivateKey ::= SEQUENCE {
              version(0), n, e, d, p, q, dp, dq, qi   -- 9 个 INTEGER
          }

        解析结果交给 ImportParameters，这个 API 两个框架都有。
    #>
    param([Parameter(Mandatory)][string]$Pem)

    if ($Pem -notmatch '-----BEGIN RSA PRIVATE KEY-----') { return $null }

    $m = [regex]::Match($Pem, '(?s)-----BEGIN RSA PRIVATE KEY-----(.*?)-----END RSA PRIVATE KEY-----')
    if (-not $m.Success) { return $null }

    $der = [Convert]::FromBase64String(($m.Groups[1].Value -replace '\s', ''))

    # --- 最小 DER 读取器 -------------------------------------------------
    try {
        # 一次读一个 TLV，游标按引用推进。
        $nextTlv = {
            param([byte[]]$buf, [ref]$p, [byte]$tag)
            if ($p.Value -ge $buf.Length) { throw 'DER 截断：读取标签时越界' }
            if ($buf[$p.Value] -ne $tag) {
                throw ("DER 标签不符：期望 0x{0:X2}，实际 0x{1:X2}" -f $tag, $buf[$p.Value])
            }
            $p.Value++
            if ($p.Value -ge $buf.Length) { throw 'DER 截断：读取长度时越界' }

            $len = [int]$buf[$p.Value]; $p.Value++
            if (($len -band 0x80) -ne 0) {
                $n = $len -band 0x7F
                if ($n -le 0 -or $n -gt 4) { throw 'DER 长度字段不受支持' }
                $len = 0
                for ($i = 0; $i -lt $n; $i++) {
                    $len = ($len * 256) + [int]$buf[$p.Value]
                    $p.Value++
                }
            }
            if ($p.Value + $len -gt $buf.Length) { throw 'DER 截断：内容越界' }

            $b = New-Object byte[] $len
            [Array]::Copy($buf, $p.Value, $b, 0, $len)
            $p.Value += $len
            return , $b
        }

        # INTEGER 在 DER 里是大端、可带前导 0。
        # 去掉前导 0 后直接交给 RSAParameters：它的字段本身就是大端序
        # （见 ConvertTo-Pkcs1Pem 的说明），因此这里不做任何字节翻转。
        $asUIntBE = {
            param([byte[]]$body)
            $i = 0
            while ($i -lt ($body.Length - 1) -and $body[$i] -eq 0) { $i++ }
            $v = New-Object byte[] ($body.Length - $i)
            [Array]::Copy($body, $i, $v, 0, $v.Length)
            return , $v
        }

        # 外层 SEQUENCE：先把整个序列体取出来，再在里面按字段顺序读。
        $outerPos = 0
        $seq = & $nextTlv $der ([ref]$outerPos) ([byte]0x30)

        $p = 0
        $null = & $nextTlv $seq ([ref]$p) ([byte]0x02)   # version，固定 0
        $n = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))
        $e = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))
        $d = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))
        $pr = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))
        $qr = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))
        $dp = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))
        $dq = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))
        $qi = & $asUIntBE (& $nextTlv $seq ([ref]$p) ([byte]0x02))

        $params = New-Object System.Security.Cryptography.RSAParameters
        $params.Modulus = $n
        $params.Exponent = $e
        $params.D = $d
        $params.P = $pr
        $params.Q = $qr
        $params.DP = $dp
        $params.DQ = $dq
        $params.InverseQ = $qi

        $rsa = [System.Security.Cryptography.RSA]::Create()
        $rsa.ImportParameters($params)
        return $rsa
    }
    catch {
        Write-Verbose "私钥解析失败: $($_.Exception.Message)"
        return $null
    }
}

function New-DshServerCertificate {
    <#
        按当前要用的地址签一张服务器证书。

        $Hosts 里的 IP 与 DNS 全进 SAN——浏览器只看 SAN，CN 早已被忽略。
        只要有一个被访问的地址不在 SAN 里，那个地址就会报"证书无效"，
        所以调用方要把"这次会绑的 IP + localhost + 主机名"都传进来。
    #>
    param(
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Ca,
        [Parameter(Mandatory)][string[]]$Hosts,
        [int]$ValidDays = 397
    )

    $ips = @()
    $dnsNames = @()
    foreach ($h in $Hosts) {
        $trimmed = ($h -replace '^\s+|\s+$', '')
        if (-not $trimmed) { continue }
        $parsed = $null
        if ([System.Net.IPAddress]::TryParse($trimmed, [ref]$parsed)) {
            $ips += $parsed
        }
        else {
            $dnsNames += $trimmed
        }
    }

    $ips = @($ips | Select-Object -Unique)
    $dnsNames = @($dnsNames | Select-Object -Unique)

    $cn = if ($dnsNames.Count -gt 0) { $dnsNames[0] } elseif ($ips.Count -gt 0) { $ips[0].ToString() } else { 'localhost' }

    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        $req = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest(
            "CN=$cn, O=DSH Launcher",
            $rsa,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)

        $san = New-Object System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder
        foreach ($d in $dnsNames) { $san.AddDnsName($d) }
        foreach ($ip in $ips) { $san.AddIpAddress($ip) }
        $req.CertificateExtensions.Add($san.Build())

        $req.CertificateExtensions.Add(
            (New-Object System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension($false, $false, 0, $true)))

        $leafUsage = [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags](
            [int][System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature -bor
            [int][System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyEncipherment)
        $req.CertificateExtensions.Add(
            (New-Object System.Security.Cryptography.X509Certificates.X509KeyUsageExtension($leafUsage, $true)))

        # 服务器只用于 TLS 服务端认证。
        $ekuCol = New-Object System.Security.Cryptography.OidCollection
        [void]$ekuCol.Add((New-Object System.Security.Cryptography.Oid('1.3.6.1.5.5.7.3.1')))
        $req.CertificateExtensions.Add(
            (New-Object System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension($ekuCol, $false)))

        $req.CertificateExtensions.Add(
            (New-Object System.Security.Cryptography.X509Certificates.X509SubjectKeyIdentifierExtension($req.PublicKey, $false)))

        # 用 CA 签：需要 CA 的私钥参与签名。
        $serial = New-Object byte[] 8
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($serial) } finally { $rng.Dispose() }
        $serial[0] = ($serial[0] -band 0x7F)   # 保证是正数，避免被读成负序列号

        $notBefore = [DateTimeOffset]::Now.AddDays(-1)
        $notAfter = [DateTimeOffset]::Now.AddDays($ValidDays)
        $leaf = $req.Create($Ca, $notBefore, $notAfter, $serial)

        # 链 = 叶子 + CA。node 拿 --tls-cert 时按这个顺序发给客户端。
        $caDer = $Ca.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)
        $leafDer = $leaf.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Cert)
        $chainPem = (ConvertTo-Pem -Bytes $leafDer -Label 'CERTIFICATE') +
                    (ConvertTo-Pem -Bytes $caDer -Label 'CERTIFICATE')

        # 同上：统一 PKCS#1（Modulus 等已是大端，直接写入）。
        $keyPem = ConvertTo-Pkcs1Pem -Parameters $rsa.ExportParameters($true)

        return [pscustomobject]@{
            ChainPem  = $chainPem
            KeyPem    = $keyPem
            Thumbprint = $leaf.Thumbprint
            NotAfter  = $notAfter.LocalDateTime
            DnsNames  = $dnsNames
            IpAddresses = @($ips | ForEach-Object { $_.ToString() })
            Subject   = $leaf.Subject
        }
    }
    finally {
        $rsa.Dispose()
    }
}

function Test-DshCaTrusted {
    <#
        本地 CA 是否已经装进"当前用户"的受信任根。

        只看 CurrentUser\Root：装到这里不需要管理员权限，而且只影响
        当前 Windows 账户。装到 LocalMachine 要 UAC 提权，与本启动器
        "双击就能跑"的前提冲突，所以不做。
    #>
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Ca)

    try {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store(
            'Root', [System.Security.Cryptography.X509Certificates.StoreLocation]::CurrentUser)
        $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
        try {
            foreach ($c in @($store.Certificates)) {
                if ($c.Thumbprint -eq $Ca.Thumbprint) { return $true }
            }
            return $false
        }
        finally { $store.Close() }
    }
    catch { return $false }
}

function Install-DshCaTrust {
    <#
        把本地 CA 装进当前用户的受信任根存储。

        这一步是让 Chrome 不报警的前提：Chrome 在 Windows 上直接用系统的
        证书库，不认自签证书本身，只认"这条链能不能追到一个受信任的根"。
        装好之后，由它签发的服务器证书就是有效证书，页面进入安全上下文，
        navigator.mediaDevices 才会存在。

        幂等：已经在库里就直接返回，不重复写。
    #>
    param(
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Ca,
        [switch]$Force
    )

    if (-not $Force -and (Test-DshCaTrusted -Ca $Ca)) {
        return [pscustomobject]@{ Installed = $true; AlreadyPresent = $true }
    }

    # 装进根存储只需要公钥：X509Store 存的是证书本身，私钥不会跟着进去。
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store(
        'Root', [System.Security.Cryptography.X509Certificates.StoreLocation]::CurrentUser)
    $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    try {
        $store.Add($Ca)
    }
    finally {
        $store.Close()
    }

    return [pscustomobject]@{ Installed = (Test-DshCaTrusted -Ca $Ca); AlreadyPresent = $false }
}

function Remove-DshCaTrust {
    <#
        从当前用户的受信任根里移除本地 CA。
        用户决定不再用 HTTPS、或想换一张 CA 时用。
    #>
    param([Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Ca)

    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store(
        'Root', [System.Security.Cryptography.X509Certificates.StoreLocation]::CurrentUser)
    $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    try {
        $removed = $false
        foreach ($c in @($store.Certificates)) {
            if ($c.Thumbprint -eq $Ca.Thumbprint) {
                $store.Remove($c)
                $removed = $true
            }
        }
        return $removed
    }
    finally { $store.Close() }
}

function Get-DshTlsState {
    <#
        读 tls/dsh-tls.json：记录上次签发的服务器证书覆盖了哪些地址、
        以及它的指纹。用来判断"这次要用的地址是否已被现有证书覆盖"，
        覆盖就复用，不覆盖才重签。
    #>
    $paths = Get-DshTlsPaths
    if (-not (Test-Path $paths.StateFile)) { return $null }
    try {
        return ((Get-Content $paths.StateFile -Raw -Encoding UTF8) | ConvertFrom-Json)
    }
    catch { return $null }
}

function Save-DshTlsState {
    param(
        [Parameter(Mandatory)][string[]]$Hosts,
        [Parameter(Mandatory)][string]$Thumbprint,
        [Parameter(Mandatory)][string]$NotAfter
    )

    $paths = Get-DshTlsPaths
    $payload = [ordered]@{
        hosts      = @($Hosts)
        thumbprint = $Thumbprint
        notAfter   = $NotAfter
        updatedAt  = (Get-Date).ToString('o')
    }
    $json = ($payload | ConvertTo-Json -Depth 4)
    [System.IO.File]::WriteAllText($paths.StateFile, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-DshTlsCoverage {
    <#
        现有服务器证书是否已经覆盖本次要用的所有地址，且还没过期。

        返回 $true 表示可以直接用磁盘上那对 crt/key，不必重签。
        任何一项不满足（文件缺、临近过期、地址没覆盖）都返回 $false，
        由调用方重签——重签不改变 CA，浏览器不用重新信任。
    #>
    param([Parameter(Mandatory)][string[]]$Hosts)

    $paths = Get-DshTlsPaths
    if (-not (Test-Path $paths.ServerCrt)) { return $false }
    if (-not (Test-Path $paths.ServerKey)) { return $false }

    try {
        $pem = [System.IO.File]::ReadAllText($paths.ServerCrt)
        $leaf = ConvertFrom-PemCertificate -Pem $pem
        if (-not $leaf) { return $false }

        # 提前 3 天就算过期，避免刚好卡在过期边缘启动。
        if ($leaf.NotAfter -lt (Get-Date).AddDays(3)) { return $false }

        $state = Get-DshTlsState
        if (-not $state) { return $false }
        if (-not (Test-HasProperty $state 'hosts')) { return $false }

        $have = @($state.hosts | ForEach-Object { [string]$_ })
        foreach ($h in $Hosts) {
            if (-not ($have -contains $h)) { return $false }
        }

        return $true
    }
    catch { return $false }
}

function Initialize-DshTls {
    <#
        准备 HTTPS 所需的证书，返回 dsh --tls-cert / --tls-key 的两个路径。

        流程：
          1. 没有 CA 就生成一张（10 年），并装进当前用户信任根
          2. 现有服务器证书覆盖了本次地址就复用，否则按当前地址重签
          3. 返回 ServerCrt / ServerKey 两个路径

        -Hosts 必须包含"这次真正会被访问的地址"：
        绑定的局域网 IP、127.0.0.1、localhost、机器名。
        少一个，那个地址访问时就会报证书无效。

        任何一步失败都抛异常，由调用方决定退回 HTTP——不能假装成功了。
    #>
    param(
        [Parameter(Mandatory)][string[]]$Hosts,
        [switch]$TrustCa,
        [switch]$Force
    )

    New-Item -ItemType Directory -Force -Path (Get-DshTlsDir) | Out-Null

    $paths = Get-DshTlsPaths

    # ----- CA -------------------------------------------------------------
    $ca = Get-DshLocalCa
    if (-not $ca) {
        Write-Note '正在生成本地证书颁发机构（CA）…'
        $ca = New-DshLocalCa
        Write-Ok '已生成本地 CA（10 年有效）'
    }

    # ----- 信任 -----------------------------------------------------------
    if ($TrustCa) {
        if (Test-DshCaTrusted -Ca $ca) {
            Write-Ok '本地 CA 已在受信任根中'
        }
        else {
            Write-Note '正在把本地 CA 加入当前用户的受信任根…'
            $trustResult = Install-DshCaTrust -Ca $ca -Force:$Force
            if ($trustResult.Installed) {
                Write-Ok '本地 CA 已受信任（Chrome 会认可由此签发的证书）'
            }
            else {
                Write-Warn2 '本地 CA 未能加入受信任根，浏览器仍会提示证书无效'
            }
        }
    }

    # ----- 服务器证书 -----------------------------------------------------
    $hosts = @($Hosts | Where-Object { $_ } | Select-Object -Unique)

    if (-not $Force -and (Get-DshTlsCoverage -Hosts $hosts)) {
        $state = Get-DshTlsState
        Write-Ok "沿用现有服务器证书（覆盖 $(@($state.hosts).Count) 个地址）"
    }
    else {
        Write-Note '正在按当前地址签发服务器证书…'
        $srv = New-DshServerCertificate -Ca $ca -Hosts $hosts
        Write-DshTlsFile -Path $paths.ServerCrt -Content $srv.ChainPem
        Write-DshTlsFile -Path $paths.ServerKey -Content $srv.KeyPem -Secret
        Save-DshTlsState -Hosts $hosts -Thumbprint $srv.Thumbprint -NotAfter $srv.NotAfter.ToString('o')
        Write-Ok "已签发服务器证书（有效期至 $($srv.NotAfter.ToString('yyyy-MM-dd'))）"
        Write-Note "证书覆盖: $((@($srv.DnsNames) + @($srv.IpAddresses)) -join ', ')"
    }

    return [pscustomobject]@{
        CertPath     = $paths.ServerCrt
        KeyPath      = $paths.ServerKey
        CaPath       = $paths.CaCrt
        CaSubject    = $ca.Subject
        CaThumbprint = $ca.Thumbprint
        Trusted      = (Test-DshCaTrusted -Ca $ca)
    }
}

function Get-DshTlsMenuStatus {
    <#
        菜单顶部的一行 HTTPS 状态。没生成过任何证书时返回 $null（不占行）。

        之所以要单独一行而不是塞进"服务"那行：录音能不能用完全取决于
        这张 CA 有没有被信任，而"服务在跑"和"能录音"是两件事。
    #>
    $ca = Get-DshLocalCa
    if (-not $ca) {
        $state = Get-DshState
        if ($state -and (Test-HasProperty $state 'tlsEnabled') -and -not [bool]$state.tlsEnabled) {
            return [pscustomobject]@{ Text = '已关闭（HTTP）'; Color = 'DarkGray' }
        }
        return [pscustomobject]@{ Text = '未准备（下次启动会生成证书）'; Color = 'DarkGray' }
    }

    if (Test-DshCaTrusted -Ca $ca) {
        return [pscustomobject]@{ Text = '已启用，证书受信任'; Color = 'Green' }
    }

    return [pscustomobject]@{ Text = '已启用，但证书未受信任（按 H 安装）'; Color = 'Yellow' }
}

function Invoke-TlsMenu {
    <#
        [H] HTTPS 证书管理。菜单里只放这一个键，但它承载三件事：
        查看现状、把 CA 装进信任根、重建证书。这三件事都是"证书出问题"
        时的下一步，放在一起比拆成三个键更符合实际使用。
    #>
    $ca = Get-DshLocalCa
    $paths = Get-DshTlsPaths
    $state = Get-DshTlsState

    Write-Host '  HTTPS 证书' -ForegroundColor Cyan
    Write-Host ''

    if (-not $ca) {
        Write-Note '尚未生成任何证书。启动一次 HTTPS 即可自动生成。'
        Write-Host ''
        return
    }

    Write-Note "CA: $($ca.Subject)"
    Write-Note "指纹: $($ca.Thumbprint)"
    Write-Note "到期: $($ca.NotAfter.ToString('yyyy-MM-dd'))"
    Write-Note "文件: $($paths.CaCrt)"

    $trusted = Test-DshCaTrusted -Ca $ca
    if ($trusted) { Write-Ok '状态: 已受信任（浏览器会认可由此签发的 HTTPS 证书）' }
    else { Write-Warn2 '状态: 未受信任（浏览器会拦截 HTTPS 地址，录音仍不可用）' }

    if ($state -and (Test-HasProperty $state 'hosts')) {
        Write-Note "覆盖地址: $((@($state.hosts)) -join ', ')"
    }

    Write-Host ''
    Write-Host '    [1]  把 CA 加入当前用户的受信任根' -ForegroundColor White
    Write-Host '    [2]  按当前网络地址重建服务器证书' -ForegroundColor White
    Write-Host '    [3]  从受信任根移除本 CA' -ForegroundColor White
    Write-Host '    [0]  返回' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '    注意：操作 1 和 3 会改动系统信任设置，Windows 会弹确认框' -ForegroundColor DarkGray
    Write-Host ''

    while ($true) {
        $key = Read-MenuKey -Prompt '  请按键：'
        Write-Host ''

        switch ($key) {
            '' { return }
            '0' { return }
            '1' {
                # 装根证书一定会弹 Windows 的"安全警告"框：这是系统对
                # "信任一个自建 CA"的强制确认，绕不过去，也必须让用户知情。
                Write-Note 'Windows 即将弹出「安全警告」框…'
                Write-Note '请在框里核对指纹是否与上面一致，然后点「是」。'
                $r = Install-DshCaTrust -Ca $ca -Force
                if ($r.Installed) { Write-Ok '已加入受信任根' }
                else { Write-Warn2 '未能加入受信任根（可能没点「是」）' }
                return
            }
            '2' {
                $hosts = @('localhost', '127.0.0.1')
                foreach ($a in @(Get-LanAddresses)) { $hosts += $a.IP }
                $hosts += (Get-LocalHostNames)
                $null = Initialize-DshTls -Hosts $hosts -TrustCa:(-not $trusted) -Force
                Write-Ok '服务器证书已重建（CA 未变，浏览器不用重新信任）'
                return
            }
            '3' {
                Write-Note 'Windows 即将弹出确认框…'
                Write-Note '点「是」后，浏览器就不再信任本 CA 签发的证书。'
                if (Remove-DshCaTrust -Ca $ca) { Write-Ok '已从受信任根移除' }
                else { Write-Note '受信任根里没有这个 CA' }
                return
            }
            default { Write-Warn2 "无效选项：$key（可用 1-3，0 返回）" }
        }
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
        当前是不是在推荐位置运行。只认唯一的主目录，不再认实例后缀。
    #>
    return (Test-SamePath $script:DshLauncher.Home $script:DshLauncher.RecommendedHome)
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

        单实例规则：
          * 已经在 dsh-launcher 里 -> 就地不动。
          * 目标不存在 -> 搬过去。
          * 目标已存在 -> 自动沿用脚本版本较高的一份；主目录脚本较旧时
            用当前脚本更新它。runtime、state.json 和用户数据始终保留。

        返回值：
          [pscustomobject]@{ Path; Action; Cleanup }
          Path 为空表示放弃迁移，就地继续。
          Action: none / moved / reuse
    #>
    param([switch]$Quiet)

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

    # ----- 目标已存在：按版本决定沿用还是就地更新，不再询问建新实例 -----
    $primaryVersion = ''
    try {
        $text = [System.IO.File]::ReadAllText((Join-Path $primary 'dsh-common.ps1'), [System.Text.Encoding]::UTF8)
        $m = [regex]::Match($text, "Version\s*=\s*'([0-9]+\.[0-9]+\.[0-9]+[^']*)'")
        if ($m.Success) { $primaryVersion = $m.Groups[1].Value }
    }
    catch { }

    $keepExisting = $false
    if ($primaryVersion) {
        try { $keepExisting = ((Compare-Semver $primaryVersion $script:DshLauncher.Version) -ge 0) } catch { }
    }
    if ($keepExisting) {
        if (-not $Quiet) { Write-Ok "沿用现有目录（v$primaryVersion）" }
        $result.Path = $primary
        $result.Action = 'reuse'
        return $result
    }

    if (-not $Quiet) {
        $label = if ($primaryVersion) { "v$primaryVersion" } else { '未知版本' }
        Write-Note "现有目录脚本版本较旧（$label），更新到 $($script:DshLauncher.Version)"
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

function Get-DesktopShortcutName {
    <#
        桌面快捷方式名字。启动器只有一个主目录，不再使用实例后缀。
    #>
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

function Set-ShortcutElevatedFlag {
    <#
        给 .lnk 打上「以管理员身份运行」标志，返回 changed / already / failed。

        WScript.Shell 的快捷方式对象不暴露这个属性，直接改 .lnk 头部的
        LinkFlags（DWORD 在偏移 20 起，小端）：把偏移 21 字节的 0x20 位置 1
        即 SLDF_RUNAS_USER（0x2000），对应资源管理器快捷方式属性 → 高级 →
        「以管理员身份运行」复选框。

        为什么默认启用：双击即弹一次 UAC、工具箱本身以管理员运行，之后的
        「是否以管理员权限启动 DSH」Y/N 在同一个窗口里完成（Y=管理员服务，
        N=普通权限服务），不会再单独拉出第二个提权窗口。
    #>
    param([Parameter(Mandatory)][string]$Path)

    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        if ($bytes.Length -le 21) { return 'failed' }

        $wanted = [byte]($bytes[21] -bor 0x20)
        if ($bytes[21] -eq $wanted) { return 'already' }

        $bytes[21] = $wanted
        [System.IO.File]::WriteAllBytes($Path, $bytes)
        return 'changed'
    }
    catch {
        return 'failed'
    }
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
    # 指向正确也不直接走：提权标志要保持在位（与“删了就补”同一哲学）。
    if (Test-Path $lnkPath) {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $existing = $shell.CreateShortcut($lnkPath)
            if (Test-SamePath $existing.TargetPath $target) {
                $flag = Set-ShortcutElevatedFlag -Path $lnkPath
                if ($flag -eq 'changed' -and -not $Quiet) {
                    Write-Ok '桌面快捷方式已启用「以管理员身份运行」'
                }
                return 'exists'
            }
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
            $null = Set-ShortcutElevatedFlag -Path $lnkPath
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
        $null = Set-ShortcutElevatedFlag -Path $lnkPath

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
        迁移入口：需要的话把启动器搬到唯一的 文档\dsh-launcher 目录，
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
    param([switch]$Quiet)

    $decision = Select-LauncherHome -Quiet:$Quiet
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

function Remove-OldLauncherBackups {
    <#
        清理 backup\ 下多余的版本备份，保留最近的若干个。

        为什么要清：每次自更新都会把 12 个受管文件（约 200 KB）复制到
        backup\<旧版本>\，而且【过去的任何时候都不删】。用户连更几轮之后
        backup\ 里就攒下一串早就不可能再用的脚本副本。

        为什么还留一份：更新本身出问题时要靠它回滚（Invoke-LauncherApplyPackage
        的 catch 分支），另外用户想手动退回上一版也有东西可用。所以不是清空，
        而是"只留最近 N 份"。

        排序依据是目录名里的版本号（backup\1.2.3\ 这种），不是时间戳——
        用户可能从别的目录拷文件进来，mtime 不可靠。无法解析名字的目录一律
        保留，宁可多占几百 KB 也不误删用户自己放的东西。
    #>
    param(
        [int]$KeepNewest = 1,
        [switch]$Quiet
    )

    $root = Join-Path $script:DshLauncher.Home 'backup'
    if (-not (Test-Path $root)) { return 0 }

    $versioned = @()
    $others = @()

    foreach ($dir in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
        $name = $dir.Name
        $parsed = $false
        try { $null = ConvertTo-SemverParts $name; $parsed = $true } catch { }

        if ($parsed) {
            $versioned += [pscustomobject]@{ Dir = $dir; Version = $name }
        }
        else {
            # 名字不是版本号：可能是用户自己建的子目录，不动它。
            $others += $dir
        }
    }

    if ($versioned.Count -le $KeepNewest) { return 0 }

    # 按 semver 从新到旧排，保留前 KeepNewest 个，其余删掉。
    $ordered = New-Object System.Collections.ArrayList
    foreach ($item in $versioned) {
        $inserted = $false
        for ($i = 0; $i -lt $ordered.Count; $i++) {
            if ((Compare-Semver $item.Version $ordered[$i].Version) -gt 0) {
                $ordered.Insert($i, $item) | Out-Null
                $inserted = $true
                break
            }
        }
        if (-not $inserted) { $ordered.Add($item) | Out-Null }
    }

    $removed = 0
    $freedBytes = 0L
    for ($i = $KeepNewest; $i -lt $ordered.Count; $i++) {
        $target = $ordered[$i].Dir.FullName
        try {
            $freedBytes += (Get-DirectorySizeBytes -Path $target)
            Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
            $removed++
        }
        catch {
            # 删不掉就算了：多半是文件被占用。不影响主流程。
            if (-not $Quiet) { Write-Warn2 "旧备份未能删除：$target" }
        }
    }

    if (-not $Quiet -and $removed -gt 0) {
        Write-Note ("已清理 $removed 个旧备份，释放 {0}" -f (Format-ByteSize -Bytes $freedBytes))
    }

    return $removed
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

        # 更新成功，把历史备份清一清（保留刚做的这一份供手动回退）。
        # 原来这步完全不做，每更新一次就在 backup\ 下多留一个版本目录，
        # 用户过几轮会看到一堆早已没用的旧脚本。
        Remove-OldLauncherBackups -KeepNewest 1 -Quiet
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

# ---------------------------------------------------------------------------
# 启动时的更新检查
#
# 启动器本身和 DSH 本体各查一次，两者都不下载，只把"有新版本"记下来，
# 菜单顶部显示一行提示，用户按 U / C 自己决定要不要装。
#
# 为什么不做成"自动装"：第一次装是 180 MB 下载 + 5~15 分钟解压，用户只是想
# 打开菜单看一眼时被自动拖去装一个新版本是不能接受的。
# ---------------------------------------------------------------------------

function Get-RegistryDistTags {
    <#
        直接问 registry 要 dist-tags。返回 hashtable，取不到返回 $null。

        为什么不用 `npm view`：它是 node 进程 + npm CLI 启动，实测单次
        3.5 秒（`npm view ... dist-tags`）到 9.2 秒（`npm view ... versions`），
        当启动检查用会把"双击到出菜单"拖长到十秒。
        这个端点只回 67 字节 JSON，实测 0.25 秒解析完。

        再退一步也不用拿完整的 corgi 文档：那是 378 KB，解析要 0.1~0.24 秒，
        对只需要最新版本号来说纯属浪费。
    #>
    $uri = "https://registry.npmjs.org/-/package/$($script:DshLauncher.Package)/dist-tags"

    try {
        $response = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 12 -ErrorAction Stop `
            -Headers @{ 'User-Agent' = 'dsh-launcher'; 'Accept' = 'application/json' }

        $tags = @{}
        $parsed = $response.Content | ConvertFrom-Json
        foreach ($p in $parsed.PSObject.Properties) { $tags[$p.Name] = [string]$p.Value }
        return $tags
    }
    catch { return $null }
}

function Get-LatestDshVersionQuick {
    <#
        用 dist-tags 估一个"最新版本"，给启动检查用。

        与 Get-LatestPublishedVersion 的区别：那个会翻全部 50 个版本、逐版本
        查 engines 做 Node 兼容性筛选，要跑十几次 npm，适合真正安装前用。
        启动检查只要知道"有没有比现在新的"就够了，所以这里取 dist-tags 里
        semver 最大的那个，不做 engines 筛选——真装了会在 Install-DshVersion
        里再校验一次，不会被塞进不兼容的版本。

        宁可保守：取不到就返回 $null，菜单上不显示提示，绝不假冒有更新。
    #>
    $tags = Get-RegistryDistTags
    if (-not $tags -or $tags.Count -eq 0) { return $null }

    $best = $null
    foreach ($version in $tags.Values) {
        if ([string]::IsNullOrWhiteSpace($version)) { continue }
        # dist-tags 里可能混着非版本号的垃圾值，先确认能解析。
        try { $null = ConvertTo-SemverParts $version } catch { continue }
        if ($null -eq $best -or (Compare-Semver $version $best) -gt 0) { $best = $version }
    }
    return $best
}

function Invoke-StartupUpdateCheck {
    <#
        启动时检查一次更新，结果缓存到 $script:__updateCheck。

        -Quiet：不打印"检查中"之类的过程，只写缓存（菜单路径用它）。
        -Force：忽略缓存重新查。

        两条网络请求都带超时（各 12 秒），失败一律当成"没查到"，
        不让网络问题阻断启动——用户可能就处在没网/代理挂掉的状态。
    #>
    param(
        [switch]$Quiet,
        [switch]$Force
    )

    if ($script:__updateCheck -and -not $Force) { return $script:__updateCheck }

    $result = [pscustomobject]@{
        Checked      = $false
        LauncherNew  = $null   # 有新版时的版本号
        DshNew       = $null   # 有新版时的版本号
        DshCurrent   = $null
        Error        = ''
    }

    if (-not $Quiet) { Write-Step '检查更新' }

    # ----- 启动器 -----
    if (Test-LauncherUpdateConfigured) {
        try {
            $release = Get-LauncherLatestRelease -AllowFailure
            if ($release) {
                $result.Checked = $true
                if ((Compare-Semver $release.Version $script:DshLauncher.Version) -gt 0) {
                    $result.LauncherNew = $release.Version
                }
            }
        }
        catch { }
    }

    # ----- DSH 本体 -----
    # 没装 DSH 时不必查：反正要装最新版，菜单上写"未安装"更直接。
    $currentDsh = Get-InstalledDshVersion
    $result.DshCurrent = $currentDsh
    if ($currentDsh) {
        try {
            $latestDsh = Get-LatestDshVersionQuick
            if ($latestDsh) {
                $result.Checked = $true
                if ((Compare-Semver $latestDsh $currentDsh) -gt 0) {
                    $result.DshNew = $latestDsh
                }
            }
        }
        catch { }
    }

    if (-not $Quiet) {
        if (-not $result.Checked) {
            Write-Warn2 '检查更新失败（网络不可达或代理异常），跳过'
        }
        elseif ($result.LauncherNew) {
            Write-Ok "启动器有新版本 $($result.LauncherNew)（按 C 更新）"
        }
        elseif ($result.DshNew) {
            Write-Ok "DSH 有新版本 $($result.DshNew)（按 U 更新）"
        }
        else {
            Write-Ok '启动器与 DSH 都是最新'
        }
    }

    $script:__updateCheck = $result
    return $result
}

function Get-UpdateHintLines {
    <#
        把缓存里的检查结果变成菜单顶部要显示的行。没有更新就返回空数组。
    #>
    $c = $script:__updateCheck
    if (-not $c) { return @() }

    $lines = @()
    if ($c.LauncherNew) {
        $lines += "启动器 $($script:DshLauncher.Version) -> $($c.LauncherNew)  按 C 更新"
    }
    if ($c.DshNew) {
        $lines += "DSH $($c.DshCurrent) -> $($c.DshNew)  按 U 更新"
    }
    return $lines
}
