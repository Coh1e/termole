# 验收记录与缺口

本机使用 Zig 0.17.1。以下结果来自本轮开发，按 [AGENTS.md](../../AGENTS.md) 区分自动测试、真实桌面和未验证场景。

| 检查 | 最近结果 | 尚需核实 |
| --- | --- | --- |
| `zig build test` | 托管搜索、指针与响铃检查更新后，Debug、ReleaseSafe 各 66/66 步、实跑 240/240，含隔离桌面交互和活动桌面像素检查。未变化测试复用缓存 | WARP 和装饰线旧帧辨识与错误颜色负例见[逐项验证记录](foot-evidence.md)。首次 F5 缺失模拟已通过队列检查，随后独立的管道关闭与历史标题超时在最终回归均未复现 |
| `zig build test-vt test-render` | V283、V337、I124–189 修改后，Debug 与 ReleaseSafe 均通过 VT 218/218、离屏渲染 34/34 和 ConPTY 探针。新增光标度量像素验证后，两种构建渲染专项各 40/40 | 字体热重载断言追加后由下方全量套件复验 |
| `zig build test install` | 附加 terminfo 目标和 -Dtic 路径。I372 修改前 Debug 与 ReleaseSafe 均通过 76/76 步，实跑窗口 178 项及会话 31 项。修改后两种构建最终均通过 76/76 步，实跑窗口 179/179、ConPTY 探针和托管集成，含 DEC 5 反色与 Sixel 像素。未变化的测试部分复用缓存，独立剪贴板另列 | 此前全量未复现历史托管超时。真实鼠标与合成另列 |
| `zig build test-desktop` | 输入隐藏与指针恢复在透明效果关闭时 Debug、ReleaseSafe 各连续两轮通过 15/15 步，SendInput 移动后核对真实落点、尺寸及归位。此前独立前台测试，ReleaseSafe 在系统透明效果开、关两种状态下均通过 15/15 步。用系统指针操作浮动窗口，屏幕采样仅限测试图案。已读回系统原值 0 | 本机只有一块活动显示器，未验证跨屏 |
| `zig build test-hosted` | 键盘探针分阶段计时及 CLI 工作目录与网格检查后，Debug、ReleaseSafe 均通过 22/22 步，含默认和显式尺寸共 8 种启动组合 | 受控延迟复现见[验证记录](foot-evidence.md)，历史标题超时未证实同源 |
| `zig build test-notification` | Debug、ReleaseSafe 各 16/16 步，真实横幅显示、焦点抑制与撤回另经桌面验证，见[验证记录](foot-evidence.md) | 人工点击已确认窗口恢复、前台句柄和脚本事件。错误 ID 与 `a=-focus` 使用模拟回调 |
| `zig build test-input` | 新增响铃焦点和限频验证后 Debug 59/59，此前两种模式各 58/58。此前 `test-script` 两种模式各 45/45。内置识别与显式正则分别通过 foot 1.28.0 上游 26 组样例 | 区域排序按确认保留 Unicode 码点规则。首次 Ctrl+A 失败根因未证实 |
| `zig build test-clipboard` | 独立程序经 UAC 在新线程切换至私有桌面，原生延迟渲染与失焦授权撤销通过 | 普通权限创建具名窗口站返回 5 |
| ConPTY 模式探针 | 曾在预期 ESC 时收到 `0x63`，增强诊断后复测通过 | 若复现，保留阶段、偏移及收发字节，定位偏差来源 |
| 格式与差异 | 改动的 Zig 文件通过 `zig fmt --check`，`git diff --check` 通过 | Git 差异检查不覆盖未跟踪文件 |
