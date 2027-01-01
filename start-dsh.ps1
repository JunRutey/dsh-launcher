#requires -Version 5.1
<#
.SYNOPSIS
    一键启动 DSH Web UI，并自动用浏览器打开带 token 的界面。

.DESCRIPTION
    使用 runtime 目录里已安装的 DSH（由 update-dsh.ps1 维护版本）启动 dsh web，
    解析启动输出中的带 token URL，然后交给默认浏览器打开。

    首次运行时若尚未安装，会自动安装一个与本机 Node 兼容的最新发行版。

.PARAMETER Port
    监听端口，默认 3080。已有本启动器运行的服务时会直接复用并打开页面；
    端口被其他程序占用时会明确报错，不再自动另开一个实例。

.PARAMETER Workspace
    启动目录，决定 dsh web 的默认工作区。
    默认是脚本目录下的 workspace（不存在会自动创建）。

.PARAMETER NoBrowser
    只启动服务并打印 URL，不打开浏览器。

.PARAMETER Lan
    跳过「是否开放局域网访问」的询问，直接挑一个本机局域网地址绑定。
    用于脚本/计划任务。不给时会列出「仅本机」和各个局域网地址让用户选。

.PARAMETER LanHost
    显式指定要绑定的本机局域网地址（如 192.168.1.10），不再询问。
    指定后隐含开启局域网访问。

.PARAMETER Tls
    用 HTTPS 启动（本地自签 CA 签发证书），不再询问。
    这是让 Chrome 等浏览器在局域网地址上开放麦克风/录音的前提：
    http:// 的局域网地址不是"安全上下文"，navigator.mediaDevices
    根本不存在，录音按钮点了会报错。

.PARAMETER NoTls
    用纯 HTTP 启动，不生成也不信任任何证书。
    此时通过局域网地址访问将无法录音（127.0.0.1 除外）。

.PARAMETER KeepAlive
    启用进程锁定：启动后本窗口持续监视 DSH 进程，服务意外退出时按本次
    启动的设置自动拉起（不打开浏览器），按 Q 结束监视。显式给出时不再询问。

.PARAMETER NoKeepAlive
    跳过进程锁定（也不再询问）。

.PARAMETER Admin
    以管理员权限启动 DSH：当前不是管理员令牌时，弹一次 UAC 授权，
    在新的管理员窗口里继续启动。显式给出时跳过「管理员权限」询问。
    日常使用不需要管理员。

.PARAMETER NoAdmin
    以普通权限启动 DSH：管理员窗口里也会借用 explorer 的非提升令牌
    启动服务。显式给出时跳过「管理员权限」询问。

.PARAMETER Install
    强制重装当前记录的版本（修复用）。

.PARAMETER Yes
    首次安装时不再询问，直接安装。适合脚本/计划任务调用。

.PARAMETER WaitSeconds
    等待服务打印 URL 的最长秒数，默认 90。

.EXAMPLE
    .\start-dsh.ps1

.EXAMPLE
    .\start-dsh.ps1 -Port 3081 -NoBrowser

.EXAMPLE
    .\start-dsh.ps1 -LanHost 192.168.1.10 -NoBrowser

.EXAMPLE
    .\start-dsh.ps1 -Lan -Tls -NoBrowser
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [string]$Workspace = '',
    [switch]$NoBrowser,
    [switch]$Lan,
    [string]$LanHost = '',
    [switch]$Tls,
    [switch]$NoTls,
    [switch]$KeepAlive,
    [switch]$NoKeepAlive,
    [switch]$Admin,
    [switch]$NoAdmin,
    [switch]$Install,
    [switch]$Yes,
    [int]$WaitSeconds = 90
)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

if ($Port -le 0) { $Port = $script:DshLauncher.DefaultPort }
if ([string]::IsNullOrWhiteSpace($Workspace)) { $Workspace = $script:DshLauncher.DefaultWorkspace }

# ----- 管理员权限 ---------------------------------------------------------
# 每次启动先问一句（-Admin / -NoAdmin 显式指定时跳过询问，选择记入
# state.json 的 runElevated，下次作为默认；脚本/计划任务不问不记录）：
#   * 窗口非管理员 + 选 Y -> 弹一次 UAC，在新管理员窗口里继续启动。提权做
#     在启动器层面：普通权限窗口无法停止提权的服务（拿不到终止句柄），
#     stop-dsh.ps1 与进程锁定的自动拉起都会失效；一次 UAC 后所有操作
#     在同一令牌下。
#   * 窗口已是管理员 + 选 N -> 本窗口保持管理员，DSH 服务改用普通权限启动
#     （借用 explorer 的非提升令牌派生子进程，见 Start-ProcessUnelevated）。
#   * 脚本/计划任务（-Yes 或非交互）不问也不记录，按当前窗口令牌原样继承，
#     绝不中途重开窗口打断自动化。
$adminChoice = Select-AdminLaunch -Admin:$Admin -NoAdmin:$NoAdmin -Yes:$Yes
if ($adminChoice.Authoritative) {
    Save-DshStateExtra -Extra @{ runElevated = [bool]$adminChoice.Yes }
}

