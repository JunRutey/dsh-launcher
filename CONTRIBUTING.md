# 开发说明

面向要改这个启动器的人。只想知道怎么用，看 [README](README.md)。

## 目录结构

```
dsh-launcher/
├── dsh-launcher.cmd      双击入口（纯 ASCII，只负责选 PowerShell 并转发参数）
├── dsh-launcher.ps1      菜单主体
├── dsh-common.ps1        公共库：semver、npm 调用、进度条、进程树、迁移、自更新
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

### 10. 关窗口杀不掉 npm —— 必须用 Job 对象

只 `Kill()` cmd.exe 不会带走 node。npm 是 `cmd.exe` → `node` → 安装脚本的三层结构，实测关掉窗口后 node 仍在后台把 600 MB 下完。

正确做法是把进程挂进带 `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` 的 Job 对象：

```powershell
Initialize-ProcessJobHelpers
$job = [DshProcessJob.Job]::Create()
$p = [System.Diagnostics.Process]::Start($psi)
$null = [DshProcessJob.Job]::Assign($job, $p.Id)   # 必须立刻，别等
```

**Assign 要紧接着 Start 做。** 中间隔几百毫秒，node 已经派生出来并脱离了 Job，之后 Terminate 只杀得掉 cmd。

不 Close 也没关系——PowerShell 进程一结束，句柄自动关闭，整棵树跟着结束。这正是「关窗口」能生效的原因。

### 11. 进度采样不能只看 runtime，也不能折算百分比

npm 分两段写盘：先下载 tarball 到 `_cacache`，全部下完才开始解压到 `--prefix`。只量 runtime 目录，整个下载阶段会一直是 0。

必须两处一起算，而且**要扣掉基线**——cache 里本来就有上一次的包（`_cacache` 实测 1.3 GB，其中属于当前闭包的 182 MB），不扣的话一开局就凭空多出几百 MB：

```powershell
$baseline = Get-DirectorySizeBytes $runtime
$baseline += Get-DirectorySizeBytes (Get-NpmCachePath)
```

`Get-NpmCachePath` 返回的是 **`<cache>\_cacache`**，不是整个 cache 根。根目录下的 `_npx`（npx 的独立安装区，实测 1.2 GB）、`_prebuilds`、`_logs` 都和 `npm install` 无关，算进去会让用户在另一个窗口跑 npx 时数字无故上涨。

**但不要再用「体积 ÷ 常数」算百分比。** 同一版本（`0.2.3-alpha.4`）实测：压缩态 tarball 合计 **182 MB**，解压后 runtime **635 MB**，膨胀比 3.5 倍。分母取 700 MB 时下载阶段只能爬到 26%，解压阶段直接撞上 92% 封顶，末尾还会打印 `817 MB / 700 MB`。所以现在只报 `已落盘 X MB`（`Write-VolumeLine`），采样取**单调高水位**——npm 清理临时文件、cache 被回收时数字不往回跳。

真实数字有两个正确来源，将来要加"预计总量"就按这个查：

```powershell
# 解压态：npm 直接公布每个包的展开体积
npm view <pkg>@<ver> dist.unpackedSize
# 压缩态：registry 上没有元数据，只能取 tarball 本身的大小
# （本仓库是拿 node_modules/.package-lock.json 里的 integrity 去 _cacache 找 blob 求和）
npm view <pkg>@<ver> dist.tarball
```

**注意 `dist.unpackedSize` 是展开后的体积，不要拿它当下载量。** 上面那个 635 MB 就是各包 `unpackedSize` 相加的结果，而实际下载只有 182 MB。

### 11b. `\r` 刷新的那一行必须按「显示列数」算宽度

这是 v1.2.4 修掉的一个不容易看出来的坑，改进度行时别再退回去。

原来按 `String.Length` 补空格到 78 列。但控制台里中文和全角标点各占 **2 列**：

```
"  已落盘 182 MB   已用时 03:12   按 C 取消"   .Length = 33，实际占 42 列
补白到 78 个字符后                              .Length = 78，实际占 87 列
```

80 列的窗口里 87 列会折成两行，而 `\r` 只回到**第二行**的行首。于是第一行永久留在屏幕上——按任意键回菜单也擦不掉，看起来像"删除备份"的提示一直挂着。

正确做法（现成的三个函数都在 `dsh-common.ps1`）：

| 函数 | 作用 |
|---|---|
| `Measure-DisplayWidth` | 按 East Asian Width 估算真实列数，中文算 2 |
| `Get-ConsoleDisplayWidth` | 取 `[Console]::WindowWidth`，无控制台时回落 80（直接读会抛"句柄无效"） |
| `Clear-VolumeLine` | 回到行首、铺满空格、再回到行首，把那一行真正擦掉 |

写超宽宁可裁剪：现实现按「完整 → 砍掉按 C 取消 → 砍掉用时 → 硬截断」的顺序降级，任何时候都不许折行。收尾必须调 `Clear-VolumeLine`，且异常路径也要在 `finally` 里调——否则超时、取消时报错信息会和残行叠在一起。

验证这类输出不要用 `Start-Transcript`：它会把行尾空格裁掉，擦除用的全空格段会被读成空串，看起来像没写。改用信息流抓原始字符串：

```powershell
$records = @(& { Write-VolumeLine -Bytes (635*1MB) -Elapsed '05:12' -Hint '按 C 取消' -Width 80 } 6>&1)
$records | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } |
    ForEach-Object { [string]$_.MessageData }
