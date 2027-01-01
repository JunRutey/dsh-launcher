#requires -Version 5.1
<#
.SYNOPSIS
    DSH 工具箱：交互式菜单，按单个字母直接执行，无需回车。

.DESCRIPTION
    首次运行会自动检测并安装 DSH，然后显示菜单。
    菜单里按一个字母立即执行对应操作，执行完按任意键返回菜单。
    按 Q 退出。

.PARAMETER Action
    跳过菜单直接执行某个操作：start / status / update / rollback / stop。
    适合做快捷方式或脚本调用。

.PARAMETER Rest
    其余参数原样转发给子脚本。

.PARAMETER NoRelocate
    不迁移到 文档\dsh-launcher，就地运行。仅用于开发调试。

.PARAMETER Admin
    以管理员权限打开工具箱。当前不是管理员令牌时，弹一次 UAC 授权，
    在新的管理员窗口里继续。之后菜单里的启动/停止都以管理员令牌执行
    （服务退出自动拉起也不再弹窗）。日常使用不需要管理员。

.EXAMPLE
    .\dsh-launcher.ps1

.EXAMPLE
    .\dsh-launcher.ps1 -Action start
#>
[CmdletBinding()]
param(
    [ValidateSet('start', 'status', 'update', 'rollback', 'stop')]
    [string]$Action = '',

    [switch]$NoRelocate,

    # 以管理员权限重启工具箱（见上面的 .PARAMETER Admin）。
    [switch]$Admin,

    # 其余参数原样转发给子脚本，例如 start -NoBrowser / start -Port 3081。
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Rest = @()
)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

# -Admin 且当前未提权：以管理员身份重新运行本工具箱。提权做在启动器层面
# 而不是只给 DSH 进程——普通权限的窗口无法停止提权的服务，stop-dsh.ps1
# 和进程锁定的自动拉起都会因此失效；一次 UAC 后所有操作在同一令牌下。
if ($Admin -and -not (Test-IsElevated)) {
    Write-Step '以管理员身份启动工具箱'
    $selfArgs = @('-ExecutionPolicy', 'Bypass', '-NoProfile', '-File', ('"{0}"' -f $PSCommandPath), '-Admin')
    if ($Action) { $selfArgs += @('-Action', $Action) }
    if ($NoRelocate) { $selfArgs += '-NoRelocate' }
    foreach ($r in $Rest) { $selfArgs += ('"{0}"' -f $r) }

    Write-Note '即将弹出 UAC 授权窗口，确认后在新窗口继续'
    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList ($selfArgs -join ' ') -ErrorAction Stop | Out-Null
    }
    catch {
        Write-Fail "未能以管理员身份启动（授权被取消或被策略禁止）：$($_.Exception.Message)"
        if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1') { Wait-AnyKey -Prompt '按任意键关闭此窗口…' }
        exit 1
    }
    Write-Note '已请求管理员权限，后续输出见新窗口，本窗口可以关闭'
    if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1') { Wait-AnyKey -Prompt '按任意键关闭此窗口…' }
    exit 0
}

$scriptDir = $PSScriptRoot

# 菜单里的子脚本不需要各自的“按任意键关闭”提示，也不看状态脚本的暂停逻辑。
$env:DSH_LAUNCHER_MENU = '1'

function Invoke-DshAction {
    param(
        [Parameter(Mandatory)][string]$Name,
        # 额外追加的参数（如局域网模式的 -Lan），与 $Rest 合并后一起转发。
        [string[]]$ExtraArguments = @()
    )

    $map = @{
        'start'    = 'start-dsh.ps1'
        'status'   = 'status-dsh.ps1'
        'update'   = 'update-dsh.ps1'
        'rollback' = 'update-dsh.ps1'
        'stop'     = 'stop-dsh.ps1'
    }

    $scriptPath = Join-Path $scriptDir $map[$Name]
    if (-not (Test-Path $scriptPath)) {
        Write-Fail "找不到脚本：$scriptPath"
        return 1
    }

    # rollback 复用 update-dsh.ps1：同一个脚本既能装新版也能装旧版，
    # 区别只是加 -Rollback 让它从 state.json 的历史里挑目标版本。
    if ($Name -eq 'rollback' -and $Rest -notcontains '-Rollback') {
        $ExtraArguments = @('-Rollback') + @($ExtraArguments)
    }

    Write-Host ''
    # 剩余参数转成 hashtable 再 splat，命名参数才不会退化成位置参数。
    $splat = ConvertTo-SplatArguments -Arguments (@($Rest) + @($ExtraArguments))
    & $scriptPath @splat
    $code = $LASTEXITCODE
    Write-Host ''
    return $code
}

# 菜单快照缓存：每次按键之后菜单都会重画一遍，重画要跑 netstat、CIM，
# 还要读证书和 state.json。单次只要几十毫秒，但按键频繁时全是重复功，
# 还会表现成莫名的磁盘/CPU 活动。缓存 3 秒；执行过菜单操作后强制重取。
$script:__menuSnapshot = $null

