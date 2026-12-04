#requires -Version 5.1
<#
.SYNOPSIS
    DSH 工具箱：交互式菜单，按单个字母直接执行，无需回车。

.DESCRIPTION
    首次运行会自动检测并安装 DSH，然后显示菜单。
    菜单里按一个字母立即执行对应操作，执行完按任意键返回菜单。
    按 Q 退出。

.PARAMETER Action
    跳过菜单直接执行某个操作：start / status / update / stop。
    适合做快捷方式或脚本调用。

.PARAMETER Rest
    其余参数原样转发给子脚本。

.PARAMETER NoRelocate
    不迁移到 文档\dsh-launcher，就地运行。仅用于开发调试。

.EXAMPLE
    .\dsh-launcher.ps1

.EXAMPLE
    .\dsh-launcher.ps1 -Action start
#>
[CmdletBinding()]
param(
    [ValidateSet('start', 'status', 'update', 'stop')]
    [string]$Action = '',

    [switch]$NoRelocate,

    # 其余参数原样转发给子脚本，例如 start -NoBrowser / start -Port 3081。
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Rest = @()
)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

$scriptDir = $PSScriptRoot

# 菜单里的子脚本不需要各自的“按任意键关闭”提示，也不看状态脚本的暂停逻辑。
$env:DSH_LAUNCHER_MENU = '1'

function Invoke-DshAction {
    param([Parameter(Mandatory)][string]$Name)

    $map = @{
        'start'  = 'start-dsh.ps1'
        'status' = 'status-dsh.ps1'
        'update' = 'update-dsh.ps1'
        'stop'   = 'stop-dsh.ps1'
    }

    $scriptPath = Join-Path $scriptDir $map[$Name]
    if (-not (Test-Path $scriptPath)) {
        Write-Fail "找不到脚本：$scriptPath"
        return 1
    }

    Write-Host ''
    # 剩余参数转成 hashtable 再 splat，命名参数才不会退化成位置参数。
    $splat = ConvertTo-SplatArguments -Arguments $Rest
    & $scriptPath @splat
    $code = $LASTEXITCODE
    Write-Host ''
    return $code
}

function Show-Menu {
    # 先取一次状态，把关键信息显示在菜单顶部。
    $version = Get-InstalledDshVersion
    $instances = @(Get-DshInstances)

    $versionText = if ($version) { $version } else { '未安装' }

    # 多开之后菜单顶部要能看出跑着几个实例。
    if ($instances.Count -eq 0) {
        $owner = Get-PortOwner -Port $script:DshLauncher.DefaultPort
        $serviceText = if (-not $owner) { '未运行' } else { "端口被 $($owner.Name) 占用" }
    }
    elseif ($instances.Count -eq 1) {
        $ports = ($instances[0].Ports | Sort-Object) -join ', '
        $serviceText = "运行中 1 个 (端口 $ports)"
    }
    else {
        $allPorts = ($instances | ForEach-Object { $_.Ports } | Sort-Object -Unique) -join ', '
        $serviceText = "运行中 $($instances.Count) 个 (端口 $allPorts)"
    }

    $homeText = Split-Path $script:DshLauncher.Home -Leaf

    Write-Host ''
    Write-Host '  ┌────────────────────────────────────────────────┐' -ForegroundColor Cyan
    Write-Host '  │            DSH 工具箱                          │' -ForegroundColor Cyan
    Write-Host '  └────────────────────────────────────────────────┘' -ForegroundColor Cyan
    Write-Host ''
    Write-Host "    版本  $versionText" -ForegroundColor Gray
    Write-Host "    服务  $serviceText" -ForegroundColor Gray
    Write-Host "    目录  $homeText" -ForegroundColor Gray
    Write-Host ''
    Write-Host '  ─────────────────────────────────────────────────' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '    [S]  启动 DSH（自动打开浏览器）' -ForegroundColor White
    Write-Host '    [T]  查看当前状态' -ForegroundColor White
    Write-Host '    [U]  更新 DSH（从 npm）' -ForegroundColor White
    Write-Host '    [P]  停止 DSH（多个实例时可选择）' -ForegroundColor White
    Write-Host ''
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
        $null = Invoke-LauncherRelocate -Yes:(-not (Test-InteractiveConsole))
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
while ($true) {
    Show-Menu

    # 单键输入，不需要回车。
    $choice = Read-MenuKey -Prompt '  请按键：'
    Write-Host ''

    # 无法读取按键（非交互环境）时退出，避免死循环。
    if ([string]::IsNullOrEmpty($choice)) { break }

    switch ($choice) {
        'S' { $null = Invoke-DshAction -Name 'start' }
        'T' { $null = Invoke-DshAction -Name 'status' }
        'U' { $null = Invoke-DshAction -Name 'update' }
        'P' { $null = Invoke-DshAction -Name 'stop' }
        'C' { $null = Invoke-LauncherUpdate }
        'Q' { }
        default {
            Write-Warn2 "无效选项：$choice（可用 S / T / U / P / C / Q）"
            Start-Sleep -Milliseconds 700
            continue
        }
    }

    if ($choice -eq 'Q') { break }

    # 执行完一屏操作后停一下，便于看清结果。
    if ($choice -in @('S', 'T', 'U', 'P', 'C')) {
        Wait-AnyKey -Prompt '按任意键返回菜单…'
    }
}

Write-Host ''
Write-Host '  已退出 DSH 工具箱' -ForegroundColor DarkGray
Write-Host ''
exit 0