```

### 12. 目录体积要用原生遍历

进度计数器每 2 秒采一次样，4.3 万文件的 runtime 目录实测：

| 方式 | 耗时 |
|---|---|
| `[IO.Directory]::EnumerateFiles` | 25.8 秒 |
| `Get-ChildItem -Recurse` | 6.8 秒 |
| `FindFirstFileEx`（本仓库用的） | 0.7 秒 |

用前两个会自己把自己卡住，还和 npm 抢磁盘 IO，反而拖慢安装。`Add-Type` 冷启动在 5.1 下要 3 秒，所以 `Install-DshVersion` 会在进循环前先热身一次。

实测口径补充（`0.2.3-alpha.4` 全量 runtime，43,313 个文件 / 4,984 个目录）：

| 场景 | 实测 |
|---|---|
| `Add-Type` 冷启动（每进程一次） | 0.6 秒 |
| `FindFirstFileEx` 单次 | 0.55～1.3 秒 |
| `_cacache`（8,075 文件 / 8,353 目录） | 0.7～1.1 秒 |
| **一次采样 = 两处相加** | **1.3～1.4 秒** |

这 1.4 秒是**主线程阻塞**的：扫描期间进度行不刷新、按 `C` 也检测不到。所以采样是每 2 秒一次而不是每秒一次——实测占空比已到 50%，再加密会明显和 npm 抢 IO。绝对值也校验过：`FindFirstFileEx` 与逐文件 `FileInfo.Length` 累加完全一致（665,675,325 字节，两份实现一个字节不差）。

### 12b. 启动时的更新检查不要用 `npm view`

启动路径上每条命令的耗时都会被用户直接感知。实测（本机）：

| 方式 | 耗时 |
|---|---|
| `npm view <pkg> versions --json` | 9.2 秒 |
| `npm view <pkg> dist-tags --json` | 3.5 秒 |
| registry corgi 全文档（378 KB）+ 解析 | 0.9～1.1 秒 |
| **`/-/package/<pkg>/dist-tags`（本仓库用的）** | **0.25～1.5 秒** |

启动检查只要「有没有比现在新的」，所以取 dist-tags 里 semver 最大的那个，**不做 engines 筛选**——真装的时候 `Install-DshVersion` 会再校验一次。而且 corgi 全文档里根本没有 `engines` 字段（只有 `name/version/dependencies/devDependencies/bin/dist`），想筛也筛不了。

别费劲做并发：`HttpClient` 在 5.1 下确实可用，但实测两条请求并发（1.3 秒）和串行（1.2 秒）没差别——瓶颈是 DNS + TLS，不是排队。保持串行，代码简单。

### 12c. `Start-Process -RedirectStandardOutput` 会把日志锁死

这是 v1.3.1 修掉的一个隐蔽 bug，改 `Start-DshWebServer` 时别再退回去。

`Start-Process -RedirectStandardOutput <file>` 用**独占**方式打开日志文件；而同一个脚本要用 `Read-TextShared`（`FileShare.ReadWrite`）去读它、解析 `dsh web: http://…?token=…`。两边一碰，读永远失败。

现象很坑：服务其实起来了、URL 也确实写进了日志，但脚本一直解析不到，白等满 `WaitSeconds` 秒后报「进程仍在运行但未输出 URL」。