# 窗口是管理员、但这次要普通权限的 DSH：传给启动函数，改走非提升令牌。
$runDeElevated = (-not $adminChoice.Yes) -and (Test-IsElevated)

if ($adminChoice.Yes -and -not (Test-IsElevated)) {
    Write-Step '以管理员身份启动'
    $selfArgs = @('-ExecutionPolicy', 'Bypass', '-NoProfile', '-File', ('"{0}"' -f $PSCommandPath))
    foreach ($key in $PSCmdlet.MyInvocation.BoundParameters.Keys) {
        $value = $PSCmdlet.MyInvocation.BoundParameters[$key]
        # SwitchParameter 与 bool 都按开关处理；显式 -Admin:$false 之类会被过滤掉。
        if ($value -is [System.Management.Automation.SwitchParameter] -or $value -is [bool]) {
            if ($value) { $selfArgs += ('-' + $key) }
        }
        elseif ($null -ne $value) {
            $selfArgs += @('-' + $key, ('"{0}"' -f $value))
        }
    }

    Write-Note '即将弹出 UAC 授权窗口，确认后会在新的管理员窗口里继续启动'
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

$exitCode = 0

try {
    Write-Step '检查运行环境'

    $nodeVersion = Get-LocalNodeVersion
    Write-Ok "Node.js $nodeVersion"

    # ----- 已有服务：单实例复用 -------------------------------------------
    # 单实例启动器不再因为端口被自己的旧服务占用就另开一个。直接把已有
    # 服务当作当前服务，打开它启动时打印的带 token 地址。
    $runningServices = @(Get-DshOwnedServices)
    if ($runningServices.Count -gt 0) {
        if ($Install) {
            throw "DSH 正在运行（PID $($runningServices[0].ProcessId)），请先运行 stop-dsh.ps1 再重装。"
        }

        $existing = $runningServices[0]
        if ($runningServices.Count -gt 1) {
            Write-Warn2 "检测到 $($runningServices.Count) 个旧版多开遗留的服务；复用 PID $($existing.ProcessId)，运行 stop-dsh.ps1 可全部停止"
        }
        Write-Ok "DSH 已在运行，复用现有服务（PID $($existing.ProcessId)，端口 $($existing.Port)）"
        $existingUrl = Get-DshServiceUrl -Service $existing

        Write-Host ''
        Write-Host '  DSH Web UI 已在运行' -ForegroundColor Green
        Write-Host "  PID:  $($existing.ProcessId)"
        Write-Host "  端口: $($existing.Port)"
        if ($existingUrl) {
            Write-Host "  地址: $existingUrl"
        }
        else {
            Write-Warn2 '未能从启动日志恢复当前访问地址，请查看日志或先停止再重新启动'
        }

        if ($existing.LanAddress -and $existingUrl -and $existingUrl -match '^(https?)://[^/]+(/.*)?$') {
            $scheme = $Matches[1]
            $path = if ($Matches[2]) { $Matches[2] } else { '/' }
            Write-Note "局域网 $scheme`://$($existing.LanAddress):$($existing.Port)$path"
        }
        Write-Host ''

        # ----- 进程锁定：复用分支同样可开 -----------------------------------
        # 服务已在运行时启用锁定，监视的就是现有进程；它退出后按它当时用的
        # 参数（端口 / 绑定地址 / TLS）拉起。
        $keepAliveChoice = Select-KeepAliveEnabled -KeepAlive:$KeepAlive -NoKeepAlive:$NoKeepAlive -Yes:$Yes
        if ($keepAliveChoice.Authoritative) {
            Save-DshStateExtra -Extra @{ keepAlive = [bool]$keepAliveChoice.Enabled }
        }

        if ($NoBrowser) {
            Write-Note '已跳过打开浏览器（-NoBrowser）'
        }
        elseif ($existingUrl) {
            Write-Step '打开浏览器'
            if (Open-DshUrl -Url $existingUrl) { Write-Ok '已在默认浏览器中打开' }
            else { Write-Warn2 '请手动复制上面的地址到浏览器' }
        }

        if ($keepAliveChoice.Enabled) {
            $watchLaunch = @{
                BinPath     = (Get-DshBinPath)
                Port        = $existing.Port
                Workspace   = $script:DshLauncher.DefaultWorkspace
                HostAddress = [string]$existing.LanAddress
                WaitSeconds = 90
            }
            if ($existing.UseTls) {
                $tlsPaths = Get-DshTlsPaths
                if ((Test-Path $tlsPaths.ServerCrt) -and (Test-Path $tlsPaths.ServerKey)) {
                    $watchLaunch['TlsCertPath'] = $tlsPaths.ServerCrt
                    $watchLaunch['TlsKeyPath']  = $tlsPaths.ServerKey
                }
                else {
                    Write-Warn2 'TLS 证书文件缺失，自动拉起时会退回 HTTP'
                }
            }
            if ($runDeElevated) { $watchLaunch['DeElevated'] = $true }
            Write-Host ''
            Write-Step '进程锁定'
            $null = Invoke-DshKeepAliveWatch -Port $existing.Port -ServiceId $existing.ProcessId -LaunchArgs $watchLaunch
        }

        Write-Host ''
        Write-Note '停止服务: .\stop-dsh.ps1'
        exit 0
    }

    # ----- 版本选择 -------------------------------------------------------
    $version = Get-DshRunVersion

    if (-not $version) {
        Write-Warn2 '尚未安装 DSH'

        # 首次安装要下载约 180 MB 的压缩包、展开后占约 640 MB，先问一句。
        if (-not $Yes) {
            $answer = Read-ConfirmKey -Prompt '  是否现在下载并安装 DSH（下载约 180 MB，占用约 640 MB）？' -Default 'Y'
            if ($answer -ne 'Y') {
                Write-Note '已取消。需要时重新运行本脚本即可。'
                exit 0
            }
        }

        Write-Step '解析最新发行版'

        $nodeVersion = Get-LocalNodeVersion
        $latest = Get-LatestPublishedVersion -Channel 'auto'
        Write-Ok "最新发行版 $($latest.Version)"
        foreach ($skip in $latest.Skipped) { Write-Note "跳过 $skip" }

        $engines = Get-VersionEngines -Version $latest.Version
        $check = Test-NodeCompatibility -EnginesNodeRange $engines
        if (-not $check.Compatible) {
            throw "本机 Node $($check.NodeVersion) 不满足 $($latest.Version) 要求的 '$($check.Range)'。请运行 update-dsh.ps1 或升级 Node。"
        }

        $version = Install-DshVersion -Version $latest.Version -AllowCancel
        Save-DshState -Version $version -Channel $latest.Channel
        Write-Ok "已安装 $version"
    }
    elseif ($Install) {
        Write-Step "重装 $version"
        $version = Install-DshVersion -Version $version
        Write-Ok "已重装 $version"
    }
    else {
        Write-Ok "使用已安装版本 $version"
    }

    $binPath = Get-DshBinPath
    if (-not (Test-Path $binPath)) {
        throw "找不到 DSH 入口：$binPath。请运行 update-dsh.ps1 重新安装。"
    }

    # 启动前校验：版本声明的 Node 要求必须满足，否则 dsh 会在启动时报错。
    $engines = Get-VersionEngines -Version $version
    if (-not [string]::IsNullOrWhiteSpace($engines)) {
        $check = Test-NodeCompatibility -EnginesNodeRange $engines
        if (-not $check.Compatible) {
            throw "本机 Node $($check.NodeVersion) 不满足 $version 要求的 '$($check.Range)'。请升级 Node 或运行 update-dsh.ps1 换一个兼容版本。"
        }
        Write-Ok "Node $($check.NodeVersion) 满足 $version 的 node $engines"
    }

    # ----- 端口 -----------------------------------------------------------
    # 单实例：自己的服务在上面的复用分支已经处理；这里只确认目标端口可用。
    # 端口被别的程序占用时明确报错，让用户自己决定换端口还是先停占用者。
    Write-Step "准备端口"

    if (Test-PortFree -Port $Port) {
        Write-Ok "端口 $Port 空闲"
    }
    else {
        $owner = Get-PortOwner -Port $Port
        if ($owner -and $owner.IsDsh) {
            throw "端口 $Port 已被另一个 DSH 服务占用（PID $($owner.ProcessId)），且不属于当前启动器的 runtime。请先停止它，或用 -Port 换一个端口。"
        }
        elseif ($owner) {
            throw "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，且不是 DSH 服务。请先停止它，或用 -Port 换一个端口。"
        }
        else {
            throw "端口 $Port 不可用。请换一个端口：.\start-dsh.ps1 -Port 3081"
        }
    }

    # ----- 工作区 ---------------------------------------------------------
    if (-not (Test-Path $Workspace)) {
        # 默认工作区归脚本自己管，缺了就建出来，这样用户把整个目录拷到新机器上
        # 不会因为少一个空目录而退回到“当前目录”。
        if ($Workspace -eq $script:DshLauncher.DefaultWorkspace) {
            New-Item -ItemType Directory -Path $Workspace -Force | Out-Null
            Write-Note "已创建工作区 $Workspace"
        }
        else {
            Write-Warn2 "工作区不存在，改为当前目录: $Workspace"
            $Workspace = (Get-Location).Path
        }
    }
    Write-Note "工作区: $Workspace"

    # ----- 连接方式 -------------------------------------------------------
    # 先定协议再选地址：地址列表的说明文字要写成 https:// 还是 http://，
    # 顺序反了会先显示 http:// 再实际跑 https，很误导。
    Write-Step '选择连接方式'
    $useTls = Select-AccessScheme -Tls:$Tls -NoTls:$NoTls -Yes:$Yes
    if ($useTls) { Write-Note '使用 HTTPS（浏览器视为安全连接，可录音）' }
    else { Write-Note '使用 HTTP（通过局域网地址打开时无法录音）' }

    # ----- 访问地址 -------------------------------------------------------
    # 一次启动只能绑一个地址（dsh web --host 只接受单个具体网卡地址，
    # 明确拒绝 0.0.0.0），所以这里把「本机」和各个局域网地址摆成一个列表
    # 让用户当场选，而不是在菜单里预先把它们拆成两个键。
    Write-Step '选择访问地址'
    $lanAddress = Select-AccessAddress -Lan:$Lan -LanHost $LanHost -Https:$useTls -Yes:$Yes
    if ($lanAddress) {
        Write-Note "局域网访问已开启，绑定 $lanAddress"
    }
    else {
        Write-Note '仅本机访问（127.0.0.1）'
    }

    # ----- 进程锁定 -------------------------------------------------------
    # 放在连接方式/访问地址都定了之后：锁定要记住的就是「这一组完整设置」，
    # 意外拉起时原样重放，不再重新询问。
    Write-Step '进程锁定'
    $keepAliveChoice = Select-KeepAliveEnabled -KeepAlive:$KeepAlive -NoKeepAlive:$NoKeepAlive -Yes:$Yes
    if ($keepAliveChoice.Authoritative) {
        Save-DshStateExtra -Extra @{ keepAlive = [bool]$keepAliveChoice.Enabled }
    }
    if ($keepAliveChoice.Enabled) {
        Write-Ok '已启用：服务意外退出时自动拉起（不打开浏览器）'
        Write-Note '启动完成后本窗口进入监视；按 Q 结束监视（服务继续运行）'
    }
    else {
        Write-Note '未启用'
    }

    # ----- 证书 -----------------------------------------------------------
    # 证书要覆盖「所有可能被访问的地址」，而不只是绑定的那一个：
    # 绑了局域网时本机也想用 127.0.0.1 打开，而 SAN 里没有它就会报警。
    $tlsInfo = $null
    if ($useTls) {
        Write-Step '准备 HTTPS 证书'

        $tlsHosts = @('localhost', '127.0.0.1')
        if ($lanAddress) { $tlsHosts += $lanAddress }
        # 其余局域网地址一并纳入：换网线、换 Wi-Fi 之后不必再信任一次。
        foreach ($a in @(Get-LanAddresses)) { $tlsHosts += $a.IP }
        $tlsHosts += (Get-LocalHostNames)
        $tlsHosts = @($tlsHosts | Where-Object { $_ } | Select-Object -Unique)

        try {
            $tlsInfo = Initialize-DshTls -Hosts $tlsHosts -TrustCa
        }
        catch {
            throw "准备 HTTPS 证书失败：$($_.Exception.Message)`n只想用 HTTP 时，启动时「是否启用 HTTPS」选 N，或加 -NoTls。"
        }

        if (-not $tlsInfo.Trusted) {
            # 能跑 HTTPS 但没被信任 == 浏览器照样拦，等于没解决录音问题。
            # 必须说出来，而不是默默报成功。
            Write-Warn2 '本地 CA 尚未加入受信任根，浏览器仍会提示证书无效'
            Write-Note 'Windows 会弹「安全警告」框，需要你点「是」才会真正信任。'
            Write-Note "也可以稍后手动导入：$($tlsInfo.CaPath)"
        }

        Save-DshStateExtra -Extra @{ tlsEnabled = $true }
    }
    else {
        Save-DshStateExtra -Extra @{ tlsEnabled = $false }
    }

    # ----- 启动 -----------------------------------------------------------
    Write-Step "启动 dsh web"
    $launchArgs = @{
        BinPath     = $binPath
        Port        = $Port
        Workspace   = $Workspace
        HostAddress = $lanAddress
        WaitSeconds = $WaitSeconds
    }
    if ($tlsInfo) {
        $launchArgs['TlsCertPath'] = $tlsInfo.CertPath
        $launchArgs['TlsKeyPath'] = $tlsInfo.KeyPath
    }
    if ($runDeElevated) { $launchArgs['DeElevated'] = $true }
    $launch = Start-DshWebServer @launchArgs
    Write-Ok "服务已就绪 (PID $($launch.ServiceId))"

    # ----- 打开浏览器 -----------------------------------------------------
    Write-Host ''
    Write-Host '  DSH Web UI 已启动' -ForegroundColor Green
    Write-Host "  版本: $version"
    Write-Host "  端口: $Port"
    Write-Host "  协议: $(if ($useTls) { 'HTTPS' } else { 'HTTP' })"
    Write-Host "  地址: $($launch.Url)"

    if ($lanAddress) {
        # 局域网地址要让用户能直接复制到手机/另一台机器上，
        # token 必须带上，否则对方只能拿到 401。
        #
        # 协议跟着实际监听走（$launch.Url 已由 dsh 打印），不能再写死 http：
        # 启用 TLS 后写 http:// 会让对方连上去直接失败。
        $lanUrl = $null
        if ($launch.Url -match '^(https?)://[^/]+(/.*)?$') {
            $scheme = $Matches[1]
            $path = if ($Matches[2]) { $Matches[2] } else { '/' }
            $lanUrl = "$scheme`://$lanAddress`:$Port$path"
        }
        Write-Host ''
        Write-Host '  局域网访问' -ForegroundColor Cyan
        Write-Host "  地址: $lanUrl"
        Write-Note '同一局域网内的手机/电脑用这个地址打开即可'
        Write-Note '注意：地址里带一次性 token，不要发到公共群聊'

        if ($useTls) {
            if ($tlsInfo -and $tlsInfo.Trusted) {
                Write-Note 'HTTPS 已就绪：对方浏览器打开即为安全连接，可录音'
            }
            else {
                Write-Note '提示：本机 CA 未受信任时，对方浏览器会先提示证书风险'
            }
        }
        else {
            Write-Note 'HTTP 下对方浏览器不允许录音（麦克风 API 不可用）'
        }
    }

    Write-Host ''

    if ($NoBrowser) {
        Write-Note '已跳过打开浏览器（-NoBrowser）'
    }
    else {
        Write-Step '打开浏览器'
        if (Open-DshUrl -Url $launch.Url) {
            Write-Ok '已在默认浏览器中打开'
        }
        else {
            Write-Warn2 '请手动复制上面的地址到浏览器'
        }
    }

    Write-Host ''
    Write-Note "停止服务: .\stop-dsh.ps1   或   Get-Process -Id $($launch.ServiceId) | Stop-Process -Force"
    Write-Note "查看日志: $($launch.StdoutLog)"

    # ----- 进程锁定监视 ---------------------------------------------------
    # 走到这里说明服务已经起来了；监视循环返回后脚本才结束。
    if ($keepAliveChoice.Enabled) {
        $watchLaunch = @{
            BinPath     = $binPath
            Port        = $Port
            Workspace   = $Workspace
            HostAddress = $lanAddress
            WaitSeconds = $WaitSeconds
        }
        if ($tlsInfo) {
            $watchLaunch['TlsCertPath'] = $tlsInfo.CertPath
            $watchLaunch['TlsKeyPath']  = $tlsInfo.KeyPath
        }
        if ($runDeElevated) { $watchLaunch['DeElevated'] = $true }
        Write-Host ''
        Write-Step '进程锁定监视'
        $null = Invoke-DshKeepAliveWatch -Port $Port -ServiceId $launch.ServiceId -LaunchArgs $watchLaunch
    }
}
catch {
    Write-Host ''
    if ($_.Exception.Message -like '*已取消*') {
        Write-Warn2 $_.Exception.Message
        Write-Note '下载已中断，未安装任何东西。'
    }
    else {
        Write-Fail $_.Exception.Message
    }
    $exitCode = 1
}

if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1' -and $env:DSH_LAUNCHER_MENU -ne '1') {
    Wait-AnyKey -Prompt '按任意键关闭此窗口…'
}

exit $exitCode
