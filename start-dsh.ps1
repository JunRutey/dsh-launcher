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

.PARAMETER Install
    强制重装当前记录的版本（修复用）。

.PARAMETER WaitSeconds
    等待服务打印 URL 的最长秒数，默认 90。

.EXAMPLE
    .\start-dsh.ps1

.EXAMPLE
    .\start-dsh.ps1 -Port 3081 -NoBrowser
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [string]$Workspace = '',
    [switch]$NoBrowser,
    [switch]$Install,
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
        Write-Warn2 '尚未安装 DSH，先安装一个与本机 Node 兼容的最新发行版'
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

        $version = Install-DshVersion -Version $latest.Version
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
    Write-Step "准备端口 $Port"
    $owner = Get-PortOwner -Port $Port
    if ($owner) {
        if ($owner.IsDsh) {
            Write-Warn2 "端口 $Port 已被 DSH 占用 (PID $($owner.ProcessId))，先停止它"
            $null = Stop-DshOnPort -Port $Port
            Write-Ok "端口 $Port 已释放"
        }
        else {
            throw "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，且不是 DSH 进程。请换端口：.\start-dsh.ps1 -Port 3081"
        }
    }
    else {
        Write-Ok "端口 $Port 空闲"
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

    # ----- 启动 -----------------------------------------------------------
    Write-Step "启动 dsh web"
    $launch = Start-DshWebServer -BinPath $binPath -Port $Port -Workspace $Workspace -WaitSeconds $WaitSeconds
    Write-Ok "服务已就绪 (PID $($launch.Process.Id))"

    # ----- 打开浏览器 -----------------------------------------------------
    Write-Host ''
    Write-Host '  DSH Web UI 已启动' -ForegroundColor Green
    Write-Host "  版本: $version"
    Write-Host "  地址: $($launch.Url)"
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
    Write-Note "停止服务: .\stop-dsh.ps1   或   Get-Process -Id $($launch.Process.Id) | Stop-Process -Force"
    Write-Note "查看日志: $($launch.StdoutLog)"
}
catch {
    Write-Host ''
    Write-Fail $_.Exception.Message
    $exitCode = 1
}

if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1' -and $env:DSH_LAUNCHER_MENU -ne '1') {
    Wait-AnyKey -Prompt '按任意键关闭此窗口…'
}

exit $exitCode