正确做法：由 `cmd.exe` 做 `>` 重定向，和 `Invoke-NpmText` 走同一条路。

```powershell
$cmdLine = '/c node ' + $quotedArgs + ' > "' + $stdoutLog + '" 2> "' + $stderrLog + '"'
$p = Start-Process -FilePath 'cmd.exe' -ArgumentList $cmdLine -WorkingDirectory $ws -WindowStyle Hidden -PassThru
```

**副作用必须处理**：这样拿到的 `$p.Id` 是 cmd 的 PID，而登记实例、停止服务、内存统计要的是 node 的。所以 `Start-DshWebServer` 返回额外的 `ServiceId`，从 netstat 反查真正在监听该端口的进程：

```powershell
$map = Get-ListeningMap
$servicePid = [int]$map[$Port]     # 这个才是 node
```

实测（本机）：改成共享读之后，起服务后 **425 ms** 就能读到第一行日志；失败的独占写法会一直读不到。

### 12d. 局域网绑定会顶掉回环

`dsh web --host` 只接受**单个本机网卡的具体地址**，`0.0.0.0` 这类通配会被明确拒绝（见 `--help` 原文：`wildcard addresses are rejected`）。所以局域网支持只能二选一：

```powershell
--host 192.168.1.10   # 局域网可达，但 127.0.0.1 直接 refused（实测）
# 什么都不传          # 只监听回环
```

这是 Windows 绑定语义，不是脚本能绕过的。因此「从哪个地址访问」被设计成**每次启动显式选择**（v1.4.0 起是启动流程里的 `Select-AccessAddress` 提问，`-Lan` / `-LanHost` 供脚本使用），而不是持久化偏好。见下面 12f。

### 12e. 启动流程里不要再插中途提问

`L` 和 `S` 必须都是「按一次 → 启动 → 自动打开浏览器」。v1.3.1 违反过这一条，代价是用户以为 `L` 坏了：

`Select-DshHome` 原来的提问条件是「当前在实例目录 **或** 已有别的实例在跑」。第二项在真实使用中是**恒真**的——3080 上的常驻实例就是用户自己为了用 Web UI 开着的那一个——于是每次 `S` / `L` 都先弹一次 `[S] 共用 / [I] 独立`，必须再按一次 `S` 才继续。用真实控制台驱动菜单复现时看得很清楚：按 `L` 后停在「数据目录 请按键」，再按 `S` 才走到「启动 dsh web」。

现在的规则：

```powershell
# 只有实例目录（dsh-launcher-a … -z）才问
$isInstanceDir = ((Split-Path $script:DshLauncher.Home -Leaf) -match '-[a-z]$')
if (-not $isInstanceDir) { return '' }        # 主目录 → 静默用共用
```

需要指定时由 `-DataDir shared|isolated` 显式给出，非交互场景也不会卡住。**新增任何会打断启动的提问前，先问一句：常驻实例的场景下它会不会每次都弹。**

另外必须同时设置 `DSHW_TRUSTED_HOSTS`，否则页面能打开（HTTP 200）但所有 `/api/*`、`/dsh-whale/*` 一律被拒——

```
[whale-balance] 宿主信任栅栏不可用（connection.requestRejection 缺失）：
已启用插件自带的回环/同源校验… 请用环境变量 DSHW_TRUSTED_HOSTS 声明允许的 Host
```

插件的比对逻辑是（`dsh-whale-widget/lib/index.js`：787）：带了 `:` 的条目比 authority（`host:port`），不带的比 hostname。所以两种形式都要声明。它是子进程继承的环境变量，不需要改 dsh 配置。

验证局域网访问时别漏了 cookie：`/?token=…` 会 `Set-Cookie` 一个 `dsh-auth-<hash>`，**后续请求必须带上它**。只带 `?token=` 调 API 会得到 401，看起来像没修好，其实是测试方法不对。用 `-WebSession` 保留 cookie 才是完整流程：

```powershell
$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
$null = Invoke-WebRequest -Uri "$base/?token=$token" -UseBasicParsing -WebSession $session
Invoke-WebRequest -Uri "$base/manifest.webmanifest" -UseBasicParsing -WebSession $session   # 应为 200
```

### 12f. 两个互斥选项别摆成两个菜单项

