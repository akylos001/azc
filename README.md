# AZC — AZRNOS Compositor

AZC 是 AZRNOS 原生 Wayland 合成器，使用 Zig 编写，窗口管理参考 Niri 的滚动平铺（scrolling tiling）理念。
AZC 与 AZS（桌面 Shell）、AZG（登录界面）是三个独立、自包含的仓库，彼此只通过标准 Wayland / greetd 接口协作。

- 规范：AZRNOS 桌面系统开发规范 V1.1
- 语言/工具链：Zig 0.17.1
- 版本：0.1.1

## 功能概览

| 模块 | 内容 |
|---|---|
| Wayland 服务端 | `libwayland-server`；`wl_compositor`、`wl_surface`、`wl_region`、`wl_shm`、`wl_seat`（pointer/keyboard）、`wl_output`、`wl_data_device_manager`（剪贴板）、`xdg_wm_base`（xdg_surface / xdg_toplevel / xdg_popup / xdg_positioner）、`zwlr_layer_shell_v1` |
| 窗口管理 | 滚动平铺列布局、焦点移动、移动、列宽调整、全屏、浮动切换、工作区切换、跨工作区移动、多显示器独立工作区 |
| 后端 | `headless`（测试/CI，无需 TTY/GPU）；`drm`（libseat + libdrm KMS + GBM + EGL/GLESv2 + libinput + libxkbcommon，EGL 不可用时回退 pixman + dumb buffer） |
| 渲染 | pixman 软件合成（headless / 回退）、GLES2 纹理合成（DRM）、damage tracking |
| 配置 | `~/.config/azc/config`，简单 `key = value` 格式 |

## 命令行

```text
azc [options]
  --session            普通桌面会话模式（承载 AZS）[默认]
  --greeter            登录模式（承载 AZG；PAM 认证由 greetd 负责，AZC 不接触 PAM）
  --headless           使用 headless 后端（不接管 TTY/GPU，用于测试）
  --config, -c <path>  配置文件（默认 $XDG_CONFIG_HOME/azc/config 或 ~/.config/azc/config）
  --socket <name>      Wayland socket 名称（默认自动分配 wayland-N）
  --exec, -e <cmd>     通过 /bin/sh -c 启动客户端，并为其设置 WAYLAND_DISPLAY
  --exit-after-ms <n>  n 毫秒后干净退出（测试用）
  --debug              详细日志
  --version, -v        显示版本
  --help, -h           显示帮助
```

退出：`Super+Shift+E`、`SIGTERM` 或 `SIGINT`。

## 在 Arch Linux 上构建与测试

### 1. 安装依赖

```bash
sudo pacman -S --needed zig wayland wayland-protocols libdrm mesa libinput libxkbcommon seatd pixman pkgconf git
```

需要 Zig 0.17.1（`zig version`）。构建时由 `build.zig` 调用 `wayland-scanner`，协议 XML 已随仓库提供在 `protocols/`，**无需联网**。

### 2. 构建

```bash
cd azc
zig build -Doptimize=ReleaseSafe
./zig-out/bin/azc --version
./zig-out/bin/azc --help
```

### 3. 运行测试

```bash
zig build test --summary all
zig fmt --check src build.zig tests
```

包含单元测试（滚动平铺布局、工作区、配置解析、键位映射、软件渲染、damage tracking、CLI）以及端到端协议集成测试：
集成测试会启动 `azc --headless`，用真实的 `libwayland-client` 连接，绑定
`wl_compositor`、`wl_shm`、`wl_seat`、`wl_output`、`wl_data_device_manager`、`xdg_wm_base`、`zwlr_layer_shell_v1`，
创建 xdg_toplevel 与 layer surface 并提交 shm buffer，最后验证 SIGTERM 干净退出；另有畸形客户端请求不会导致崩溃的测试。

### 4. headless 模式（推荐先这样验证，不会接管 TTY）

