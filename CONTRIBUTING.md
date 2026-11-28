# 开发说明

面向要改这个启动器的人。只想知道怎么用，看 [README](README.md)。

## 目录结构

```
dsh-launcher/
├── dsh-launcher.cmd      双击入口（纯 ASCII，只负责选 PowerShell 并转发参数）
├── dsh-launcher.ps1      菜单主体
├── dsh-common.ps1        公共库：semver、npm 调用、端口、快捷方式、自更新
├── start-dsh.ps1         启动服务、解析 token URL、开浏览器
├── status-dsh.ps1        状态查看
├── update-dsh.ps1        更新 DSH 本体
├── stop-dsh.ps1          停止服务
├── build-release.ps1     打包发行版
├── .github/workflows/    打 tag 自动出包
├── README.md
├── LICENSE
└── .gitignore
```

**仓库里没有 `runtime/`。** DSH 本体在用户首次运行时从 npm 装进 `runtime/`，被 `.gitignore` 排除。

## 改代码

### 编码要求（最容易踩的坑）

| 文件 | 要求 | 原因 |
|---|---|---|
| `*.ps1` | **UTF-8 带 BOM** | Windows PowerShell 5.1 无 BOM 时按 ANSI 代码页读，中文乱码导致解析失败 |
| `*.cmd` | **纯 ASCII** | `cmd.exe` 用 OEM 代码页解析批处理 |

用 PowerShell 做字符串替换写回文件时会**丢 BOM**。改完必须补：

```powershell
$p = 'dsh-common.ps1'
$t = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
[System.IO.File]::WriteAllText($p, $t, (New-Object System.Text.UTF8Encoding($true)))
```

`build-release.ps1` 打包时会检查并自动补 BOM，语法错误会直接中止打包。但别依赖它——本地跑一遍更省时间。

### 语法检查

```powershell
foreach($f in Get-ChildItem *.ps1){
  $errs=$null; $toks=$null
  [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName,[ref]$toks,[ref]$errs)
  if($errs.Count){ "XX $($f.Name)"; $errs | Select-Object -First 3 }
  else { "OK $($f.Name)" }
}
```

### 必须两个 PowerShell 版本都测

`.cmd` 优先用 `pwsh`（7），没有就用 `powershell`（5.1）。两者都能跑是硬要求。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\dsh-launcher.ps1 -Action status
pwsh       -NoProfile -ExecutionPolicy Bypass -File .\dsh-launcher.ps1 -Action status
```

## 已知的坑

这些都是实际踩过并修掉的，改相关代码时别退回去。

### 1. npm 调用不能用管道

```powershell
# XX 会永久卡住
& npm install ... 2>&1 | ForEach-Object { ... }
```

npm 的安装脚本会派生孙进程（node-gyp、prebuild），孙进程继承了 stdout 写端，PowerShell 的管道要等所有写端关闭，结果安装完成后仍然挂起。

现方案：由 `cmd.exe` 执行并重定向到文件，PowerShell 用 `System.Diagnostics.Process` 等待，同时增量读文件回显。

### 2. 不能用 `Process.BeginOutputReadLine()`

在 Windows PowerShell 5.1 下，事件回调跑在独立 runspace，脚本块里访问外部变量会让**整个进程静默退出**（退出码 2，无任何错误输出）。

### 3. `Start-Process -PassThru` 的 ExitCode 可能是 `$null`

5.1 下带重定向时如此。改用 `System.Diagnostics.Process` + 显式 `WaitForExit()`。

### 4. 数组 splatting 会把命名参数变成位置参数

```powershell
# XX -NoBrowser 会撞到 [int]$Port 上
& $script @RestArray
```

用 `ConvertTo-SplatArguments` 转成 hashtable 再 splat。

### 5. 日志文件被独占

子进程的 stdout 重定向会独占文件句柄，普通 `ReadAllText` 会抛共享冲突。用 `Read-TextShared`（显式 `FileShare.ReadWrite`）。

### 6. 桌面路径会被 OneDrive 重定向

```powershell
# XX 指向的地方用户看不到
$env:USERPROFILE\Desktop

# OK
[Environment]::GetFolderPath('Desktop')
```

### 7. 自更新回滚要有条件

只有真的写过文件才回滚。否则 `backup\` 里留着旧备份时，一个在校验阶段就被拒绝的坏包会把当前正常版本倒退回旧备份。

### 8. `Copy-Item` 目标为目录时不报错

会**把文件复制进那个目录**，而不是失败。构造测试用例时要注意。

### 9. `RawUI.ReadKey` 在输入重定向时不会抛异常，会无限阻塞

这是最隐蔽的一个。

```powershell
# XX stdin 被重定向到空文件时会永久挂起
try { $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown') } catch { ... }
```

`ReadKey` 读的是**控制台输入缓冲区**，不是 stdin。所以 stdin 被重定向时它既不报错也不返回，`catch` 里的回退分支**永远不会执行**。

计划任务、`|` 管道、部分 IDE 输出窗口都会触发。

正确做法是先判断：

```powershell
if (-not [Console]::IsInputRedirected) {
    $key = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
}
```

注意 `Read-Host` 也不是可靠的回退——stdin 指向空文件时它读到 EOF 后在部分宿主下同样不返回。宁可明确返回空串，让调用方决定退出。

## 自更新是怎么工作的

拆成两段：

- `Invoke-LauncherUpdate` —— 走网络，查 GitHub release、下载 `*-src.zip`
- `Invoke-LauncherApplyPackage` —— 解压、校验、备份、覆盖、回滚

拆开是为了能用本地 zip 单独测后半段，不必依赖网络和真实 release。

**为什么可以更新正在运行的脚本：** PowerShell 启动时把整个 `.ps1` 读进内存再执行，运行期间改文件不影响正在跑的这一份。

**包结构约定：** 顶层是 `<仓库名>-<版本>\`，和 GitHub 自动生成的 archive 一致。解压逻辑会剥掉这一层，所以两种来源走同一套代码。

**资产命名：** `*-src.zip`。自更新按这个模式匹配。

## 发版

1. 改 `dsh-common.ps1` 里的 `Version = 'x.y.z'`
2. 填 `RepoOwner`（首次发版前，为空时 `[C]` 会优雅跳过）
3. 提交并打 tag：

```powershell
git add -A
git commit -m "release: x.y.z"
git tag vx.y.z
git push --tags
```

GitHub Actions 会自动构建并创建 release。

本地先验证打包能过：

```powershell
.\build-release.ps1
```

## 测试自更新

不用真发版。造一个高版本号的包，直接调后半段：

```powershell
# 复制一份脚本到临时目录当“已安装的旧版本”
$sim = Join-Path $env:TEMP "dsh-sim"
# ... 复制文件，改 dsh-common.ps1 里的 Version 为 0.9.0 ...

# 造一个 1.0.0 的包，然后：
. "$sim\dsh-common.ps1"
Invoke-LauncherApplyPackage -ZipPath "dist\dsh-launcher-1.0.0-src.zip" -ExpectedVersion '1.0.0'
```

要测回滚，构造一个缺 `dsh-common.ps1` 的坏包，验证文件没有被改动。