v1.3.x 的 `[S]` / `[L]` 是**同一次启动的两个互斥选项**，却占了两行菜单。用户看到两行会默认这是两件不同的事，先花时间决定按哪个；而按 `L` 的人其实只是想说「顺便让手机也能打开」。两者还各自要走完一遍完整的启动流程。

v1.4.0 合并成一次启动：按 `S` 之后问「从哪里访问」，把「仅本机」和各个局域网地址（带网卡名）摆成一个列表。判据是**这两个选项是否真的会导向不同的后续流程**——不会，那它就只是一个参数，应该在流程里问，而不是在菜单上分流。

三个实现细节：

- **回车默认仅本机。** 默认值必须是最安全的那个，也不能「记住上次的选择」——记成默认会让服务长期暴露在局域网上，换个网络就可能是别人的入口。
- **没连网时不问。** 候选只有「仅本机」一个，直接静默用它，别为一件没有选择的事打断用户。
- **`Show-AccessPrompt` 按当前屏重新编号。** `-Lan` 多网卡时会传一个**不含「仅本机」**的子列表进来；若沿用 `Get-AccessChoices` 的原始 `Key`，屏幕上会出现「`[2]` `[3]` 而没有 `[1]`」，按 `1` 还被判无效。

`L` 保留为 `S` 的同义词（等价于不问、直接挑一个局域网地址），只是不再出现在菜单上——肌肉记忆按下去不该得到「无效选项」。

### 13. `([char]'A'..[char]'Z')` 得到的是数字

PowerShell 把 char 区间当 ASCII 码数值区间处理，结果是 `65666...90` 这样的数字串，不是字母。生成字母表必须显式按码点：

```powershell
for ($code = 65; $code -le 90; $code++) { $labels += [string][char]$code }
```

### 14. `Set-StrictMode -Version Latest` 下读未赋值变量会抛错

公共库顶部开了 StrictMode，进度条那些跨函数复用的状态变量必须先在文件顶部初始化：

```powershell
$script:__npmCachePath = ''
$script:__lastBytes = $null
```

### 15. `$Home` 是只读自动变量，不能当参数名

```powershell
# XX 绑定 -Home 会报 Cannot overwrite variable Home
param([string]$Home)
```

变量名不区分大小写，`$Home` 与 `$HOME` 是同一个。参数名改用 `$LauncherHome`。

### 16. 迁移后不能靠重启新进程「接续」

v1.1.0 的做法是搬完文件后起一个新的 `cmd` 进程然后原进程退出，用户看到的是窗口一闪或者原窗口报错中断。

正确做法是**在同一个进程里重新 dot-source 新位置的公共库**：

```powershell
. (Join-Path $target 'dsh-common.ps1')
```

已实测：dot-source 时 `$PSScriptRoot` 指向被加载脚本自身的位置，所以 `$script:DshLauncher` 里所有按 `$PSScriptRoot` 算出来的路径会全部重新指向新目录，当前进程直接接着往下跑即可。

### 17. 删源目录前必须先挪开工作目录

用户双击 `.cmd` 时，当前工作目录就是脚本所在目录。Windows 不允许删除正被当作工作目录的文件夹：

```
Cannot remove the item ... because it is in use
```

所以清理源目录前先 `Set-Location $target`。

### 18. 判断进程存活不要用 `Get-Process -Id`

实测在受限环境里，一个明明在监听端口的进程，`Get-Process -Id` 会返回空，`Process.HasExited` 也会报 `True`。拿它判生死会把活着的实例误删或误判。

可靠的做法是看 `netstat` 里这个 PID 还在不在监听：

```powershell
$map = Get-ListeningMap
$stillThere = @($map.Values | Where-Object { $_ -eq $ProcessId }).Count -gt 0
```

### 19. 实例归属要有不依赖系统接口的兜底

判断「这个 PID 是不是我们的 DSH」最准的是命令行，但命令行依赖 CIM。CIM 不可用时只剩可执行文件路径，无法区分。

所以启动成功后写一份实例登记表（`~/.dsh/launcher-instances.json`），记 PID、端口、目录。停止时两条路任一成立即可：命令行匹配，或登记表里有这个 PID。

登记表的清理要保守：只有「端口被别的 PID 占着」才能确定实例不在了，其余情况宁可多留一条。

### 20. `[Parameter(Mandatory)]` 会拒绝空集合