function Get-MenuSnapshot {
    param([switch]$Force)

    if (-not $Force -and $script:__menuSnapshot) {
        if (((Get-Date) - $script:__menuSnapshot.At).TotalSeconds -lt 3) {
            return $script:__menuSnapshot
        }
    }

    $services = @(Get-DshOwnedServices)

    # 单实例：显示当前服务或未运行；旧版多开遗留的多个服务只作兼容提示。
    # 服务一行在没服务时要再查一次默认端口的占用者（又一次 netstat），
    # 所以这行文案也一并放进快照，重画时直接用。
    if ($services.Count -eq 0) {
        $owner = Get-PortOwner -Port $script:DshLauncher.DefaultPort
        $serviceText = if (-not $owner) { '未运行' } else { "端口被 $($owner.Name) 占用" }
    }
    elseif ($services.Count -eq 1) {
        $serviceText = "运行中 (端口 $($services[0].Port))"
    }
    else {
        $serviceText = "旧版遗留 $($services.Count) 个服务（可按 P 一并停止）"
    }

    $script:__menuSnapshot = [pscustomobject]@{
        At          = Get-Date
        Version     = Get-InstalledDshVersion
        Services    = $services
        ServiceText = $serviceText
        History     = @(Get-DshVersionHistory)
        TlsInfo     = Get-DshTlsMenuStatus
        State       = Get-DshState
    }
    return $script:__menuSnapshot
}

function Show-Menu {
    param([switch]$Force)

    # 先取一次状态，把关键信息显示在菜单顶部。
    $snapshot = Get-MenuSnapshot -Force:$Force
    $version = $snapshot.Version
    $serviceText = $snapshot.ServiceText

    $versionText = if ($version) { $version } else { '未安装' }

    # 进程锁定：state.json 里的记忆值，表示下次启动会默认采用的选项。
    # 注意措辞是「默认启用」而不是「已启用」——它不是实时监视状态：
    # 服务没被监视时这一行也会显示；按 Q 结束监视不会改变这个默认值。
    $keepAliveOn = ($snapshot.State -and
        (Test-HasProperty $snapshot.State 'keepAlive') -and
        ([bool]$snapshot.State.keepAlive))

    $homeText = Split-Path $script:DshLauncher.Home -Leaf

    Write-Host ''
    Write-Host '  ┌────────────────────────────────────────────────┐' -ForegroundColor Cyan
    Write-Host '  │            DSH 工具箱                          │' -ForegroundColor Cyan
    Write-Host '  └────────────────────────────────────────────────┘' -ForegroundColor Cyan
    Write-Host ''
    Write-Host "    版本  $versionText" -ForegroundColor Gray
    Write-Host "    服务  $serviceText" -ForegroundColor Gray
    if ($keepAliveOn) {
        Write-Host '    锁定  默认启用（服务意外退出时自动拉起）' -ForegroundColor Gray
    }
    Write-Host "    目录  $homeText" -ForegroundColor Gray

    # HTTPS 状态放在菜单顶部：录音能不能用全看这一项，
    # 而它又不像"有没有在跑"那样一目了然。
    $tlsInfo = $snapshot.TlsInfo
    if ($tlsInfo) {
        Write-Host "    HTTPS $($tlsInfo.Text)" -ForegroundColor $tlsInfo.Color
    }

    # 启动时检查到的更新提示。查一次就缓存，这里只读，不联网。
    foreach ($hint in (Get-UpdateHintLines)) {
        Write-Host "    更新  $hint" -ForegroundColor Yellow
    }

    # 刚更新完、还没验证是否合意时，用户最需要知道的是"还能退回去"。
    # 只读 state.json，不联网。
    $history = @($snapshot.History)
    if ($history.Count -gt 0) {
        $preview = @($history | Select-Object -First 2) -join '、'
        if ($history.Count -gt 2) { $preview += " 等 $($history.Count) 个" }
        Write-Host "    回退  $preview  按 R" -ForegroundColor Gray
    }

    Write-Host ''
    Write-Host '  ─────────────────────────────────────────────────' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '    [S]  启动 DSH（自动打开浏览器）' -ForegroundColor White
    Write-Host '    [T]  查看当前状态' -ForegroundColor White
    Write-Host '    [U]  更新 DSH（从 npm）' -ForegroundColor White
    Write-Host '    [R]  回退到上一个版本' -ForegroundColor White
    Write-Host '    [P]  停止 DSH' -ForegroundColor White
    Write-Host ''
    Write-Host '    [H]  HTTPS 证书管理（查看 / 信任 / 重建）' -ForegroundColor White
    Write-Host '    [C]  更新启动器自身' -ForegroundColor DarkGray
    Write-Host '    [Q]  退出' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '    按字母键直接选择，无需回车' -ForegroundColor DarkGray
    Write-Host ''
}

