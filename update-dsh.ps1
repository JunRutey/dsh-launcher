#requires -Version 5.1
<#
.SYNOPSIS
    一键把 DSH 更新到最新发行版，或从版本列表里挑一个装；
    也可以回退到之前用过的版本。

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

.PARAMETER Rollback
    回退模式：不从 npm 找新版本，而是列出本机以前用过、被换下来的版本
    （记录在 state.json 的 history 里），用单键选一个装回去。
    配合 -Yes 时直接回退到最近一个版本。
    紧邻当前版本的上一版保留在本机，选中后直接切换；更早的版本从 npm 下载。

.PARAMETER Version
    直接指定要装的版本号，跳过一切选择。回退和"装某个特定旧版本"都用它。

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
    [switch]$Rollback,
    [string]$Version = '',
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
    #
    # 三条路，默认查新版必须联网；回退和指定版本若命中本机上一版可直接切换：
    #   -Rollback    从 state.json 的历史里挑（上一版本机切换，更早的走 npm）
    #   -Version x   直接指名要哪一个（命中本机上一版也可离线切换）
    #   默认         问 npm 要最新版，再让用户从新版本列表里挑
    $targetVersion = ''
    $channelUsed = $Channel

    if ($Rollback) {
        Write-Step '解析可回退的版本'

        $history = @(Get-DshVersionHistory)
        if ($history.Count -eq 0) {
            Write-Host ''
            Write-Warn2 '没有可回退的历史版本'
            Write-Note '只记录了用本启动器装过、并被换下来的版本。第一次更新之后才会有历史。'
            Write-Note '要装某个特定版本：.\update-dsh.ps1 -Version 0.2.9'
            Write-Host ''
            exit 0
        }

        if ($Yes) {
            $targetVersion = $history[0]
            Write-Ok "回退到最近用过的版本 $targetVersion"
        }
        else {
            $picked = Select-DshRollbackVersion -CurrentVersion $current
            if (-not $picked) {
                Write-Host ''
                Write-Host '  已取消，未做任何改动' -ForegroundColor Yellow
                Write-Host ''
                exit 0
            }
            $targetVersion = $picked
            Write-Ok "已选择 $targetVersion"
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($Version)) {
        Write-Step "指定版本 $Version"
        $trimmed = $Version.Trim().TrimStart('v', 'V')
        try { $null = ConvertTo-SemverParts $trimmed } catch { throw "版本号 '$Version' 看不懂，应形如 0.2.9 或 0.3.0-alpha.1。" }
        $targetVersion = $trimmed
        Write-Ok "目标 $targetVersion"
    }
    else {
        Write-Step "解析可用版本（渠道 $Channel）"

        # auto 模式：在兼容本机 Node 的版本里取最大；让函数自己跳过不兼容项。
        $latest = Get-LatestPublishedVersion -Channel $Channel
        $targetVersion = $latest.Version
        if ($latest.PSObject.Properties.Name -contains 'Channel') { $channelUsed = $latest.Channel }

        # 选版本：只查不装时不问；已安装过才谈得上“新版本”。
        # 默认走选择器，命令行加 -Yes 跳过直接装最新。
        if (-not $Check -and -not $Yes -and $current) {
            $picked = Select-DshVersion -CurrentVersion $current -NodeVersion $nodeVersion
            if (-not $picked) {
                Write-Host ''
                # 两种情况都返回 $null，但含义不同：没有更新的版本 vs 用户取消。
                if (-not $script:LastSelectHadNewer) {
                    Write-Host "  已是最新发行版（当前 $current）" -ForegroundColor Green
                }
                else {
                    Write-Host '  已取消，未做任何改动' -ForegroundColor Yellow
                }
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

    # 回退和 -Version 本来就是奔着"不是最新"去的，不该被"默认不降级"挡住。
    # $explicitTarget 为真时 -Force 的语义已经隐含在用户的明确请求里。
    $explicitTarget = $Rollback -or (-not [string]::IsNullOrWhiteSpace($Version))

    if ($comparison -lt 0) {
        if ($explicitTarget) {
            Write-Note "将降级 $current -> $targetVersion"
        }
        elseif (-not $Force) {
            Write-Warn2 "目标 $targetVersion 比已安装的 $current 更旧"
            Write-Note '默认不降级。确实要装旧版本请加 -Force'
            Write-Host ''
            exit 0
        }
        else {
            Write-Warn2 "目标 $targetVersion 比已安装的 $current 更旧"
            Write-Note '已指定 -Force，继续降级'
        }
    }

    if ($comparison -eq 0 -and -not $Force -and -not $explicitTarget) {
        Write-Host ''
        Write-Host '  已是最新发行版' -ForegroundColor Green
        Write-Host "  版本: $current"
        Write-Host ''
        exit 0
    }

    if ($comparison -eq 0 -and $explicitTarget) {
        # 选中的就是当前版本：重装一遍是修复手段，说明一下再继续。
        Write-Note "目标就是当前版本 $current，将重装一遍"
    }

    if ($Check) {
        Write-Host ''
        Write-Host '  已确定目标版本（-Check 模式，未安装）' -ForegroundColor Yellow
        Write-Host "  当前: $current"
        Write-Host "  目标: $targetVersion"
        Write-Host ''
        exit 0
    }

    # ----- 停服务 ---------------------------------------------------------
    # 只停当前启动器 runtime 启动的 DSH Web 服务；其他目录或程序的进程绝不碰。
    $services = @(Get-DshOwnedServices)
    if ($services.Count -gt 0) {
        if ($services.Count -eq 1) {
            Write-Step "停止当前启动器的 DSH 服务 (PID $($services[0].ProcessId))"
        }
        else {
            Write-Step "停止旧版多开遗留的 $($services.Count) 个服务"
        }
        $stopFailed = 0
        foreach ($service in $services) {
            try {
                $null = Stop-DshProcess -ProcessId $service.ProcessId
                Write-Ok "已停止 PID $($service.ProcessId)"
                $stoppedForUpdate = $true
            }
            catch {
                $stopFailed++
                Write-Warn2 "停止 PID $($service.ProcessId) 失败：$($_.Exception.Message)"
            }
        }
        if ($stopFailed -gt 0) {
            throw '有 DSH 服务未能停止，无法安全替换 runtime。请手动停止后重试。'
        }
    }
    else {
        $owner = Get-PortOwner -Port $Port
        if ($owner) {
            if ($owner.IsDsh) {
                Write-Note "端口 $Port 上有另一个 DSH 服务（PID $($owner.ProcessId)），不属于当前启动器，本次不动它"
            }
            else {
                Write-Warn2 "端口 $Port 被非 DSH 进程占用，跳过停止（不影响更新）"
            }
        }
    }

    # ----- 安装 -----------------------------------------------------------
    $useLocalCache = $false
    $cachedRollback = Get-DshRollbackCacheVersion
    if ($cachedRollback -and $comparison -ne 0 -and $current) {
        $useLocalCache = ((Compare-Semver ([string]$cachedRollback) ([string]$targetVersion)) -eq 0)
    }

    $action = if ($comparison -eq 0) { "重装 $current" }
        elseif ($useLocalCache) { "切换到本机保留的上一版本 $targetVersion（不访问 npm）" }
        elseif ($current) { "$current -> $targetVersion" }
        else { "安装 $targetVersion" }
    Write-Step "安装 DSH $action"

    $installed = Install-DshVersion -Version $targetVersion -AllowCancel

    # ----- 校验 -----------------------------------------------------------
    # 这里以前会画 95% / 100% 两帧进度条。百分比既然已经从安装阶段去掉，
    # 校验阶段就不该再凭空补一个数——直接说在做什么、结果是什么。
    Write-Step '校验安装'
    Write-Note '运行 dsh --version 确认可执行…'

    $reported = Get-DshReportedVersion -Root $script:DshLauncher.Runtime

    if ((Compare-Semver $reported $installed) -ne 0) {
        throw "版本自检不一致：state 记录 $installed，dsh --version 报告 $reported"
    }

    # state.json 放在校验**之后**写。
    # 之前是先写后校验：万一 dsh --version 对不上，state 里已经记成新版本，
    # 但实际装的东西是坏的，下次启动会按错误的记录去跑。
    #
    # Save-DshState 顺手把被换下来的版本记进 history，回退功能靠它。
    # 回退装回来的版本不来自任何 dist-tag，channel 单独记一个 rollback。
    $channelToSave = if ($Rollback) { 'rollback' } else { $channelUsed }
    Save-DshState -Version $installed -Channel $channelToSave

    Write-Ok "校验通过：dsh --version = $reported"
    $didUpdate = $true

    Write-Host ''
    $doneTitle = if ($Rollback) { '  回退完成' } else { '  更新完成' }
    Write-Host $doneTitle -ForegroundColor Green
    Write-Host "  版本: $installed"
    Write-Host ''

    # 不满意度是更新之后才出现的情绪，所以在这里就把退路说清楚。
    $remainingHistory = @(Get-DshVersionHistory)
    if ($remainingHistory.Count -gt 0) {
        Write-Note "可回退: $($remainingHistory -join ', ')（菜单按 R，或 .\update-dsh.ps1 -Rollback）"
    }
    $keptPrevious = Get-DshRollbackCacheVersion
    if ($keptPrevious) {
        Write-Note "本机保留上一版 $keptPrevious（回退时直接切换）；更早版本回退时从 npm 下载"
    }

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
        # 现在 Install-DshVersion 带回滚：取消时旧版本已经还原回去了，
        # 所以不能说「未安装任何东西」——要说清楚现在用的是哪个版本。
        $stillThere = Get-InstalledDshVersion
        if ($stillThere) {
            Write-Note "已恢复到 $stillThere，可以继续使用"
        }
        else {
            Write-Note '下载已中断，当前没有可用的 DSH 安装'
        }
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