```bash
# 启动 AZC，并在其中运行一个客户端（例如 weston-terminal / AZS）
./zig-out/bin/azc --headless --socket azc-0 --exec weston-terminal

# 另一个终端里也可以手动连接：
WAYLAND_DISPLAY=azc-0 weston-info

# 验证 AZS / AZG（构建好之后）：
./zig-out/bin/azc --headless --session --socket azc-0 --exec /path/to/azs
./zig-out/bin/azc --headless --greeter --socket azc-0 --exec /path/to/azg

# 结束：
kill <azc-pid>      # 或 Ctrl+C
```

### 5. 真实 DRM/KMS 会话（在 TTY 上运行）

```bash
# 需要在已登录的 seat 会话中运行（systemd-logind），或 seatd 服务已启动且用户在 seat 组。
# 从 TTY（非图形会话内）执行：
./zig-out/bin/azc --session --exec azs

# 登录模式（通常由 greetd 启动）：
./zig-out/bin/azc --greeter --exec azg
```

greetd 配置示例（`/etc/greetd/config.toml`）：

```toml
[default_session]
command = "azc --greeter --exec azg"
user = "greeter"
```

如果没有可用的 seat / DRM 设备，AZC 会输出明确的诊断信息并以非零状态退出，不会崩溃。

## 配置示例

`~/.config/azc/config`：

```ini
# AZC 配置
[layout]
gaps = 8
border_width = 2
default_column_width = 0.5
workspace_count = 6

[output]
headless_width = 1920
headless_height = 1080
background = "#1e1e2e"

[input]
keyboard_layout = us

[session]
session_exec = azs

[binds]
"Super+Return" = "spawn foot"
Super+Q = close
Super+H = focus_left
Super+L = focus_right
Super+Shift+E = quit
```

## 默认快捷键

| 快捷键 | 动作 |
|---|---|
| Super+Return | 启动终端（foot） |
| Super+Q | 关闭焦点窗口 |
| Super+H/L 或 Super+←/→ | 左/右列焦点 |
| Super+K/J 或 Super+↑/↓ | 列内上/下焦点 |
| Super+Shift+H/L | 左/右移动列（列内多窗口时拆出新列） |
| Super+Shift+K/J | 列内上/下移动窗口 |
| Super+R / Super+Shift+R | 增大 / 减小列宽 |
| Super+F | 全屏切换 |
| Super+V | 浮动切换 |
| Super+1..9 / Super+Shift+1..9 | 切换工作区 / 移动窗口到工作区 |
| Super+Tab / Super+Shift+Tab | 下一个 / 上一个工作区 |
| Super+O | 焦点切换到下一个显示器 |
| Super+Shift+E | 退出 AZC |

## 目录结构

```text
azc/
├── README.md  CHANGELOG.md
├── build.zig  build.zig.zon
├── protocols/            # xdg-shell.xml, wlr-layer-shell-unstable-v1.xml（离线构建）
├── docs/                 # ARCHITECTURE.md, PROTOCOLS.md, TESTING.md
├── src/
│   ├── main.zig
│   ├── core/             # CLI、日志
│   ├── wayland/          # Wayland 服务端与协议实现
│   ├── backend/          # headless、DRM/KMS + libseat
│   ├── renderer/         # pixman 软件合成、EGL/GLESv2、damage tracking
│   ├── input/            # libinput、libxkbcommon 键位映射与快捷键
│   ├── output/           # 显示器描述
│   ├── window/           # 窗口模型、滚动平铺布局
│   ├── workspace/        # 工作区与窗口管理器
│   ├── config/           # 配置解析
│   └── session/          # --session / --greeter 模式
├── tests/
│   ├── unit/
│   ├── protocol/
│   └── integration/
└── packaging/arch/PKGBUILD
```

## 当前限制（0.1.1）

- 客户端 buffer 目前支持 `wl_shm`（ARGB8888 / XRGB8888）；`linux-dmabuf` 尚未实现。
- 第二阶段协议（`ext-workspace-v1`、`ext-foreign-toplevel-list-v1`、`fractional-scale-v1`、`viewporter`、`ext-session-lock-v1`、输入法协议等）尚未实现。
- DRM 后端已链接真实系统库并可编译，但本次构建环境没有 GPU/`/dev/dri`，尚未在真实硬件上验证。
- 拖拽（drag and drop）请求会被接受但尚未处理；剪贴板 selection 已实现基本转发。
