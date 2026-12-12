#requires -Version 5.1
<#
.SYNOPSIS
    一键启动 DSH Web UI，并自动用浏览器打开带 token 的界面。

.DESCRIPTION
    使用 runtime 目录里已安装的 DSH（由 update-dsh.ps1 维护版本）启动 dsh web，
    解析启动输出中的带 token URL，然后交给默认浏览器打开。

    首次运行时若尚未安装，会自动安装一个与本机 Node 兼容的最新发行版。

.PARAMETER Port
    监听端口，默认 3080。若该端口已被本脚本启动的旧 DSH 进程占用，会先结束它。

.PARAMETER Workspace
    启动目录，决定 dsh web 的默认工作区。
    默认是脚本目录下的 workspace（不存在会自动创建）。

.PARAMETER NoBrowser
    只启动服务并打印 URL，不打开浏览器。

.PARAMETER Lan
    跳过「从哪里访问」的询问，直接挑一个本机局域网地址绑定。
    用于脚本/计划任务。不给时会列出「仅本机」和各个局域网地址让用户选。

.PARAMETER LanHost
    显式指定要绑定的本机局域网地址（如 192.168.1.10），不再询问。
    指定后隐含开启局域网访问。

.PARAMETER DataDir
    这次启动用哪个数据目录。
      shared    共用 ~\.dsh（默认）
      isolated  用本目录下的 .dsh，适合多开做隔离测试
    不指定时：主目录静默用共用；只有实例目录（dsh-launcher-a … -z）
    才会交互询问一次。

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
    .\start-dsh.ps1 -DataDir isolated
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [string]$Workspace = '',
    [switch]$NoBrowser,
    [switch]$Lan,
    [string]$LanHost = '',
    [ValidateSet('', 'shared', 'isolated')]
    [string]$DataDir = '',
    [switch]$Install,
    [switch]$Yes,
    [int]$WaitSeconds = 90
)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

if ($Port -le 0) { $Port = $script:DshLauncher.DefaultPort }
if ([string]::IsNullOrWhiteSpace($Workspace)) { $Workspace = $script:DshLauncher.DefaultWorkspace }

$exitCode = 0

try {
    Write-Step '检查运行环境'

    $nodeVersion = Get-LocalNodeVersion
    Write-Ok "Node.js $nodeVersion"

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
    # 多开：端口被占就自动往后找空闲的，而不是杀掉别人或直接报错。
    Write-Step "准备端口"

    if (Test-PortFree -Port $Port) {
        Write-Ok "端口 $Port 空闲"
    }
    else {
        $owner = Get-PortOwner -Port $Port
        if ($owner -and -not $owner.IsDsh) {
            $auto = Find-FreePort -StartPort $Port
            if (-not $auto) { throw "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，且找不到其他空闲端口。" }
            Write-Warn2 "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，改用 $auto"
            $Port = $auto
        }
        elseif ($owner -and $owner.IsDsh) {
            # 已经有一个 DSH 在跑：默认再多开一个，而不是把它停掉。
            $auto = Find-FreePort -StartPort ($Port + 1)
            if (-not $auto) { throw "端口 $Port 已被另一个 DSH 实例占用 (PID $($owner.ProcessId))，且找不到其他空闲端口。" }
            Write-Ok "已有实例占用 $Port，新实例使用 $auto（多开）"
            $Port = $auto
        }
        else {
            # 端口被占但拿不到归属（受限环境）：直接换一个。
            $auto = Find-FreePort -StartPort ($Port + 1)
            if (-not $auto) { throw "端口 $Port 不可用，且找不到其他空闲端口。" }
            Write-Note "端口 $Port 不可用，改用 $auto"
            $Port = $auto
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

    # ----- 数据目录 -------------------------------------------------------
    # -DataDir 显式指定了就照办；没指定时主目录静默用共用，
    # 只有实例目录（-a … -z）才会问一句，避免常驻实例把每次启动都打断。
    $dshHome = Select-DshHome -Yes:$Yes -Mode $DataDir
    if ($dshHome) { Write-Note "数据目录: $dshHome（本实例独立）" }
    else { Write-Note "数据目录: 共用（默认）" }

    # ----- 访问地址 -------------------------------------------------------
    # 一次启动只能绑一个地址（dsh web --host 只接受单个具体网卡地址，
    # 明确拒绝 0.0.0.0），所以这里把「本机」和各个局域网地址摆成一个列表
    # 让用户当场选，而不是在菜单里预先把它们拆成两个键。
    Write-Step '选择访问地址'
    $lanAddress = Select-AccessAddress -Lan:$Lan -LanHost $LanHost -Yes:$Yes
    if ($lanAddress) {
        Write-Note "局域网访问已开启，绑定 $lanAddress"
    }
    else {
        Write-Note '仅本机访问（127.0.0.1）'
    }

    # ----- 启动 -----------------------------------------------------------
    Write-Step "启动 dsh web"
    $launch = Start-DshWebServer -BinPath $binPath -Port $Port -Workspace $Workspace -DshHome $dshHome -HostAddress $lanAddress -WaitSeconds $WaitSeconds
    Write-Ok "服务已就绪 (PID $($launch.ServiceId))"

    # 登记到实例表，之后停服务/状态查询靠它识别归属（不依赖 CIM）。
    Register-DshInstance -ProcessId $launch.ServiceId -Port $Port -LauncherHome $script:DshLauncher.Home -DshHome $dshHome -LanAddress $lanAddress

    # ----- 打开浏览器 -----------------------------------------------------
    Write-Host ''
    Write-Host '  DSH Web UI 已启动' -ForegroundColor Green
    Write-Host "  版本: $version"
    Write-Host "  端口: $Port"
    Write-Host "  地址: $($launch.Url)"

    if ($lanAddress) {
        # 局域网地址要让用户能直接复制到手机/另一台机器上，
        # token 必须带上，否则对方只能拿到 401。
        $lanUrl = $null
        if ($launch.Url -match '^(https?://[^/]+)(/.*)?$') {
            $path = if ($Matches[2]) { $Matches[2] } else { '/' }
            $lanUrl = "http://$lanAddress`:$Port$path"
        }
        Write-Host ''
        Write-Host '  局域网访问' -ForegroundColor Cyan
        Write-Host "  地址: $lanUrl"
        Write-Note '同一局域网内的手机/电脑用这个地址打开即可'
        Write-Note '注意：地址里带一次性 token，不要发到公共群聊'
    }

    $otherCount = @(Get-DshInstances).Count
    if ($otherCount -gt 1) { Write-Host "  实例: 共 $otherCount 个在跑（多开）" }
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
