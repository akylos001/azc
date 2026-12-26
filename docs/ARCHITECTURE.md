# AZC 架构

## 定位

AZC 是 AZRNOS 的原生 Wayland 合成器，独立自包含，不依赖 AZ-UI / AZ-Common 等公共仓库。
AZS 与 AZG 作为普通 Wayland 客户端运行在 AZC 之上；AZG 通过 greetd 的 Unix Socket IPC 完成认证，AZC 本身不调用 PAM。

## 模块

```text
main.zig ── CLI 解析、配置加载、选择后端与模式、启动服务端
 ├─ core/        cli.zig（命令行）、log.zig（日志）
 ├─ config/      key=value 配置解析、默认快捷键
 ├─ session/     --session / --greeter 模式
 ├─ backend/     backend.zig 抽象；headless.zig；drm.zig（libseat/libdrm/GBM/EGL/libinput）
 ├─ renderer/    software.zig（pixman）、gles.zig（EGL/GLESv2）、damage.zig
 ├─ input/       input.zig（libinput，经 libseat 打开设备）、keymap.zig（xkbcommon + 快捷键匹配）
 ├─ output/      显示器描述
 ├─ window/      窗口模型、滚动平铺几何计算
 ├─ workspace/   工作区 + 窗口管理器（纯 Zig，可单测）
 └─ wayland/     libwayland-server 服务端与全部协议实现、合成调度、输入路由
```

## 运行流程

1. 解析命令行，加载配置（`--config` 或 `~/.config/azc/config`）。
2. 选择后端：`--headless` → headless；否则 DRM（失败时输出诊断并退出）。
3. 创建 `wl_display`，注册全局对象，绑定 socket（`--socket` 或自动 `wayland-N`），设置 `WAYLAND_DISPLAY`。
4. 若指定 `--exec`（或 session 模式下配置了 `session_exec`），以 `/bin/sh -c` 启动子进程并继承 `WAYLAND_DISPLAY`。
5. 事件循环基于 `wl_event_loop`：客户端请求、16ms 渲染定时器、SIGTERM/SIGINT、DRM page flip、libseat、libinput。
6. 退出时终止子进程、销毁客户端、释放后端资源。

## 表面与 buffer

- 客户端通过 `wl_shm` 提交 buffer。commit 时 AZC 将像素复制到表面自有内存，然后立即向客户端发送 `wl_buffer.release`，因此客户端可以安全复用 buffer。
- 每个 `wl_surface` 记录角色（xdg_toplevel / xdg_popup / layer），角色冲突通过协议错误报告给该客户端，不影响其他客户端。
- 帧回调在每次合成后以 `wl_callback.done` 发送。

## 窗口管理

- 每个显示器拥有独立的动态工作区列表（末尾始终保留一个空工作区，编号保持稳定）。
- 工作区是横向排列的列，每列纵向堆叠窗口；视图水平滚动使焦点列可见。
- 新窗口在焦点列右侧新建一列并获得焦点。
- layer-shell 的 exclusive zone 会缩小平铺可用区域。

## 渲染

- headless：pixman 合成到内存帧缓冲。
- DRM：优先 GBM + EGL/GLESv2，将客户端像素上传为纹理并绘制；EGL 不可用时回退到 pixman + dumb buffer。
- 合成顺序：background → bottom → 平铺/浮动窗口 → popup → top → overlay。

## 安全与健壮性

- 不使用 root 运行；设备访问通过 libseat。
- 对客户端输入不使用致命断言；非法请求以 `wl_resource_post_error` 断开该客户端。
