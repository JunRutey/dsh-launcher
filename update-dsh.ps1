#requires -Version 5.1
<#
.SYNOPSIS
    一键把 DSH 更新到最新发行版，或从版本列表里挑一个装。

.DESCRIPTION
    从 npm 解析已发布版本，与本机已安装版本比较。

    默认（菜单里走这条）会列出所有比当前新的版本，让用户用单个字母/数字键
    挑选要装哪一个；-Yes 则直接装最新版，-Check 只查不装。

    若更新期间有 DSH Web 服务在运行，会先停止它，更新完成后可用 -Restart 自动拉起。

.PARAMETER Channel
    auto   : 所有已发布版本中最大的 semver（含预发布），即真正的最新发行版。默认。
    latest : npm 的 latest dist-tag（通常落在稳定线）。
    next   : npm 的 next dist-tag。
    alpha  : npm 的 alpha dist-tag。

.PARAMETER Check
    只检查是否有新版本，不安装。

.PARAMETER Yes
    不询问，直接安装最新版本。适合脚本/计划任务调用。

.PARAMETER Force
    即使版本相同也重新安装（修复损坏的安装）。

.PARAMETER AllowNodeMismatch
    忽略新版对 Node 版本的要求强制安装。通常不建议。

.PARAMETER Restart
    更新完成后自动启动服务（等价于接着运行 start-dsh.ps1）。

.PARAMETER Port
    与 -Restart 配合使用的端口，默认 3080。

.EXAMPLE
    .\update-dsh.ps1

.EXAMPLE
    .\update-dsh.ps1 -Check

.EXAMPLE
    .\update-dsh.ps1 -Yes

.EXAMPLE
    .\update-dsh.ps1 -Channel latest -Restart
#>
[CmdletBinding()]
param(
    [ValidateSet('auto', 'latest', 'next', 'alpha')]
    [string]$Channel = 'auto',
    [switch]$Check,
    [switch]$Yes,
    [switch]$Force,
    [switch]$AllowNodeMismatch,
    [switch]$Restart,
    [int]$Port = 0
)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

if ($Port -le 0) { $Port = $script:DshLauncher.DefaultPort }

$exitCode = 0
$didUpdate = $false
$targetVersion = $null
$stoppedForUpdate = $false

