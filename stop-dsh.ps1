#requires -Version 5.1
<#
.SYNOPSIS
    停止 DSH Web 服务。

.DESCRIPTION
    允许多开后，停止操作必须按 PID 隔离，不能“停掉占着某个端口的那一个”。

      * 只跑着一个实例 → 直接停掉，不用选。
      * 跑着多个实例     → 先列出全部实例，用单键选要停哪一个。

    永远不会碰不是 DSH 的进程。

.PARAMETER Port
    只停占用该端口的实例。给了这个参数就不再列清单询问。

.PARAMETER ProcessId
    直接指定要停的 PID。用于脚本调用。

.PARAMETER All
    停掉所有 DSH 实例。

.EXAMPLE
    .\stop-dsh.ps1

.EXAMPLE
    .\stop-dsh.ps1 -All
#>
[CmdletBinding()]
param(
    [int]$Port = 0,
    [int]$ProcessId = 0,
    [switch]$All
)

. (Join-Path $PSScriptRoot 'dsh-common.ps1')

$exitCode = 0

function Format-InstanceLabel {
    param($Instance, [string]$Key)
    $ports = ($Instance.Ports | Sort-Object) -join ', '
    $ver = ''
    $dir = ''
    # 从命令行里试着找出实例所在目录，多开时能一眼区分。
    if ($Instance.CommandLine -match '([A-Za-z]:\\[^"]*?)\\runtime\\node_modules') {
        $dir = Split-Path $Matches[1] -Leaf
    }
    if ($dir) { $ver = "  [$dir]" }
    return ("    [{0}]  端口 {1,-12} PID {2,-8} 内存 {3} MB{4}" -f $Key, $ports, $Instance.ProcessId, $Instance.MemoryMb, $ver)
}

try {
    # ----- 指定 PID -----
    if ($ProcessId -gt 0) {
        Write-Step "停止 PID $ProcessId"
        $null = Stop-DshProcess -ProcessId $ProcessId
        Write-Ok "已停止 PID $ProcessId"
        exit 0
    }

    # ----- 指定端口 -----
    if ($Port -gt 0) {
        $owner = Get-PortOwner -Port $Port
        if (-not $owner) {
            Write-Ok "端口 $Port 上没有运行中的服务"
            exit 0
        }
        if (-not $owner.IsDsh) {
            Write-Warn2 "端口 $Port 被 $($owner.Name) (PID $($owner.ProcessId)) 占用，且不是 DSH 进程，未操作"
            exit 1
        }
        Write-Step "停止占用端口 $Port 的实例 (PID $($owner.ProcessId))"
        $null = Stop-DshProcess -ProcessId $owner.ProcessId
        Write-Ok "已停止，端口 $Port 已释放"
        exit 0
    }

    # ----- 枚举实例 -----
    $instances = @(Get-DshInstances)

    if ($instances.Count -eq 0) {
        Write-Ok '没有正在运行的 DSH 实例'
        exit 0
    }

    # ----- 全部停掉 -----
    if ($All) {
        Write-Step "停止全部 $($instances.Count) 个实例"
        $failed = @()
        foreach ($inst in $instances) {
            try {
                $null = Stop-DshProcess -ProcessId $inst.ProcessId
                Write-Ok "已停止 PID $($inst.ProcessId)（端口 $(($inst.Ports | Sort-Object) -join ', ')）"
            }
            catch {
                $failed += $inst.ProcessId
                Write-Warn2 "停止 PID $($inst.ProcessId) 失败：$($_.Exception.Message)"
            }
        }
        if ($failed.Count -gt 0) { $exitCode = 1 }
        exit $exitCode
    }

    # ----- 只有一个：直接停 -----
    if ($instances.Count -eq 1) {
        $only = $instances[0]
        Write-Step "停止 DSH (PID $($only.ProcessId)，端口 $(($only.Ports | Sort-Object) -join ', '))"
        $null = Stop-DshProcess -ProcessId $only.ProcessId
        Write-Ok '已停止'
        exit 0
    }

    # ----- 多个：列出来让用户选 -----
    Write-Host ''
    Write-Host "  检测到 $($instances.Count) 个运行中的实例" -ForegroundColor Cyan
    Write-Host ''

    $keys = @('1','2','3','4','5','6','7','8','9')
    for ($code = 65; $code -le 90; $code++) { $keys += [string][char]$code }

    $shown = @($instances | Select-Object -First $keys.Count)
    for ($i = 0; $i -lt $shown.Count; $i++) {
        Write-Host (Format-InstanceLabel -Instance $shown[$i] -Key $keys[$i]) -ForegroundColor White
    }

    Write-Host ''
    Write-Host '    按对应字母/数字键选择要停止的实例，[A] 全部停止，[Q] 取消' -ForegroundColor DarkGray
    Write-Host ''

    if (-not (Test-InteractiveConsole)) {
        Write-Warn2 '非交互环境无法选择，请用 -ProcessId、-Port 或 -All 指定'
        exit 1
    }

    while ($true) {
        $choice = Read-MenuKey -Prompt '  请按键：'
        Write-Host ''

        if ([string]::IsNullOrEmpty($choice)) { exit 1 }
        if ($choice -eq 'Q') {
            Write-Note '已取消'
            exit 0
        }

        if ($choice -eq 'A') {
            Write-Step "停止全部 $($instances.Count) 个实例"
            foreach ($inst in $instances) {
                try {
                    $null = Stop-DshProcess -ProcessId $inst.ProcessId
                    Write-Ok "已停止 PID $($inst.ProcessId)"
                }
                catch { Write-Warn2 "停止 PID $($inst.ProcessId) 失败：$($_.Exception.Message)"; $exitCode = 1 }
            }
            exit $exitCode
        }

        $idx = [array]::IndexOf($keys, $choice)
        if ($idx -lt 0 -or $idx -ge $shown.Count) {
            Write-Warn2 "无效选项：$choice"
            continue
        }

        $target = $shown[$idx]
        Write-Step "停止 PID $($target.ProcessId)（端口 $(($target.Ports | Sort-Object) -join ', ')）"
        try {
            $null = Stop-DshProcess -ProcessId $target.ProcessId
            Write-Ok '已停止'
        }
        catch {
            Write-Fail $_.Exception.Message
            $exitCode = 1
        }
        exit $exitCode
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
