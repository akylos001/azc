# Changelog

## 0.2.4 — 2026-12-27

- 修复多应用压力测试中 `azc` 在 `wl_callback_send_done` 崩溃（`General protection exception`，SIGABRT）的问题：同一 `wl_surface` 在一帧内累积两个及以上 `wl_surface.frame` 回调时，`sendFrameCallbacks` 在遍历 `s.callbacks` 的同时调用 `wl_resource_destroy`，其析构函数 `callbackDestroyed` 会从列表中 `orderedRemove` 该项，Zig 0.17 会把空出的槽位填成 `undefined`（0xAA…），下一次迭代便把这个悬空指针传给了 `wl_callback_send_done`。现在发送前先把待发送列表整体摘出，再逐个发送 `done` 并销毁；客户端提前断开或销毁 surface 的路径保持安全。
- 新增集成测试：多个待发送 frame 回调、回调未触发前销毁 surface、客户端带着待发送回调断开连接。

## 0.2.3 — 2026-12-27

- 新增 DRM DPMS 显示电源控制：通过 connector 的 `DPMS` 属性切换 `DRM_MODE_DPMS_OFF` / `DRM_MODE_DPMS_ON`；熄屏期间不提交 `drmModePageFlip`（避免 amdgpu 在 DPMS OFF 时卡住或报错），事件循环继续处理 libinput、Wayland 客户端与定时器，并向客户端发送 frame callback；唤醒时重新 modeset 并立即重绘，清除遗留的 pending flip。
- 内置空闲熄屏：默认 600 秒（10 分钟）无键鼠输入后关闭显示器；可用配置 `display_sleep_secs`（别名 `display_sleep`、`dpms_timeout_secs`）或命令行 `--display-sleep <秒>` 修改，`0` 表示禁用。任意输入立即唤醒，唤醒用的那次按键/点击及其释放不会传给应用；Ctrl+Alt+F1..F12 与 Ctrl+Alt+Backspace 仍有效。
- 新增 `ext_idle_notifier_v1` v2（`get_idle_notification`、`get_input_idle_notification`，`idled`/`resumed`）。
- 新增 `zwlr_output_power_manager_v1` / `zwlr_output_power_v1`：客户端可开关显示器电源，电源状态变化（包括内置熄屏与输入唤醒）会通知所有绑定的客户端。
- 新增 `zwp_idle_inhibit_manager_v1`：存在 idle inhibitor 时暂停内置熄屏与普通 idle 通知。
- headless 后端记录模拟的显示电源状态，便于测试。

## 0.2.2 — 2026-12-26

- 依赖审计：确认纯现代原生 Wayland + DRM/KMS + DMA-BUF 技术栈，无 X11/XWayland 或旧协议依赖。
- 同步更新 `--greeter` 说明、文档与 Arch `PKGBUILD` 以配合自研登录守护进程 `azgd`（移除对 `greetd` 的引用）。

## [0.2.1] - 2026-12-26

### Fixed
- 修复 4K/HiDPI 显示器（≥2560×1440，如 3840×2160）上应用显示分辨率低、界面模糊或尺寸异常的问题：
  - DRM 输出自动为 ≥2560×1440 面板上报 `wl_output.scale = 2`（4K 逻辑坐标 1920×1080，物理帧缓冲 3840×2160），并修正 `wl_output.done` 事件发送顺序（在 `name`/`description` 之后发送）。
  - 实现 `wl_surface.set_buffer_scale` 与 `wl_surface.enter(wl_output)`，使 Kitty、GTK、Qt、Electron、Firefox 与 AZS 等 Wayland 客户端按原生 4K 像素提交缓冲区，由 GLES2 渲染器 1:1 物理像素合成，不再模糊拉伸；光标也按输出缩放比例绘制。
  - 浮动窗口按自身逻辑缓冲区尺寸绘制，避免被强行拉伸变形。
