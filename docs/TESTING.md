# AZC 测试

## 自动测试

```bash
zig build test --summary all
```

| 位置 | 内容 |
|---|---|
| `src/` 内单元测试 | 软件渲染、damage tracking、xkb 键位与快捷键匹配、CLI 解析、布局几何 |
| `tests/unit/layout_test.zig` | 滚动、列宽限制、纵向平铺 |
| `tests/unit/workspace_test.zig` | 新窗口、焦点/移动、列合并拆分、关闭、缩放、全屏、浮动、工作区切换与跨工作区移动、多显示器、exclusive zone、滚动可见性 |
| `tests/unit/config_test.zig` | 默认值、解析、非法值告警、快捷键解析 |
| `tests/protocol/protocol_test.zig` | 生成的协议接口名与版本、协议 XML 随仓库提供、CLI 组合 |
| `tests/integration/headless_client_test.zig` | 启动 `azc --headless`，真实 libwayland-client 绑定全部全局对象，创建 xdg_toplevel 与 layer surface 并提交 shm buffer，SIGTERM 干净退出；`--exec` 环境变量检查；畸形请求不崩溃 |

## 手动测试（Arch Linux）

1. `zig build -Doptimize=ReleaseSafe`
2. `./zig-out/bin/azc --version`、`./zig-out/bin/azc --help`
3. headless：`./zig-out/bin/azc --headless --socket azc-0 --exec weston-terminal`，另一终端 `WAYLAND_DISPLAY=azc-0 weston-info`
4. greeter 模式：`./zig-out/bin/azc --headless --greeter --socket azc-g --exec <azg 或测试客户端>`
5. DRM：在 TTY 上运行 `./zig-out/bin/azc --session --exec azs`；记录 GPU、分辨率、刷新率与日志。

## 记录要求

每次正式测试记录：AZC 版本、Zig 版本、内核版本、GPU/CPU/内存、步骤、预期与实际结果、日志。
