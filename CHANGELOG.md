# 更新记录

版本号规则：[语义化版本](https://semver.org/lang/zh-CN/)。启动器版本和 DSH 版本**互相独立**——启动器用 `1.0.0`，DSH 用 npm 上的版本号（如 `0.2.3-alpha.3`）。

## v1.0.0

首个公开版本。

### 功能

- **双击即用**：`dsh-launcher.cmd` 打开菜单，单键选择，无需回车
- **首次运行零配置**：自动检测 Node.js（缺失则用 winget 装）与 DSH（缺失则从 npm 装最新兼容版）
- **桌面快捷方式**：首次运行自动创建，兼容 OneDrive 重定向；用户主动删掉后不再强塞
- **解除下载锁定**：自动清除 zip 解压带来的 MOTW 标记，避免 SmartScreen 拦截
- **双通道更新**：`[U]` 更新 DSH 本体（npm），`[C]` 更新启动器（GitHub），互不干扰
- **自更新带回滚**：覆盖前全量备份到 `backup\<旧版本>\`，失败自动还原

### 安全与健壮性

- 端口占用区分归属，只终止确实是 DSH 的进程，绝不误杀
- 更新前校验 `engines.node`，不满足直接拒绝并给出升级命令，而不是让 DSH 启动中途报错
- 更新包结构校验，坏包直接拒绝且不改动任何文件
- Token 每次启动重新生成，脚本解析启动输出而非写死地址

### 兼容性

- Windows 10 / 11，x64
- Windows PowerShell 5.1 与 PowerShell 7 双版本验证通过
- 不写 `Program Files`，不改系统环境变量，不需要管理员权限（除 Node 安装那一步的 UAC）

### 已知限制

- **仅支持 Windows**。脚本依赖 `winget`、`WMI`、`WScript.Shell` 等 Windows 专有组件
- **仅测试 x64**。上游对 ARM64 的预编译支持不完整，ARM64 设备未经验证
- **首次安装约 600 MB / 5～15 分钟**，取决于网速
- **npm 缓存另占空间**：在 `%LOCALAPPDATA%\npm-cache`，可用 `npm cache clean --force` 清理