- 增强 `--session` 模式子进程监控：`/tmp/azc.log` 详细记录子进程退出码与终止信号；若桌面 Shell（`azs`）意外退出，自动按指数退避（500ms～8s，最多 5 次）重启，避免桌面只剩空白背景。
- 版本号更新为 0.2.1。

## 0.2.0 — 2026-12-26

- `--session` 模式导出标准 Wayland 会话环境变量：`XDG_SESSION_TYPE=wayland`、`XDG_CURRENT_DESKTOP=AZRNOS`、`XDG_SESSION_DESKTOP=AZRNOS`、`ELECTRON_OZONE_PLATFORM_HINT=auto`、`QT_QPA_PLATFORM=wayland`、`GDK_BACKEND=wayland`、`SDL_VIDEODRIVER=wayland`、`MOZ_ENABLE_WAYLAND=1`；未设置 `DBUS_SESSION_BUS_ADDRESS` 且 `$XDG_RUNTIME_DIR/bus` 存在时自动设置。
- 新增 `wl_subcompositor` / `wl_subsurface`：记录父子关系与位置，支持同步/非同步提交与 place_above/place_below，软件与 GL 渲染都会绘制子表面。
- 新增 `zxdg_decoration_manager_v1`，统一回复 server-side 装饰。
- 新增 `zwp_linux_dmabuf_v1` v4：v3 客户端收到 format/modifier，v4 客户端收到 default/surface feedback；`create_params`/`add`/`create`/`create_immed` 创建 DMA-BUF `wl_buffer`，合成器接管客户端传来的 fd 并在 buffer 销毁时关闭。GL 路径通过 `eglCreateImageKHR` + `glEGLImageTargetTexture2DOES` 导入；软件/headless 路径对 linear buffer 使用 mmap 拷贝。
- 鼠标滚轮：在 `wl_pointer.axis` 前后发送 axis_source、axis_discrete（版本 >= 5）或 axis_value120（版本 >= 8），并发送 frame。

## 0.1.4 — 2026-12-26

- 修复 EGL/GLESv2 路径下画面停在第一帧、鼠标无法移动的问题：`pageFlipHandler` 在释放上一块 `gbm_bo` 时调用了 `drmModeRmFB`，但该 FB 仍缓存在 bo 的 user data 中；Mesa 复用该 bo 后 `fbForBo` 返回已删除的 FB，之后每次 `drmModePageFlip` 都失败。现在只在 GBM 真正销毁 bo 时由 `destroyFb` 调用 `drmModeRmFB`。
- `drmModePageFlip` 失败时不再把已归还的 buffer 记为 pending；记录一次错误并请求重绘，渲染循环会在 `needs_repaint` 时重试。
- GL 绘制客户端 surface 时，对 `XRGB8888`（不透明）buffer 关闭混合，避免 alpha 字节为 0 时在预乘混合下变得不可见。wl_shm 上传使用 `GL_BGRA_EXT`，与小端 BGRA 字节序一致；纹理第 0 行对应屏幕顶部，方向正确。

## 0.1.3 — 2026-12-26

- 修复 Mesa / `amdgpu` 上 EGL 初始化失败（`EGL/GLES init failed (EglSurface)`）并回退到软件渲染的问题：枚举全部窗口 EGL config，选择 `EGL_NATIVE_VISUAL_ID` 与 GBM surface 格式一致的 config，而不是只取 `eglChooseConfig` 返回的第一个。
- 优先使用 `GBM_FORMAT_XRGB8888`，GBM surface 创建失败或没有匹配 config 时改用 `GBM_FORMAT_ARGB8888`。
- 优先用 `eglGetPlatformDisplay` 获取 GBM 显示，失败时回退 `eglGetDisplay`；窗口 surface 优先用 `eglCreatePlatformWindowSurface`，失败时回退 `eglCreateWindowSurface`。
- GBM buffer 的 DRM framebuffer 改用 `gbm_bo_get_format` 返回的实际格式调用 `drmModeAddFB2`，失败时回退 `drmModeAddFB`。
- EGL 失败日志记录 `eglGetError()` 十六进制码、候选 config 的 visual ID、选中的 visual ID 和 GBM 格式（stderr 与 `/tmp/azc.log`）。
- 新增单元测试：visual ID 匹配与格式回退选择。

