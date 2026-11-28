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
    # dsh web 的启动目录，决定新会话默认落在哪个工作区。
    DefaultWorkspace = $script:ResolvedWorkspace
    # 推荐安装位置（仅用于提示与文档，不参与实际路径计算）。
    RecommendedHome = $script:RecommendedHome

    # 启动器自身的信息（与 DSH 版本无关）。
    Version = '1.0.0'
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

function Invoke-NpmText {
    param(
        [Parameter(Mandatory)][string[]]$NpmArguments,
        [switch]$AllowFailure,
        # 只有长任务（npm install）才逐行回显，避免把 npm view 的 JSON 刷屏。
        [switch]$Stream
    )

    <#
        用 .NET Process 直接启动 npm.cmd 并同步读出输出。
        为什么不用管道写法 `& npm ... 2>&1`：npm 的安装脚本会派生孙进程
        （node-gyp、prebuild 等），孙进程继承了 stdout 写端，PowerShell 的
        管道读取要等所有写端关闭，脚本就会永久卡在安装之后。
        为什么不用 Start-Process：Windows PowerShell 5.1 在带重定向时，
        -PassThru 返回对象的 ExitCode 可能为 $null，无法判定成败。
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
    try {
        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $psi
        if (-not $process.Start()) { throw '无法启动 npm。' }

        $deadline = (Get-Date).AddSeconds($script:DshLauncher.NpmTimeoutSeconds)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $lastBeat = -1
        $outPos = 0L
        $errPos = 0L

        while (-not $process.HasExited) {
            if ((Get-Date) -gt $deadline) {
                try { $process.Kill() } catch { }
                throw "npm $($NpmArguments -join ' ') 超时（$($script:DshLauncher.NpmTimeoutSeconds) 秒）。"
            }

            if ($Stream) {
                # 增量回显 npm 的输出，并每 60 秒报一次已用时。
                $outPos = Write-NewText -Path $outFile -Position $outPos
                $errPos = Write-NewText -Path $errFile -Position $errPos

                $elapsed = [int][math]::Floor($sw.Elapsed.TotalSeconds)
                if (($elapsed - $lastBeat) -ge 60) {
                    $lastBeat = $elapsed
                    $ts = [timespan]::FromSeconds($elapsed).ToString('mm\:ss')
                    Write-Host "      安装中… 已用时 $ts" -ForegroundColor DarkGray
                }
            }

            Start-Sleep -Milliseconds 700
        }

        $process.WaitForExit()
        $exitCode = $process.ExitCode

        if ($Stream) {
            $null = Write-NewText -Path $outFile -Position $outPos
            $null = Write-NewText -Path $errFile -Position $errPos
            $total = [timespan]::FromSeconds([int][math]::Floor($sw.Elapsed.TotalSeconds)).ToString('mm\:ss')
            Write-Host "      安装结束，总耗时 $total" -ForegroundColor DarkGray
        }
    }
    finally {
        if ($process) { $process.Dispose() }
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
    $before = $null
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
    #>
    $state = Get-DshState
    $installed = Get-InstalledDshVersion

    if ($state -and $state.version -and ($state.version -eq $installed)) { return $installed }
    if ($installed) { return $installed }
    return $null
}

# ---------------------------------------------------------------------------
# 安装 / 升级
# ---------------------------------------------------------------------------

function Install-DshVersion {
    param(
        [Parameter(Mandatory)][string]$Version,
        [switch]$Quiet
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

    # 输出已由 -Stream 实时回显，此处不再重复打印。
    $result = Invoke-NpmText -NpmArguments @(
        'install', '--prefix', $runtime, $spec,
        '--no-save', '--no-audit', '--no-fund', '--loglevel=error'
    ) -Stream:(!$Quiet)

    $installed = Get-InstalledDshVersion
    if (-not $installed) { throw "安装后仍读不到 DSH 版本，安装可能已失败。" }
    if ((Compare-Semver $installed $Version) -ne 0) {
        throw "安装版本不一致：期望 $Version，实际 $installed。"
    }

    return $installed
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

    $candidates = @(Get-PublishedVersions | Sort-Object -Property @{ Expression = { $_ } } -Unique)
    if ($candidates.Count -eq 0) { throw "npm 上没有取到任何已发布版本。" }

    $sorted = @($candidates | Sort-Object @{ Expression = { $_ } })
    # Sort-Object 是字符串排序，这里用 semver 比较重新排一次。
    $ordered = New-Object System.Collections.ArrayList
    foreach ($candidate in $candidates) {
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
    #>
    param([switch]$Quiet)

    $existing = Get-DshRunVersion
    if ($existing) {
        if (-not $Quiet) { Write-Ok "已安装 $existing" }
        return $existing
    }

    if (-not $Quiet) {
        Write-Warn2 '未检测到已安装的 DSH，开始安装'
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

function Get-PortOwner {
    param([Parameter(Mandatory)][int]$Port)

    $connections = $null
    try {
        $connections = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    }
    catch { $connections = $null }

    if (-not $connections) { return $null }

    $ownerId = @($connections)[0].OwningProcess
    $process = Get-Process -Id $ownerId -ErrorAction SilentlyContinue
    if (-not $process) { return $null }

    $commandLine = ''
    try {
        $info = Get-CimInstance Win32_Process -Filter "ProcessId = $ownerId" -ErrorAction SilentlyContinue
        if ($info) { $commandLine = [string]$info.CommandLine }
    }
    catch { $commandLine = '' }

    [pscustomobject]@{
        ProcessId   = $ownerId
        Name        = $process.ProcessName
        CommandLine = $commandLine
        IsDsh       = ($commandLine -match 'dsh' -and $commandLine -match '(web|lib[\\/]bin\.js|@deepseek-ai[\\/]dsh)')
    }
}

function Stop-DshOnPort {
    param([Parameter(Mandatory)][int]$Port)

    $owner = Get-PortOwner -Port $Port
    if (-not $owner) { return $false }

    if (-not $owner.IsDsh) {
        throw "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，但它看起来不是 DSH 进程，已停止操作以免误杀。请手动处理或换端口（-Port）。"
    }

    Write-Note "停止端口 $Port 上的旧 DSH 进程 (PID $($owner.ProcessId))"
    try { Stop-Process -Id $owner.ProcessId -Force -ErrorAction Stop } catch {
        throw "无法停止 PID $($owner.ProcessId)：$($_.Exception.Message)"
    }

    # 等端口真正释放
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 150
        if (-not (Get-PortOwner -Port $Port)) { return $true }
    }

    throw "端口 $Port 在停止进程后仍被占用。"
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

    $process = Start-Process @startArgs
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

function Get-DesktopShortcutPath {
    <#
        桌面路径必须用 GetFolderPath 取，不能用 $env:USERPROFILE\Desktop 拼。
        桌面被 OneDrive 接管时注册表里的路径会指向 OneDrive\Desktop，
        拼出来的路径在用户眼里根本不存在。
    #>
    $desktop = [Environment]::GetFolderPath('Desktop')
    return (Join-Path $desktop ($script:DshLauncher.ShortcutName + '.lnk'))
}

function Test-SamePath {
    param([string]$A, [string]$B)
    if ([string]::IsNullOrWhiteSpace($A) -or [string]::IsNullOrWhiteSpace($B)) { return $false }
    return ($A.TrimEnd('\') -ieq $B.TrimEnd('\'))
}

function Ensure-DesktopShortcut {
    <#
        首次运行时在桌面创建指向本脚本的快捷方式。可重复调用。
        返回状态字符串，供调用方决定是否提示。
    #>
    param([switch]$Quiet)

    $target = Join-Path $script:DshLauncher.Home 'dsh-launcher.cmd'
    if (-not (Test-Path $target)) { return 'missing-entry' }

    try { $lnkPath = Get-DesktopShortcutPath } catch { return 'no-desktop' }
    if ([string]::IsNullOrWhiteSpace($lnkPath)) { return 'no-desktop' }

    $state = Get-DshState
    $alreadyMarked = [bool]($state -and $state.PSObject.Properties.Name -contains 'shortcutCreated' -and $state.shortcutCreated)

    if (Test-Path $lnkPath) {
        # 已存在：只要指错地方（例如整个目录被搬走）就修正。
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
            $lnk.Description = 'DSH 工具箱'
            $lnk.Save()
            return 'fixed'
        }
        catch { return 'failed' }
    }

    # 不存在且之前建过：说明是用户主动删的，不再强塞回去。
    if ($alreadyMarked) { return 'removed-by-user' }

    try {
        $shell = New-Object -ComObject WScript.Shell
        $lnk = $shell.CreateShortcut($lnkPath)
        $lnk.TargetPath = $target
        $lnk.WorkingDirectory = $script:DshLauncher.Home
        $lnk.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
        $lnk.Description = 'DSH 工具箱'
        $lnk.Save()

        Save-DshStateExtra -Extra @{ shortcutCreated = $true }
        if (-not $Quiet) { Write-Ok "已在桌面创建快捷方式：$($script:DshLauncher.ShortcutName)" }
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
