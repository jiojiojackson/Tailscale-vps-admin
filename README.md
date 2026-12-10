# VPS 批量升级助手 (VPS Updater)

基于本机 **Ansible** 与 **Tailscale / SSH** 的原生 macOS 云主机综合管理与批量升级工具。支持并发升级多台 Ubuntu / Debian 云主机，以及一键打开 macOS 自带终端 SSH 和 Windows App RDP 远程桌面：

```bash
sudo apt update && sudo apt upgrade -y
```

---

## 一、直接运行 macOS 可执行程序

构建产物位于当前目录：

- **`VPS Updater.app`**（在 Finder 中显示为 **VPS 升级助手**）

直接双击打开，或将其拖入 `/Applications`（应用程序）文件夹即可独立使用（内置了完整 Ansible Playbook 与实时事件流插件，移动位置不影响运行）。

### 核心功能
1. **添加与配置云主机（3 种方式）**
   - **单台添加**：支持配置主机 IP / Tailscale 主机名、SSH 认证方式（默认免密密钥 / 指定私钥文件 / SSH 密码）、可选 Sudo 密码，以及可选 **RDP 远程桌面配置**（留空 RDP 地址时默认沿用主机 IP）。
   - **批量导入**：每行粘贴一个 IP、`备注 IP` 或 `ubuntu@ip:port`，并支持可选 `rdp=ubuntu` / `rdp=Administrator@100.x.y.z:3389`。
   - **Tailscale 自动发现**：一键读取本机 Tailscale 组网中的在线 Linux 节点并勾选导入。
2. **一键连接 SSH 与 RDP**
   - **SSH**：每张主机卡片右侧配备蓝色 **`SSH`** 按钮，点击直接弹出连接好的 macOS 自带 **Terminal.app**（自动处理自定义私钥 `-i` 或 `sshpass` 密码登录）。
   - **RDP（可选）**：启用 RDP 配置的主机卡片右侧会出现紫色 **`RDP`** 按钮，点击直接打开 **Windows App** 连接目标桌面；若填写了 RDP 密码，首次通过系统辅助功能授权后会自动填入密码并提交登录。
   - **实时 Tailscale 活跃连接与路径指示**：自动实时监测本机到各个 Tailscale 主机的活跃 SSH / RDP 连接，当检测到活跃会话时会在对应主机卡片上以**绿色胶囊**高亮显示（如 `SSH 活跃 · 直连`、`RDP 活跃 · Tailscale 中转`、`SSH + RDP 活跃 · 直连`）。
3. **连接测试与 3 层待重启检测 (`测试连接`)**
   - 一键并发检测所有勾选主机的 SSH 登录、`sudo` 权限，识别系统与内核版本，并通过 `/run/reboot-required`、`needrestart` 和 `/boot/vmlinuz-*` 版本对比 3 层机制精确检测是否需要重启。
4. **一键批量升级 (`一键升级`)**
   - 多主机并发（`strategy: free`）执行 5 步透明升级流程，右侧终端面板实时滚动输出进度；勾选顶部 **「清理无用依赖」** 可在升级时同步清理旧内核与无用依赖包 (`autoremove` + `autoclean`)。
5. **一键重启建议重启主机 (`一键重启`)**
   - 升级或测试连接后，顶部橙色按钮 **「一键重启 (N 台)」** 自动点亮；点击并确认后通过 Ansible 原生 `reboot` 模块并发下发重启、自动等待主机重新上线并核验最新内核版本。
6. **运行环境与缺失依赖自动安装 (`环境依赖`)**
   - 点击顶部状态胶囊可随时检测 `Homebrew`、`Ansible`、`Tailscale`、`sshpass` 与 `Windows App`；缺失项支持通过 Homebrew 一键自动安装。

---

## 二、命令行直接使用 Ansible（可选）

项目中同时保留了标准 Ansible 目录 `ansible/`，你在图形界面中添加的主机会自动同步到 `ansible/inventory.ini`（及 `~/Library/Application Support/VPSUpdater/inventory.ini`）。

你也可以随时在终端手动执行：

```bash
cd ansible

# 测试连通性
ansible-playbook -i inventory.ini ping.yml

# 批量升级所有云主机
ansible-playbook -i inventory.ini upgrade.yml
```

---

## 三、重新编译 macOS 程序

如果你修改了 `macos-app/` 或 `ansible/` 下的源码，运行以下命令即可重新打包生成 `VPS Updater.app`：

```bash
./build.sh
```
