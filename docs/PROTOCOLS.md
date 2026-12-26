# AZC Wayland 协议

协议 XML 位于 `protocols/`，构建时由 `wayland-scanner` 生成服务端/客户端头文件与 glue 代码。

## 已实现

| 全局对象 | 版本 | 说明 |
|---|---|---|
| `wl_compositor` | 5 | 创建 `wl_surface` / `wl_region` |
| `wl_shm` | 1 | 由 libwayland `wl_display_init_shm` 提供；支持 ARGB8888、XRGB8888 |
| `wl_seat` | 7 | pointer、keyboard；keyboard 发送 xkb keymap（memfd）与 repeat info |
| `wl_output` | 4 | 每个后端输出一个全局对象；geometry/mode/scale/name/description |
| `wl_data_device_manager` | 3 | 剪贴板 selection 的 offer 与转发 |
| `xdg_wm_base` | 6 | xdg_surface、xdg_toplevel、xdg_popup、xdg_positioner |
| `zwlr_layer_shell_v1` | 4 | layer surface：anchor、size、exclusive zone、margin、keyboard interactivity、layer、exclusive edge |

## xdg_toplevel 行为

- 初始 commit（未 attach buffer）后，AZC 将窗口加入窗口管理器并发送 `xdg_toplevel.configure` + `xdg_surface.configure`。
- configure 尺寸来自滚动平铺布局；附带 `activated`、`fullscreen`、tiled 状态。
- 客户端请求 `set_fullscreen` / `set_maximized` 会触发重新配置。
- `close` 动作向焦点窗口发送 `xdg_toplevel.close`。

## layer-shell 行为

- 初始 commit 后发送 `configure(serial, width, height)`；宽度/高度为 0 时按 anchor 拉伸。
- exclusive zone > 0 时按锚定边为窗口保留空间。
- 层级顺序：background、bottom、窗口、top、overlay。
- top/overlay 层上 keyboard interactivity 为 exclusive 的 layer surface 获得键盘焦点（适合启动器、登录界面）。

## 计划中（第二阶段）

`linux-dmabuf`、presentation-time、`ext-workspace-v1`、`ext-foreign-toplevel-list-v1`、`fractional-scale-v1`、`viewporter`、`ext-session-lock-v1`、`idle-inhibit`、`zwp-text-input-v3`、`zwp-input-method-v2`、explicit sync、pointer constraints、relative pointer、screencopy。