```powershell
# XX 停掉最后一个实例时抛「无法将自变量绑定到参数 'Entries'，因为它是空集合」
function Save-Registry {
    param([Parameter(Mandatory)][array]$Entries)
}
```

Mandatory 对集合类型要求**非空**。而「删掉最后一条」传进去的正好是空数组，属于合法输入。

集合参数不要加 Mandatory，用默认值声明：

```powershell
param([array]$Entries = @())
```

同理，辅助性质的操作（写登记表、清缓存）要 `try { } catch { }` 包住，别让它们的失败盖掉已经成功的主操作。

### 21. 快捷方式不能只在首次运行时建

早期版本用 `state.json` 里的 `shortcutCreated` 标记判断「用户是不是主动删的」，删过一次就再也不补。用户的实际期望是「桌面上一直有」。

现在 `Ensure-DesktopShortcut` 每次启动都调用，三个分支：

- 不存在 → 创建
- 存在但指向不对（目录被搬过）→ 修正
- 存在且正确 → 什么都不做

**多开要注意命名冲突**：`dsh-launcher-a` 和 `dsh-launcher` 如果都用「DSH 工具箱.lnk」，后启动的会覆盖前一个。所以实例目录的快捷方式名带后缀，见 `Get-DesktopShortcutName`。

调用点有两处：菜单路径（安装之前就建，不该等 600 MB 下完）和 `-Action` 路径（迁移之后建，这样指向的是新位置）。

### 22. 更新必须先留后路

`npm install --prefix runtime` 是**原地覆盖** `node_modules`。下载到一半断网、磁盘满、用户按 `C` 取消，都会留下一个装了一半的目录——而此时旧版本已经被破坏，用户既没有新版本也没有旧版本，连 `dsh` 都起不来。

`Install-DshVersion` 的做法：

```powershell
Move-Item $nodeModules $backupDir   # 同盘改名，瞬间完成，不占额外空间
# ... npm install ...
# 成功 → 删除 backupDir；失败 → 改回来
```

改名失败（文件被占用，比如还有实例在跑）时不阻断更新，但要明确告诉用户「失败后无法自动回滚」，而不是假装有保护。

### 23. `state.json` 要在校验之后写

原来先写 state 再跑 `dsh --version` 校验。校验失败时 state 里已经是新版本号，但实际装的东西是坏的，下次启动会按错误记录去跑。

顺序必须是：安装 → 校验 → 写 state。

### 24. 版本列表的取消键不能和标号撞车

标号用 `1-9` + `A-Z`，取消键原本也是 `Q`——`Q` 正好是第 26 个标号，用户想取消反而选中了版本。取消键改用 `0`，并在列表里单独显示一行。

同理，任何「单键选择 + 单键取消」的界面都要检查这个冲突。

### 25. 「从哪里访问」是一次启动的选择，不是一个菜单项

v1.3.x 把启动拆成菜单上的 `[S]` 和 `[L]` 两个键。它们是**同一次启动的两个互斥选项**，摆成两行会让用户以为这是两件不同的事，还得先想清楚再按——真实使用里按 `L` 的人往往只是想「顺便能用手机打开」。

v1.4.0 把它并进启动流程：按一次 `S`，`Select-AccessAddress` 列出「仅本机」和各个局域网地址（带网卡名），单键选。三个细节：

- **回车默认仅本机。** 默认值必须是最安全的那个，不能因为「上次选了局域网」就记住——记成默认会让服务长期暴露在局域网上。
- **没连网时不问。** 候选只有一个，直接仅本机，不要为一件没有选择的事打断用户。
- **`Show-AccessPrompt` 按当前屏重新编号。** `-Lan` 多网卡时会传一个**不含「仅本机」**的子列表进来，若沿用 `Get-AccessChoices` 的原始 Key，屏幕上会出现「[2] [3] 而没有 [1]」，按 1 还被判无效。

`L` 键保留为 `S` 的同义词（等价于不问、直接用局域网地址），只是不再出现在菜单上——肌肉记忆按下去不该得到「无效选项」。

### 26. 回退历史只在 `Save-DshState` 里维护

版本历史（`state.json` 的 `history`）是回退功能的唯一数据来源。规则集中在一个地方：

```powershell
$newHistory = @()
if ($previous -and $previous -ne $Version) { $newHistory += $previous }   # 刚被换下的排最前
foreach ($entry in $history) { ... 去重、跳过 $Version ... }
```

