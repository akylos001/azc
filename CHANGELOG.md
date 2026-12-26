# Changelog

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