try {
    Write-Step '检查运行环境'
    $nodeVersion = Get-LocalNodeVersion
    Write-Ok "Node.js $nodeVersion"

    # ----- 当前版本 -------------------------------------------------------
    $current = Get-DshRunVersion
    if ($current) {
        Write-Ok "当前版本 $current"
    }
    else {
        Write-Note '尚未安装 DSH'
    }

    # ----- 目标版本 -------------------------------------------------------
    Write-Step "解析可用版本（渠道 $Channel）"

    if ($Channel -ne 'auto') {
        $latest = Get-LatestPublishedVersion -Channel $Channel
    }
    else {
        # auto 模式：在兼容本机 Node 的版本里取最大；让函数自己跳过不兼容项。
        $latest = Get-LatestPublishedVersion -Channel 'auto'
    }

    $targetVersion = $latest.Version

    # 选版本：只查不装时不问；已安装过才谈得上“新版本”。
    # 默认走选择器，命令行加 -Yes 跳过直接装最新。
    if (-not $Check -and -not $Yes -and $current) {
        $picked = Select-DshVersion -CurrentVersion $current -NodeVersion $nodeVersion
        if (-not $picked) {
            Write-Host ''
            Write-Host '  没有选择版本，已退出（未做任何改动）' -ForegroundColor Yellow
            Write-Host ''
            exit 0
        }
        $targetVersion = $picked
        Write-Ok "已选择 $targetVersion"
    }
    else {
        Write-Ok "最新发行版 $targetVersion"
        if ($latest.PSObject.Properties.Name -contains 'Skipped') {
            foreach ($skip in @($latest.Skipped)) {
                if ($skip) { Write-Note "跳过 $skip" }
            }
        }
    }

    # ----- Node 兼容性 ----------------------------------------------------
    $engines = Get-VersionEngines -Version $targetVersion
    $nodeCheck = Test-NodeCompatibility -EnginesNodeRange $engines

    if ([string]::IsNullOrWhiteSpace($engines)) {
        Write-Note '该版本未声明 Node 引擎要求'
    }
    elseif ($nodeCheck.Compatible) {
        Write-Ok "Node $($nodeCheck.NodeVersion) 满足要求 node $engines"
    }
    else {
        if ($AllowNodeMismatch) {
            Write-Warn2 "Node $($nodeCheck.NodeVersion) 不满足 $targetVersion 要求的 '$engines'，但已指定 -AllowNodeMismatch，继续"
        }
        else {
            throw "本机 Node $($nodeCheck.NodeVersion) 不满足 $targetVersion 要求的 '$engines'。请先升级 Node.js（winget upgrade --id OpenJS.NodeJS.LTS），或用 -AllowNodeMismatch 强制更新。"
        }
    }

    # ----- 比较 -----------------------------------------------------------
    $comparison = if ($current) { Compare-Semver $targetVersion $current } else { 1 }

    if ($comparison -lt 0) {
        Write-Warn2 "已安装的 $current 比 $targetVersion 更新（可能是本地预发布构建）"
        if (-not $Force) {
            Write-Note '如无必要不降级。要强制覆盖请加 -Force'
            throw '已是最新，无需更新。'
        }
    }

    if ($comparison -eq 0 -and -not $Force) {
        Write-Host ''
        Write-Host '  已是最新发行版' -ForegroundColor Green
        Write-Host "  版本: $current"
        Write-Host ''
        exit 0
    }

    if ($Check) {
        Write-Host ''
        Write-Host '  发现新版本（-Check 模式，未安装）' -ForegroundColor Yellow
        Write-Host "  当前: $current"
        Write-Host "  目标: $targetVersion"
        Write-Host ''
        exit 0
    }

    # ----- 停服务 ---------------------------------------------------------
    # 多开时可能有多个实例，更新前要全部停掉：它们都从同一个 runtime 加载，
    # 边跑边替换 node_modules 会让运行中的实例行为异常。
    $instances = @(Get-DshInstances)
    if ($instances.Count -gt 0) {
        Write-Step "停止运行中的 $($instances.Count) 个实例"
        foreach ($inst in $instances) {
            try {
                $null = Stop-DshProcess -ProcessId $inst.ProcessId
                Write-Ok "已停止 PID $($inst.ProcessId)"
                $stoppedForUpdate = $true
            }
            catch {
                Write-Warn2 "停止 PID $($inst.ProcessId) 失败：$($_.Exception.Message)"
            }
        }
    }
    else {
        $owner = Get-PortOwner -Port $Port
        if ($owner -and -not $owner.IsDsh) {
            Write-Warn2 "端口 $Port 被非 DSH 进程占用，跳过停止（不影响更新）"
        }
    }

    # ----- 安装 -----------------------------------------------------------
    $action = if ($comparison -eq 0) { "重装 $current" } elseif ($current) { "$current -> $targetVersion" } else { "安装 $targetVersion" }
    Write-Step "安装 DSH $action"

    $installed = Install-DshVersion -Version $targetVersion -AllowCancel
    Save-DshState -Version $installed -Channel $latest.Channel

    # ----- 校验（进度条的最后 10%）---------------------------------------
    Write-Step '校验安装'
    Write-ProgressBar -Percent 95 -Detail '校验安装文件…'
    Write-Host ''

    $binPath = Get-DshBinPath
    if (-not (Test-Path $binPath)) { throw "安装后找不到入口文件: $binPath" }

    $reported = (& node $binPath --version 2>&1 | Select-Object -First 1)
    $reported = ("$reported").Trim()
    if ($LASTEXITCODE -ne 0) { throw '运行 dsh --version 失败' }

    if ((Compare-Semver $reported $installed) -ne 0) {
        throw "版本自检不一致：state 记录 $installed，dsh --version 报告 $reported"
    }

    Write-ProgressBar -Percent 100 -Detail "校验通过：dsh --version = $reported"
    Write-Host ''
    $didUpdate = $true

    Write-Host ''
    Write-Host '  更新完成' -ForegroundColor Green
    Write-Host "  版本: $installed"
    Write-Host ''

    # ----- 重启 -----------------------------------------------------------
    if ($Restart) {
        Write-Step '重新启动服务'
        & (Join-Path $PSScriptRoot 'start-dsh.ps1') -Port $Port -WaitSeconds 90
        if ($LASTEXITCODE -ne 0) { throw '更新成功，但重启服务失败。请手动运行 start-dsh.ps1。' }
    }
    elseif ($stoppedForUpdate) {
        Write-Note '服务已停止，运行 .\start-dsh.ps1 重新启动'
    }
}
catch {
    Write-Host ''
    # 用户主动取消不算失败。
    if ($_.Exception.Message -like '*已取消*') {
        Write-Warn2 $_.Exception.Message
        Write-Note '下载已中断，未安装任何东西。'
        $exitCode = 1
    }
    else {
        Write-Fail $_.Exception.Message
        if ($didUpdate) {
            Write-Note "注意：本次已安装 $targetVersion，但后续步骤失败。"
        }
        $exitCode = 1
    }
}

if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1' -and $env:DSH_LAUNCHER_MENU -ne '1') {
    Wait-AnyKey -Prompt '按任意键关闭此窗口…'
}

exit $exitCode
