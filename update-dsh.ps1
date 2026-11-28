#requires -Version 5.1
<#
.SYNOPSIS
    一键把 DSH 更新到最新发行版。

.DESCRIPTION
    从 npm 解析最新发行版（默认取所有已发布版本中最大的 semver，含预发布），
    与本机已安装版本比较，较新则安装并记录到 state.json。

    若更新期间有 DSH Web 服务在运行，会先停止它，更新完成后可用 -Restart 自动拉起。

.PARAMETER Channel
    auto   : 所有已发布版本中最大的 semver（含预发布），即真正的最新发行版。默认。
    latest : npm 的 latest dist-tag（通常落在稳定线）。
    next   : npm 的 next dist-tag。
    alpha  : npm 的 alpha dist-tag。

.PARAMETER Check
    只检查是否有新版本，不安装。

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
    .\update-dsh.ps1 -Channel latest -Restart
#>
[CmdletBinding()]
param(
    [ValidateSet('auto', 'latest', 'next', 'alpha')]
    [string]$Channel = 'auto',
    [switch]$Check,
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
    Write-Step "解析最新发行版（渠道 $Channel）"
    $latest = $null

    if ($Channel -ne 'auto') {
        $latest = Get-LatestPublishedVersion -Channel $Channel
    }
    else {
        # auto 模式：在兼容本机 Node 的版本里取最大；先试不设限，让函数自己跳不兼容项。
        $latest = Get-LatestPublishedVersion -Channel 'auto'
    }

    $targetVersion = $latest.Version
    Write-Ok "最新发行版 $targetVersion"

    if ($latest.PSObject.Properties.Name -contains 'Skipped') {
        foreach ($skip in @($latest.Skipped)) {
            if ($skip) { Write-Note "跳过 $skip" }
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
        Write-Warn2 "已安装的 $current 比 npm 上的 $targetVersion 更新（可能是本地预发布构建）"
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
        $exitCode = 0
    }
    else {
        if ($Check) {
            Write-Host ''
            Write-Host '  发现新版本（-Check 模式，未安装）' -ForegroundColor Yellow
            Write-Host "  当前: $current"
            Write-Host "  最新: $targetVersion"
            Write-Host ''
        }
        else {
            # ----- 停服务 -------------------------------------------------
            $owner = Get-PortOwner -Port $Port
            $stoppedForUpdate = $false
            if ($owner -and $owner.IsDsh) {
                Write-Step "停止运行中的服务 (PID $($owner.ProcessId))"
                $null = Stop-DshOnPort -Port $Port
                Write-Ok '已停止'
                $stoppedForUpdate = $true
            }
            elseif ($owner) {
                Write-Warn2 "端口 $Port 被非 DSH 进程占用，跳过停止（不影响更新）"
            }

            # ----- 安装 ---------------------------------------------------
            $action = if ($comparison -eq 0) { "重装 $current" } else { "$current -> $targetVersion" }
            Write-Step "安装 DSH $action"

            $installed = Install-DshVersion -Version $targetVersion
            Save-DshState -Version $installed -Channel $latest.Channel
            Write-Ok "已更新到 $installed"

            # ----- 校验 ---------------------------------------------------
            Write-Step '校验安装'
            $binPath = Get-DshBinPath
            if (-not (Test-Path $binPath)) { throw "安装后找不到入口文件: $binPath" }

            $reported = (& node $binPath --version 2>&1 | Select-Object -First 1)
            $reported = ("$reported").Trim()
            if ($LASTEXITCODE -ne 0) { throw "运行 dsh --version 失败" }

            if ((Compare-Semver $reported $installed) -ne 0) {
                throw "版本自检不一致：state 记录 $installed，dsh --version 报告 $reported"
            }
            Write-Ok "dsh --version = $reported"

            $didUpdate = $true

            Write-Host ''
            Write-Host '  更新完成' -ForegroundColor Green
            Write-Host "  版本: $installed"
            Write-Host ''

            # ----- 重启 ---------------------------------------------------
            if ($Restart) {
                Write-Step '重新启动服务'
                & (Join-Path $PSScriptRoot 'start-dsh.ps1') -Port $Port -WaitSeconds 90
                if ($LASTEXITCODE -ne 0) { throw '更新成功，但重启服务失败。请手动运行 start-dsh.ps1。' }
            }
            elseif ($stoppedForUpdate) {
                Write-Note '服务已停止，运行 .\start-dsh.ps1 重新启动'
            }
        }
    }
}
catch {
    Write-Host ''
    Write-Fail $_.Exception.Message
    if ($didUpdate) {
        Write-Note "注意：本次已安装 $targetVersion，但后续步骤失败。"
    }
    $exitCode = 1
}

if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1' -and $env:DSH_LAUNCHER_MENU -ne '1') {
    Wait-AnyKey -Prompt '按任意键关闭此窗口…'
}

exit $exitCode
