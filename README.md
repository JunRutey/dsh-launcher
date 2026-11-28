# DSH 工具箱

双击打开一个菜单，就能启动 DeepSeek Harness 的 Web 界面，并在浏览器里打开。

不需要装 Node 之外的任何东西，不需要管理员权限，不会污染系统目录。所有文件都在你自己选的一个文件夹里，删文件夹就等于卸载。

## 怎么开始

**你需要：** Windows 10/11 + 能上网。

**1. 下载并解压**

从 [Releases](../../releases/latest) 下载 `dsh-launcher-<版本>-src.zip`，解压到：

```
文档\dsh-launcher
```

> **建议就放这个位置。** 其他地方也能用，但下文说的路径都要跟着改。
>
> 不要放在 `C:\Program Files`（没写权限），也不要放在 OneDrive / 坚果云等同步目录里（几万个文件会被同步盘拖死）。

**2. 解除下载锁定（重要）**

Windows 会给从网上下载的 zip 打标记，解压出来的脚本第一次运行可能被 SmartScreen 拦住。两个办法任选：

- 解压**之前**：右键 zip → 属性 → 勾选「解除锁定」→ 确定
- 或者直接双击运行，脚本会自己尝试解锁（多数情况有效）

**3. 双击 `dsh-launcher.cmd`**

第一次运行会自动完成三件事：

1. 检查 Node.js，没有就用 winget 装（会弹一次管理员授权）
2. 从 npm 下载 DSH 本体
3. 在桌面创建快捷方式

看到这个菜单就成功了：

```
  ┌────────────────────────────────────────────────┐
  │            DSH 工具箱                          │
  └────────────────────────────────────────────────┘

    版本  0.2.3-alpha.3
    服务  未运行

  ─────────────────────────────────────────────────

    [S]  启动 DSH（自动打开浏览器）
    [T]  查看当前状态
    [U]  更新 DSH（从 npm）
    [P]  停止 DSH

    [C]  更新启动器自身
    [Q]  退出

    按字母键直接选择，无需回车
```

按 `S` 就会启动服务并自动打开浏览器。

> 第一次下载 DSH 大约 **600 MB**，视网速需要 **5～15 分钟**。中途窗口里会显示已用时，不要关掉。

## 菜单说明

| 键 | 作用 |
|---|---|
| `S` | 启动服务，自动打开带 token 的浏览器页面 |
| `T` | 查看版本、服务状态、内存、运行时长、插件数量 |
| `U` | 把 DSH 更新到 npm 上的最新发行版 |
| `P` | 停止服务 |
| `C` | 更新启动器脚本自身 |
| `Q` | 退出 |

一次操作结束后按任意键回到菜单，可以连着做几件事。

## 东西都放在哪

**程序**在这个文件夹里，随文件夹走：