# 直接执行指定动作
if ($Action) {
    # 迁移到固定位置放在最前：搬完会在同一个进程里接续执行，
    # 路径常量随之指向新目录，不需要重启，也不会中断。
    if (-not $NoRelocate) {
        $null = Invoke-LauncherRelocate
    }

    # 快捷方式同样每次启动都检查。迁移之后 Home 已经指向新目录，
    # 这里建出来的 .lnk 才会指向正确位置。
    $null = Ensure-DesktopShortcut -Quiet

    # 除 stop / status 外，其余动作都要求已安装；缺了就现装。
    #
    # update 是例外：它自身的职责就是"没有就装、有就升级"，而且带 -Check
    # 时明确要求只查不装。在这里抢先安装会让 -Check 失效，直接开装 600 MB。
    # 所以 update 一律交给 update-dsh.ps1 自己判断。
    if ($Action -eq 'start') {
        try {
            $null = Install-DshIfMissing -Quiet:$false
        }
        catch {
            Write-Fail $_.Exception.Message
            exit 1
        }
    }
    $code = Invoke-DshAction -Name $Action
    exit $code
}

# 首次运行先把启动器搬到固定位置，再谈安装。搬完继续跑，不重启。
if (-not $NoRelocate) {
    $null = Invoke-LauncherRelocate
}

# 每次启动都检查桌面快捷方式：没有就补建，指错了就修正。
# 放在安装之前——用户可能只是想看看菜单，快捷方式不该等安装完才出现。
$null = Unblock-LauncherFiles
$shortcutState = Ensure-DesktopShortcut
if ($shortcutState -eq 'failed') {
    Write-Note '（快捷方式没建成，不影响使用；下次启动会再试）'
}

# 每次启动检查一次是否有新版本（启动器和 DSH 各一次）。
#
# 放在安装之前、菜单之前：只查不装，耗时约 1 秒（两条 HTTP，各带 12 秒超时），
# 查到的结果会显示在菜单顶部的"更新"一行。没网也不影响启动。
# 这里不加 -Quiet：首次运行（下面马上要装 DSH）时用户会看到"检查更新"，
# 心里有数；失败也只说一句跳过。
$null = Invoke-StartupUpdateCheck -Quiet:([bool](Get-InstalledDshVersion))

# 没有 DSH 就先装好，再进菜单
try {
    $null = Install-DshIfMissing -Quiet:$false
}
catch {
    if ($_.Exception.Message -like '*用户取消*') {
        Write-Note '已取消安装。'
    }
    else {
        Write-Fail $_.Exception.Message
    }
    Write-Host ''
    Write-Note '安装未完成。修复问题后重新双击运行即可。'
    if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1') { Wait-AnyKey -Prompt '按任意键关闭…' }
    exit 1
}

# 交互循环
$forceSnapshot = $false
while ($true) {
    Show-Menu -Force:$forceSnapshot
    $forceSnapshot = $false

    # 单键输入，不需要回车。
    $choice = Read-MenuKey -Prompt '  请按键：'
    Write-Host ''

    # 无法读取按键（非交互环境）时退出，避免死循环。
    if ([string]::IsNullOrEmpty($choice)) { break }

    switch ($choice) {
        # 启动只有这一个键：从哪里访问（仅本机 / 各个局域网地址）由
        # start-dsh.ps1 在启动流程里列出来问，不再拆成 S / L 两个菜单项。
        'S' { $null = Invoke-DshAction -Name 'start' }
        # L 保留成 S 的同义词：菜单上不写了，但这个键在心里记熟了的人
        # 按下去不该「无效选项」。它等价于以前的局域网模式。
        'L' { $null = Invoke-DshAction -Name 'start' -ExtraArguments @('-Lan') }
        'T' { $null = Invoke-DshAction -Name 'status' }
        'U' { $null = Invoke-DshAction -Name 'update' }
        'R' { $null = Invoke-DshAction -Name 'rollback' }
        'P' { $null = Invoke-DshAction -Name 'stop' }
        'H' { $null = Invoke-TlsMenu }
        'C' { $null = Invoke-LauncherUpdate }
        'Q' { }
        default {
            Write-Warn2 "无效选项：$choice（可用 S / T / U / R / P / H / C / Q）"
            Start-Sleep -Milliseconds 700
            continue
        }
    }

    if ($choice -eq 'Q') { break }

    # 装完/更新完，缓存里的"有新版本"可能已经过时，强制重查一次，
    # 免得菜单还挂着刚装完的那个版本。失败无所谓，只是提示不准。
    if ($choice -in @('U', 'R', 'C')) {
        $null = Invoke-StartupUpdateCheck -Quiet -Force
    }

    # 执行完一屏操作后停一下，便于看清结果。
    if ($choice -in @('S', 'L', 'T', 'U', 'R', 'P', 'H', 'C')) {
        # 刚执行过操作（启动/停止/更新…），菜单状态必然变了，强制重取快照。
        $forceSnapshot = $true
        Wait-AnyKey -Prompt '按任意键返回菜单…'
    }
}

Write-Host ''
Write-Host '  已退出 DSH 工具箱' -ForegroundColor DarkGray
Write-Host ''
exit 0