## 0.1.2 — 2026-12-26

- `azs` 自动查找顺序改为：`azc` 可执行文件所在目录（`/proc/self/exe`，例如 `~/.local/bin`）→ `PATH` → `$HOME/.local/bin` → `/usr/local/bin` → `/usr/bin`。greetd 或干净会话环境里 `~/.local/bin` 不在 `PATH` 时也能找到 `azs`。
- 找到时记录解析出的 `azs` 路径；找不到时把所有查找过的路径写入 stderr 和 `/tmp/azc.log`。
- 复核内置鼠标箭头：位图本身是朝左上的标准箭头，白底黑边；pixman 直接写 ARGB 像素，EGL/GLESv2 用纯色矩形按行绘制，坐标从左上角换算，没有纹理上传、Y 翻转或通道顺序问题。本次未改光标绘制。
- 新增单元测试：同目录查找、`$HOME/.local/bin` 查找、未找到时的查找路径记录。

## 0.1.1 — 2026-12-26

真机（RTX 4060 + greetd/AZG）测试后的修复。

- `Ctrl+Alt+F1`..`F12` 在合成器层拦截（`XF86Switch_VT_n` 以及 `Ctrl+Alt+Fn` 回退），通过 `libseat_switch_session` 切换 VT，不依赖窗口焦点，也不会转发给客户端。
- `Ctrl+Alt+Backspace`（含 `Terminate_Server`）紧急退出。
- libseat 暂停/恢复：暂停时挂起 libinput 并停止渲染；恢复时恢复 libinput、清除未完成的 page flip、重新 modeset 并重绘，便于在 TTY 之间来回切换。
- 内置软件鼠标箭头（约 16x22，白底黑边），绘制在所有窗口和 layer surface 之上，pixman 与 EGL/GLESv2 两条渲染路径都支持；指针初始位于主输出中心，移动时限制在输出范围内并请求重绘。
- `--session` 模式在没有 `--exec`、非 `--headless` 且未传 `--no-autostart` 时，在 Wayland socket 就绪后自动启动 `azs`（查找 `PATH`、`/usr/local/bin/azs`、`/usr/bin/azs`）。找不到时只记录警告并继续运行。
- 启动诊断写入 stderr，并在可写时追加到 `/tmp/azc.log`：DRM 设备、输出名称与分辨率、渲染器（EGL/GLESv2 或 pixman 回退）、libinput 键盘/指针设备数量与名称。
- 新增单元测试：VT 切换识别、紧急退出、光标绘制与边界限制、`--no-autostart` 解析。

## 0.1.0 — 2026-12-25

首个可构建、可测试的 AZC 版本（对应规范 V1.1 阶段 0 / 阶段 2 起步）。

- 建立独立、自包含的 `azc` 仓库与 Zig 0.17.1 构建脚本；`wayland-scanner` 由 `build.zig` 调用，协议 XML 随仓库提供。
- 命令行：`--version`、`--help`、`--session`、`--greeter`、`--headless`、`--config`、`--socket`、`--exec`、`--exit-after-ms`、`--debug`。
- Wayland 服务端：`wl_compositor`、`wl_shm`、`wl_seat`、`wl_output`、`wl_data_device_manager`、`xdg_wm_base`、`zwlr_layer_shell_v1`。
- 滚动平铺窗口管理与多显示器独立工作区（纯 Zig）。
- headless 后端（pixman）与 DRM/KMS 后端（libseat、libdrm、GBM、EGL/GLESv2、libinput、libxkbcommon）。
- 配置解析（`key = value` / TOML 风格）。
- 单元测试、协议测试与基于真实 libwayland-client 的 headless 集成测试。
- Arch Linux PKGBUILD。
