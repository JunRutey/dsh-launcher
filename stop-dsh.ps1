#requires -Version 5.1
<#
.SYNOPSIS
    停止当前启动器启动的 DSH Web 服务。

.DESCRIPTION
    启动器为单实例：没有选择列表，也不会停止其他程序或插件的 sidecar。
    不带参数时会停止当前 runtime 启动的服务（升级前旧版多开遗留的服务也会一并收尾）。

.PARAMETER Port
    只停止监听该端口的当前启动器服务。

.PARAMETER ProcessId
    直接指定要停止的服务 PID；必须确实是当前 runtime 的 dsh web 进程。

.EXAMPLE
    .\stop-dsh.ps1

.EXAMPLE
    .\stop-dsh.ps1 -Port 3080
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [int]$ProcessId = 0
)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

$exitCode = 0

try {
    # ----- 指定 PID -----
    if ($ProcessId -gt 0) {
        Write-Step "停止 PID $ProcessId"
        $null = Stop-DshProcess -ProcessId $ProcessId
        Write-Ok "已停止 PID $ProcessId"
        exit 0
    }

    $services = @(Get-DshOwnedServices)

    # ----- 指定端口 -----
    if ($Port -gt 0) {
        $owner = Get-PortOwner -Port $Port
        if (-not $owner) {
            Write-Ok "端口 $Port 上没有运行中的服务"
            exit 0
        }
        if (-not $owner.IsDsh) {
            Write-Warn2 "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，且不是 DSH Web 服务，未操作"
            exit 1
        }
        if (@($services | Where-Object { $_.ProcessId -eq $owner.ProcessId }).Count -eq 0) {
            Write-Warn2 "端口 $Port 上的 DSH (PID $($owner.ProcessId)) 不属于当前启动器的 runtime，未操作"
            exit 1
        }

        Write-Step "停止 DSH (PID $($owner.ProcessId)，端口 $Port)"
        $null = Stop-DshProcess -ProcessId $owner.ProcessId
        Write-Ok "已停止，端口 $Port 已释放"
        exit 0
    }

    # ----- 默认：停止当前启动器的服务 -----
    if ($services.Count -eq 0) {
        Write-Ok '没有运行中的 DSH 服务'
        exit 0
    }

    if ($services.Count -eq 1) {
        $only = $services[0]
        Write-Step "停止 DSH 服务 (PID $($only.ProcessId)，端口 $($only.Port))"
    }
    else {
        Write-Warn2 "检测到 $($services.Count) 个旧版多开遗留的服务，一并停止"
    }

    $failed = 0
    foreach ($service in $services) {
        try {
            $null = Stop-DshProcess -ProcessId $service.ProcessId
            Write-Ok "已停止 PID $($service.ProcessId)（端口 $($service.Port)）"
        }
        catch {
            $failed++
            Write-Warn2 "停止 PID $($service.ProcessId) 失败：$($_.Exception.Message)"
        }
    }
    if ($failed -gt 0) { $exitCode = 1 }
    elseif ($services.Count -gt 1) { Write-Ok '已停止全部遗留服务' }
    else { Write-Ok '已停止' }
}
catch {
    Write-Fail $_.Exception.Message
    $exitCode = 1
}

if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1' -and $env:DSH_LAUNCHER_MENU -ne '1') {
    Wait-AnyKey -Prompt '按任意键关闭此窗口…'
}

exit $exitCode
