#requires -Version 5.1
<#
.SYNOPSIS
    把启动器脚本打包成 GitHub release 用的源码包。

.DESCRIPTION
    只打包脚本，不含 runtime\。产物用于两件事：
      1. 首次分发给用户，解压到 文档\dsh-launcher 后双击运行；
      2. 启动器自更新（菜单里的 [C]）拉取同名资产覆盖脚本。

    包内顶层目录名必须是 <仓库名>-<版本>，例如 dsh-launcher-1.0.0。
    GitHub 自己生成的 archive 也是这个结构，启动器解压时会剥掉这一层；
    这里保持一致，两种来源的包走同一套解压逻辑。

.PARAMETER Version
    版本号，写进顶层目录名和 zip 文件名。默认从 dsh-common.ps1 里读。

.PARAMETER OutDir
    输出目录，默认 .\dist。

.EXAMPLE
    .\build-release.ps1
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$OutDir = '',
    # 打包用的仓库名，决定顶层目录名
    [string]$RepoName = 'dsh-launcher'
)

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $root 'dist' }
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

# 从公共库里读版本号，避免版本号有两个出处。
if ([string]::IsNullOrWhiteSpace($Version)) {
    $common = Join-Path $root 'dsh-common.ps1'
    if (-not (Test-Path $common)) { throw "找不到 dsh-common.ps1" }
    $text = [System.IO.File]::ReadAllText($common, [System.Text.Encoding]::UTF8)
    $m = [regex]::Match($text, "Version\s*=\s*'([0-9]+\.[0-9]+\.[0-9]+[^']*)'")
    if (-not $m.Success) { throw "在 dsh-common.ps1 里找不到 Version = 'x.y.z'" }
    $Version = $m.Groups[1].Value
}

Write-Host ""
Write-Host "  打包 dsh-launcher $Version" -ForegroundColor Cyan
Write-Host ""

# 只打包这些文件。清单必须和 dsh-common.ps1 里的 $LauncherManagedFiles 一致，
# 否则自更新时会出现“包里没有、但被期望覆盖”的文件。
$files = @(
    'dsh-launcher.cmd'
    'dsh-launcher.ps1'
    'dsh-common.ps1'
    'start-dsh.ps1'
    'status-dsh.ps1'
    'update-dsh.ps1'
    'stop-dsh.ps1'
    'README.md'
    'CHANGELOG.md'
    'CONTRIBUTING.md'
    'LICENSE'
    'build-release.ps1'
)

$missing = @()
foreach ($f in $files) {
    if (-not (Test-Path (Join-Path $root $f))) { $missing += $f }
}
if ($missing.Count -gt 0) {
    Write-Host "  缺少文件：$($missing -join ', ')" -ForegroundColor Red
    throw "打包中止。"
}

# 先用临时暂存目录摆成 <repo>-<version>\ 结构
$stage = Join-Path $env:TEMP ("dsh-launcher-build-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$top = Join-Path $stage "$RepoName-$Version"
New-Item -ItemType Directory -Path $top -Force | Out-Null

$totalBytes = 0
foreach ($f in $files) {
    $src = Join-Path $root $f
    Copy-Item -LiteralPath $src -Destination (Join-Path $top $f) -Force
    $totalBytes += (Get-Item $src).Length
}
Write-Host ("  已收集 {0} 个文件，共 {1:N1} KB" -f $files.Count, ($totalBytes / 1KB)) -ForegroundColor Green

# 把暂存目录里所有文件补回 UTF-8 BOM（.ps1 必须），并确认 .cmd 纯 ASCII。
# 这一层是防止“某次编辑丢了 BOM 却被打进发行包”的最后一道闸。
foreach ($f in $files) {
    $p = Join-Path $top $f
    if ($f -like '*.ps1') {
        $bytes = [System.IO.File]::ReadAllBytes($p)
        $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        if (-not $hasBom) {
            $t = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
            [System.IO.File]::WriteAllText($p, $t, (New-Object System.Text.UTF8Encoding($true)))
            Write-Host "  补回 BOM: $f" -ForegroundColor Yellow
        }
        # 语法检查，坏脚本不能进发行包
        $errs = $null; $toks = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$toks, [ref]$errs)
        if ($errs.Count -gt 0) {
            Write-Host "  $f 有 $($errs.Count) 个语法错误：" -ForegroundColor Red
            $errs | Select-Object -First 3 | ForEach-Object { Write-Host "    行 $($_.Extent.StartLineNumber): $($_.Message)" }
            throw "语法检查失败，打包中止。"
        }
    }
    elseif ($f -like '*.cmd') {
        $bytes = [System.IO.File]::ReadAllBytes($p)
        $nonAscii = @($bytes | Where-Object { $_ -gt 127 }).Count
        if ($nonAscii -gt 0) {
            throw "$f 含 $nonAscii 个非 ASCII 字节，cmd.exe 会解析失败。打包中止。"
        }
    }
}
Write-Host "  语法与编码检查通过" -ForegroundColor Green

# 打包。优先用系统自带 bsdtar：它比 Compress-Archive 快，且没有 2 GB 与长路径的老问题。
$zipName = "$RepoName-$Version-src.zip"
$zipPath = Join-Path $OutDir $zipName
if (Test-Path $zipPath) { Remove-Item $zipPath -Force }

$tar = Get-Command tar.exe -ErrorAction SilentlyContinue
if (-not $tar) { $tar = Get-Command tar -ErrorAction SilentlyContinue }

if ($tar) {
    # -a 按扩展名自动选 zip；-C 切到暂存目录，压缩包内路径才不带盘符
    & $tar.Source -a -c -f $zipPath -C $stage "$RepoName-$Version" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "tar 打包失败（退出码 $LASTEXITCODE）" }
    Write-Host "  使用 bsdtar 打包" -ForegroundColor DarkGray
}
else {
    Compress-Archive -Path $top -DestinationPath $zipPath -CompressionLevel Optimal -Force
    Write-Host "  使用 Compress-Archive 打包（未找到 tar）" -ForegroundColor DarkGray
}

Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue

if (-not (Test-Path $zipPath)) { throw "打包后找不到 $zipPath" }

$sizeKb = [math]::Round((Get-Item $zipPath).Length / 1KB, 1)
Write-Host ""
Write-Host "  完成" -ForegroundColor Green
Write-Host "  $zipPath  ($sizeKb KB)"
Write-Host ""
Write-Host "  上传到 GitHub release 时资产名保持 `"$zipName`" 不变，" -ForegroundColor DarkGray
Write-Host "  启动器的自更新按 *-src.zip 匹配这个资产。" -ForegroundColor DarkGray
Write-Host ""

exit 0