要点：

- **必须用 state 里记的版本，不能用磁盘上的版本。** `Save-DshState` 是在安装**之后**调用的，那时磁盘早已经是新版本了，拿它当「上一个」等于没记。
- **回退要能把被换下的版本换回来。** 从 `0.3.0` 退到 `0.2.9` 后，`0.3.0` 会进历史；再退一次就回到 `0.3.0`。这条是靠「先 push previous、再剔除新版本」自然成立的。
- **`history` 必须序列化成数组。** 只有一个元素时 `ConvertTo-Json` 会退化成字符串，读回来 `.Count` 在 StrictMode 下直接抛错。写入时显式 `@($newHistory)`。
- **`-Rollback` / `-Version` 不受「默认不降级」拦截。** 那两个参数本身就是明确要求换到别的版本；`-Force` 只用于 `U` 列表里手动挑旧版本。
- 读侧（`Get-DshVersionHistory`）还要再过滤一次：跳过等于当前版本的、跳过解析不出 semver 的、去重。用户可能手改 `state.json`。

## 自更新是怎么工作的

拆成两段：

- `Invoke-LauncherUpdate` —— 走网络，查 GitHub release、下载 `*-src.zip`
- `Invoke-LauncherApplyPackage` —— 解压、校验、备份、覆盖、回滚

拆开是为了能用本地 zip 单独测后半段，不必依赖网络和真实 release。

**为什么可以更新正在运行的脚本：** PowerShell 启动时把整个 `.ps1` 读进内存再执行，运行期间改文件不影响正在跑的这一份。

**包结构约定：** 顶层是 `<仓库名>-<版本>\`，和 GitHub 自动生成的 archive 一致。解压逻辑会剥掉这一层，所以两种来源走同一套代码。

**资产命名：** `*-src.zip`。自更新按这个模式匹配。

## 首次运行会搬家

脚本不在 `文档\dsh-launcher` 时，`Move-LauncherToRecommendedHome` 会把它搬过去，然后 `Invoke-LauncherRelocate` 用目标位置的 `.cmd` 重启一份新进程，原进程退出。

**为什么不就地改路径继续跑：** `$script:DshLauncher` 全是按 `$PSScriptRoot` 算出来的，就地改它等于让同一个进程里两套路径并存，之后每处都要判断该用哪套。重启一份最省事。

**只搬受管脚本**（`$LauncherManagedFiles`），绝不碰 `runtime\`、`logs\`、`workspace\`、`state.json`——那是用户数据和几百 MB 的运行时。

**目标已存在时按版本号决策**：目标不比当前旧就直接用目标（不用旧脚本盖掉新脚本），只有目标更旧才覆盖脚本。`runtime` 与 `state.json` 两种情况都保留。

**删源目录**是用户明确选择的行为，前提是目标目录四个关键文件（`dsh-common.ps1`、`dsh-launcher.ps1`、`dsh-launcher.cmd`、`start-dsh.ps1`）都在。缺任何一个都保留源目录。

开发调试时用 `-NoRelocate` 跳过整段逻辑。

## 多开是怎么实现的

**目录家族。** 一个「推荐位置」其实是一个家族：`dsh-launcher`、`dsh-launcher-a` … `dsh-launcher-z`。`Test-LauncherAtRecommendedHome` 认整个家族，所以 `-a` 目录不会被当成「需要迁移」再搬一次。

**端口。** 启动时 `Test-PortFree` 判断，被占就 `Find-FreePort` 往后找。不再杀已有实例——这正是多开的前提。

**实例识别。** 三层依据，从准到宽：

1. 实例登记表（`~/.dsh/launcher-instances.json`）——自己写的，不依赖任何系统接口
2. 进程命令行匹配 `dsh` + `web|bin.js`——需要 CIM
3. `netstat` 的端口→PID 映射——用来确认存活，不判断归属

**停止。** 只认 PID。`stop-dsh.ps1` 在只有一个实例时直接停，多个时列出让用户单键选。

**数据目录。** `Get-DshHomeChoices` 提供共用 `~/.dsh` 和实例独立两种，`Select-DshHome` 只在多开场景（已有别的实例，或当前目录是 `-x` 实例目录）才询问，单实例保持静默。`Start-DshWebServer` 通过临时设置 `$env:DSH_HOME` 再还原的方式把值传给子进程。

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
