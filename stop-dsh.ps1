#requires -Version 5.1
<#
.SYNOPSIS
    停止由 start-dsh.ps1 启动的 DSH Web 服务。

.PARAMETER Port
    要停止的端口，默认 3080。

.EXAMPLE
    .\stop-dsh.ps1
#>
[CmdletBinding()]
param([int]$Port = 0)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

if ($Port -le 0) { $Port = $script:DshLauncher.DefaultPort }

$exitCode = 0

try {
    $owner = Get-PortOwner -Port $Port
    if (-not $owner) {
        Write-Ok "端口 $Port 上没有运行中的服务"
    }
    elseif (-not $owner.IsDsh) {
        Write-Warn2 "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，且不是 DSH 进程，未操作"
        $exitCode = 1
    }
    else {
        Write-Step "停止 DSH (PID $($owner.ProcessId))"
        $null = Stop-DshOnPort -Port $Port
        Write-Ok "已停止，端口 $Port 已释放"
    }
}
catch {
    Write-Fail $_.Exception.Message
    $exitCode = 1
}

if ($env:DSH_LAUNCHER_NO_PAUSE -ne '1' -and $env:DSH_LAUNCHER_MENU -ne '1') {
    Wait-AnyKey -Prompt '按任意键关闭此窗口…'
}

exit $exitCode
