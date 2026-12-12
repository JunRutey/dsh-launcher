#requires -Version 5.1
<#
.SYNOPSIS
    显示当前 DSH 运行状态：版本、服务、端口、工作区、插件数量。

.PARAMETER Port
    要检查的端口，默认 3080。

.EXAMPLE
    .\status-dsh.ps1
#>
[CmdletBinding()]
param([int]$Port = 0)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

if ($Port -le 0) { $Port = $script:DshLauncher.DefaultPort }

$exitCode = 0

try {
    Write-Step 'DSH 当前状态'

    # ----- 版本 -----------------------------------------------------------
    $installed = Get-InstalledDshVersion
    $state = Get-DshState

    if ($installed) {
        Write-Ok "已安装版本 $installed"
        # state.json 可能缺 version 字段（只写过 shortcutCreated 的早期状态），
        # StrictMode 下直接读会抛异常，必须先判断属性存在。
        if ($state -and (Test-HasProperty $state 'version')) {
            $stateVersion = [string]$state.version
            if ($stateVersion -eq $installed) {
                Write-Note "state.json 记录一致（$stateVersion）"
            }
            else {
                Write-Warn2 "state.json 记录 $stateVersion 与磁盘 $installed 不一致（以磁盘为准）"
            }
        }
        else {
            Write-Note 'state.json 缺失或不可读'
        }
    }
    else {
        Write-Warn2 '尚未安装 DSH（运行更新脚本可安装）'
    }

    # ----- 可回退的版本 ---------------------------------------------------
    # 更新后不满意时，用户第一反应是来看"现在是什么版本、还能退回哪个"，
    # 所以把历史也摆在这里，不用先去按 R 才知道有没有退路。
    $history = @(Get-DshVersionHistory)
    if ($history.Count -gt 0) {
        Write-Note "可回退 $($history -join ', ')（菜单按 R）"
    }

    # ----- Node -----------------------------------------------------------
    try {
        $nodeVersion = Get-LocalNodeVersion
        Write-Note "Node.js $nodeVersion"
        if ($installed) {
            $engines = Get-VersionEngines -Version $installed
            if (-not [string]::IsNullOrWhiteSpace($engines)) {
                $check = Test-NodeCompatibility -EnginesNodeRange $engines
                if ($check.Compatible) { Write-Note "满足该版本要求 node $engines" }
                else { Write-Warn2 "不满足该版本要求 node $engines" }
            }
        }
    }
    catch { Write-Warn2 $_.Exception.Message }

    # ----- 服务 -----------------------------------------------------------
    # 多开之后这里要列出所有实例，而不只是看默认端口。
    Write-Step '服务状态'
    $instances = @(Get-DshInstances)

    if ($instances.Count -eq 0) {
        Write-Warn2 '未在运行'

        # 端口被别的程序占着时额外提示一句，方便排查。
        $owner = Get-PortOwner -Port $Port
        if ($owner -and -not $owner.IsDsh) {
            Write-Note "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用"
        }
    }
    elseif ($instances.Count -eq 1) {
        $only = $instances[0]
        $ports = ($only.Ports | Sort-Object) -join ', '
        Write-Ok "运行中，PID $($only.ProcessId)，端口 $ports"
        if ($only.MemoryMb -gt 0) { Write-Note "内存占用约 $($only.MemoryMb) MB" }
        if ($only.StartTime) {
            try {
                $uptime = (Get-Date) - $only.StartTime
                Write-Note ("已运行 {0} 小时 {1} 分钟" -f [int]$uptime.TotalHours, $uptime.Minutes)
            }
            catch { }
        }
        Write-Note "地址 $($only.Scheme)://127.0.0.1:$($only.Port)（token 每次启动变化）"

        # 局域网模式启动的实例，登记表里记了绑定的网卡地址。
        $lan = ''
        if ($only.PSObject.Properties.Name -contains 'LanAddress') { $lan = [string]$only.LanAddress }
        if ($lan) {
            Write-Note "局域网 $($only.Scheme)://$lan`:$($only.Port)（同一网络的设备可访问）"
        }
    }
    else {
        Write-Ok "运行中 $($instances.Count) 个实例"
        foreach ($inst in $instances) {
            $ports = ($inst.Ports | Sort-Object) -join ', '
            Write-Note ("PID {0,-8} 端口 {1,-12} {2} {3} MB" -f $inst.ProcessId, $ports, $inst.Scheme.ToUpper(), $inst.MemoryMb)
            $lan = ''
            if ($inst.PSObject.Properties.Name -contains 'LanAddress') { $lan = [string]$inst.LanAddress }
            if ($lan) { Write-Note ("         局域网 {0}://{1}:{2}" -f $inst.Scheme, $lan, $inst.Port) }
        }
        Write-Note '停某一个用 [P]（菜单里会列出来选）'
    }

    # ----- HTTPS 证书 -----------------------------------------------------
    # 录音能不能用取决于这张证书是否被信任，所以状态里必须能一眼看出
    # "有没有装、装没装进信任根"，否则用户只会看到"服务在跑"却不知道为什么不能录音。
    $tlsPaths = Get-DshTlsPaths
    $tlsState = Get-DshTlsState
    $ca = Get-DshLocalCa

    if ($ca) {
        Write-Step 'HTTPS 证书'
        $trusted = Test-DshCaTrusted -Ca $ca
        if ($trusted) { Write-Ok '本地 CA 已被信任（浏览器认可 HTTPS）' }
        else { Write-Warn2 '本地 CA 未加入受信任根，浏览器会拦截 HTTPS 地址' }

        if (Test-Path $tlsPaths.ServerCrt) {
            try {
                $leaf = ConvertFrom-PemCertificate -Pem ([System.IO.File]::ReadAllText($tlsPaths.ServerCrt))
                if ($leaf) {
                    Write-Note "服务器证书有效期至 $($leaf.NotAfter.ToString('yyyy-MM-dd'))"
                }
            }
            catch { }
        }

        if ($tlsState -and (Test-HasProperty $tlsState 'hosts')) {
            Write-Note "覆盖地址 $((@($tlsState.hosts)) -join ', ')"
        }
        Write-Note "CA 文件 $($tlsPaths.CaCrt)"
    }
    elseif ($tlsState) {
        Write-Step 'HTTPS 证书'
        Write-Warn2 '证书记录存在但文件缺失（下次以 HTTPS 启动会自动重建）'
    }

    # ----- 数据目录 -------------------------------------------------------
    # DSH 自己的规则：显式配置 > $DSH_HOME > ~\.dsh。这里按同样的优先级显示，
    # 免得装了第二个 DSH 却看的是另一份数据。
    $dshHome = $env:DSH_HOME
    if ([string]::IsNullOrWhiteSpace($dshHome)) { $dshHome = Join-Path $env:USERPROFILE '.dsh' }
    Write-Note "数据目录 $dshHome"

    # ----- 安装位置 -------------------------------------------------------
    # 装在推荐位置之外也能用，但提醒一下，免得用户日后自己都找不到。
    # 注意不能把变量命名为 $home：$HOME 是 PowerShell 只读自动变量，且变量名不区分大小写。
    $scriptHome = $script:DshLauncher.Home
    $recommendedHome = $script:DshLauncher.RecommendedHome
    Write-Note "程序目录 $scriptHome"
    if ($scriptHome.TrimEnd('\') -ine $recommendedHome.TrimEnd('\')) {
        Write-Note "（推荐位置是 $recommendedHome；装在别处不影响使用）"
    }

    # ----- 工作区与插件 ---------------------------------------------------
    $profileDir = Join-Path $dshHome 'profiles\web'
    if (Test-Path (Join-Path $profileDir 'package.json')) {
        try {
            $pj = Get-Content (Join-Path $profileDir 'package.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $depCount = @($pj.dependencies.PSObject.Properties).Count
            $bundleCount = @($pj.dsh.profile.bundles).Count
            Write-Note "web profile: $depCount 个插件依赖，$bundleCount 个 bundle"
        }
        catch { }
    }

    # ----- 日志 -----------------------------------------------------------
    if (Test-Path $script:DshLauncher.LogDir) {
        $latest = Get-ChildItem $script:DshLauncher.LogDir -Filter 'dsh-web-*.log' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) { Write-Note "最近日志 $($latest.LastWriteTime)：$($latest.FullName)" }
    }
}
catch {
    Write-Fail $_.Exception.Message
    $exitCode = 1
}

# 在交互菜单里调用时不需要暂停
if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1' -and $env:DSH_LAUNCHER_MENU -ne '1') {
    Wait-AnyKey -Prompt '按任意键关闭此窗口…'
}

exit $exitCode