| 内容 | 路径 |
|---|---|
| DSH 本体 | `文档\dsh-launcher\runtime\` |
| 版本记录 | `文档\dsh-launcher\state.json` |
| 启动日志 | `文档\dsh-launcher\logs\` |
| 默认工作区 | `文档\dsh-launcher\workspace\` |
| 更新备份 | `文档\dsh-launcher\backup\` |

`runtime\` 装完约 **620 MB**。

**你的数据不在这个文件夹里。** 会话、账号、插件配置都在：

```
C:\Users\<你的用户名>\.dsh\
```

这是 DSH 自己的规则（优先级：显式配置 → `$DSH_HOME` 环境变量 → `~/.dsh`），启动器不改它。所以换文件夹、更新版本，你的会话和配置都还在。

反过来，想彻底重来才需要删 `~\.dsh`。

## 更新

两件事分开更新，菜单里也分开：

- **`[U]` 更新 DSH 本体** —— 从 npm 拉最新发行版。每周都有新版本，用这个。
- **`[C]` 更新启动器** —— 从 GitHub 拉新的脚本。偶尔才有更新。

**更新不会动你的配置。** 你的 `.dsh` 目录不受影响。

如果 `[C]` 更新出问题，脚本会自动从 `backup\<旧版本>\` 回滚。也可以手动把那个目录里的文件拷回来。

## 命令行用法

不想用菜单的话：

```powershell
.\dsh-launcher.ps1 -Action start        # 启动
.\dsh-launcher.ps1 -Action status       # 状态
.\dsh-launcher.ps1 -Action update       # 更新 DSH
.\dsh-launcher.ps1 -Action stop         # 停止
```

直接调各个脚本也能带完整参数：

```powershell
.\start-dsh.ps1                  # 启动 + 开浏览器
.\start-dsh.ps1 -NoBrowser       # 只启动，打印地址
.\start-dsh.ps1 -Port 3081       # 换端口
.\start-dsh.ps1 -Install         # 重装当前版本（修复用）
.\status-dsh.ps1                 # 查看状态
.\update-dsh.ps1 -Check          # 只检查有没有新版本
.\update-dsh.ps1 -Channel latest # 按 npm dist-tag 选渠道
.\update-dsh.ps1 -Restart        # 更新后自动重启
.\stop-dsh.ps1                   # 停止
```

## 常见问题

**双击没反应，或者一闪就没了**

用 PowerShell 手动跑一次，就能看到错误：

```powershell
cd $HOME\Documents\dsh-launcher
.\dsh-launcher.ps1
```

**提示「无法加载文件，因为在此系统上禁止运行脚本」**

`.cmd` 入口已经带了 `-ExecutionPolicy Bypass`，正常不会遇到。如果你是直接右键运行 `.ps1`，改用 `.cmd` 就好。

**提示找不到 node**

Node 刚装上时，当前窗口的环境变量还是旧的。关掉窗口重新双击一次。

**端口 3080 被占用**

脚本只会停止确实是 DSH 的进程。如果是别的程序占着，会报错并建议换端口：

```powershell
.\start-dsh.ps1 -Port 3081
```

**怎么彻底卸载**

1. 菜单里按 `P` 停止服务
2. 删掉 `文档\dsh-launcher` 整个文件夹
3. 如果要连数据一起删，再删 `C:\Users\<你>\.dsh`

桌面快捷方式也一并删掉。

## 技术说明

想改代码或自己发版，看 [CONTRIBUTING.md](CONTRIBUTING.md)。

几个已经踩过的坑，改代码前值得知道：

- **所有 `.ps1` 必须带 UTF-8 BOM。** Windows PowerShell 5.1 在没有 BOM 时按系统 ANSI 代码页读取，中文会全部乱码并导致解析失败。`build-release.ps1` 会在打包时检查并补齐。
- **所有 `.cmd` 必须纯 ASCII。** `cmd.exe` 用 OEM 代码页解析批处理，中文注释会报 `'xx' 不是内部或外部命令`。
- **不能用 `Process.BeginOutputReadLine()`。** 在 5.1 下回调跑在独立 runspace，脚本块访问外部变量会让进程静默退出。npm 调用改为由 `cmd.exe` 重定向到文件，再增量读取。
- **不能写 `& $script @arrayOfStrings`。** 数组 splatting 会把每个元素当位置参数，`-NoBrowser` 会撞到 `[int]$Port` 上。用 `ConvertTo-SplatArguments` 转成 hashtable。
- **桌面路径用 `[Environment]::GetFolderPath('Desktop')`。** 桌面被 OneDrive 接管时，`$env:USERPROFILE\Desktop` 指向的地方用户根本看不到。
- **不能用 `$Host.UI.RawUI.ReadKey` 前不判断输入重定向。** stdin 被重定向时它不抛异常也不返回，会永久挂起，`catch` 兜不住。先用 `[Console]::IsInputRedirected` 判断。

## 许可

MIT。见 [LICENSE](LICENSE)。

DSH 本体不在这个仓库里，首次运行时从 npm 下载，遵循它自己的 MIT 许可。

本项目与 DeepSeek 官方无隶属关系。
