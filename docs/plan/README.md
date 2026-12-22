# Termole Zig 重写计划

在 Windows 10 1809 及以上 x64 系统上用 Zig 实现 foot 可迁移功能与 [设计索引](../design/README.md) 所列能力的超集。用户可以独立运行 Shell 和 TUI，也可以从桌面工作流使用 `--pipe` 启动交互程序，通过标准流交换数据并取得退出状态。

## Termole 图标定稿与双仓同步

- [x] 同步 Artwork C 款到 `src/termole.ico`，嵌入 EXE，设置窗口及临时通知默认图标，保留自定义图标优先。双仓哈希一致，EXE 含 16、32、48、256 四帧，Debug 构建及 `test-input` 61/61 通过。
- [x] Windows 11 桌面验收通过。EXE、运行中窗口的大小图标、任务栏新增的 Termole 按钮及 Alt+Tab 切换器均显示 C 款。

## 发布 v0.2.5

- [x] 已推送 88de59c 并发布 [v0.2.5](https://github.com/Coh1e/termole/releases/tag/v0.2.5) 正式版，已核实 Latest。提交归档 ReleaseSafe 构建与 VT、Shell 复验 58/58 步成功，224/224 项通过。匿名下载唯一附件 termole.exe，版本 0.2.5，SHA-256 与构建产物一致（ba1a02f1e9f14dff786ab4c8d58f8218f9afddbf8d1f0d40e27c5c46db459b6a）。

## 复核原生 Zig 迁移回退

- [x] 复现输入路径重复滚动和三处行为差异。修复前 test-vt 原有 219 项通过，新加 4 项失败。已在底部的 64 次请求使压缩活动序号从 3 增至 67。相同查询重复提交停在第一项，RIS 后会话名应答损坏，最长内联 OSC 66 文本的矩形选区缺列。
- [x] 恢复活动视口快速返回、同词搜索续选、RIS 后会话名和长 OSC 66 选区。普通字符及无链接单元格跳过额外查表，首次布局前恢复鼠标默认几何值。新增 5 项回归。Debug、ReleaseSafe 各自运行 zig build test single，均为 104/104 步、464/464 项通过，含 VT 224/224。连续 64 次底部请求不再递增压缩活动序号，未测量实际耗时收益。

## 发布 v0.2.4

- [x] 发布提交 ded40f0 已推送。[v0.2.4](https://github.com/Coh1e/termole/releases/tag/v0.2.4) 正式版已设为 Latest。使用全新 Zig 缓存从提交归档构建，ReleaseSafe single 和 test-shell 共 52/52 步成功。匿名下载唯一附件 termole.exe，版本 0.2.4，SHA-256 与构建产物一致（4cfb142f8cdec4a545ea02a1c2363927656dce82eb2a99bcb456eb658bbc63b9）。

## 清理旧工程并接入原生 Zig VT 核心

- [x] 移除旧版自研 C/C++、SDK、CMake、专用测试与脚本。删除前逐文件校验本地备份，保留第三方运行库、源码与许可。
- [x] 锁定上游 vt-1.0.1，直接导入 ghostty-vt。Zig 0.17.1 已通过 test-vt，包括原生流、输入、渲染、搜索、选区和 ConPTY 协议探针。首轮发现 OSC 66 发送整块缓冲区和设备属性回调缺失，已修复。
- [x] 更新构建、设计说明、使用说明与内置许可。Debug、ReleaseSafe 分别运行 zig build test single，均为 104/104 步、459/459 项通过。ReleaseSafe 的 bin 目录只有 termole.exe（6,532,096 字节）。独立剪贴板测试普通权限创建窗口站失败（错误 5），同一 ReleaseSafe 测试程序经 UAC 提权后退出码为 0。

## 修复交互式 Shell 的管道返回

- [x] 用 v0.2.3 复现 CMD 无选择输出、Windows PowerShell 5.1 直接赋值为空且退出码未更新。控制台子系统修复 Shell 等待，外层控制台输出另由客户端转发。重定向到文件或管道时沿用原始句柄。
- [x] 保留单 EXE 和 Windows 10 1809 x64 目标。Windows 11 24H2 及以上通过嵌入清单避免额外控制台。旧系统允许双击出现额外控制台，未实机验证。
- [x] 新增 `test-shell`，从交互式 CMD 进入 Windows PowerShell 和可用的 PowerShell 7，直接检查结果行、空结果和退出码。可用时用 fzf 的 load:accept 自动确认。未加下游过滤。无父控制台启动时检查可见窗口与 AttachConsole 结果。
- [x] 完整回归通过。几何测试先在同一窗口确认键盘队列可用。先前的搜索标题与热重载超时在最后两套完整回归中没有重现，未确认同一根因。

## 统一终端启动和管道参数

- [x] 先验证普通 Shell。CMD、Windows PowerShell、PowerShell 7 和 WSL Bash 通过脚本发送命令、上方向键、Tab、Ctrl+C、多行输入和退出命令，核对历史、补全、输出与退出码 42。WSL 服务首次返回 E_UNEXPECTED，直接调用也失败，恢复后 Bash 复验通过。
- [x] 将管道入口并入普通终端的 `--pipe` 参数，保留 `--stderr`，删除旧子命令、窗口默认值分支及独立脚本启动接口。
- [x] 复验独立与托管管道、脚本任务迁移和完整回归，更新[标准流设计](../design/stdio.md)与 README。
  - PowerShell 5.1、7 的六组重定向检查通过。真实 fzf 在 `--pipe -e`、`--pipe --` 以及直接写程序名时均用 load:accept 自动返回 PIPE_target。独立和托管默认 80×24，EOF 探针已同步更新。脚本专项 45/45，管道双重载通过。
  - 最终 `zig build test single` 两种构建各 68/68 步，Debug 实跑 240/240、ReleaseSafe 实跑 209/209，其余复用缓存。首轮 DXGI 颜色、窗口 F6、EOF 窗口采样、PID 客户端超时等波动未确定共同原因。单独测得 CMD 客户端约 0.37 秒返回 19，ReleaseSafe 托管专项 22/22，完整回归按原断言通过。

## 复查桌面失败、验证独立剪贴板并补齐 foot 差异

- [x] 同一份 v0.2.0 ReleaseSafe 快照在解锁桌面后 73/73 步成功，字体、DXGI 和 Sixel 采样均恢复。Debug 也通过。未改渲染实现，截图不匹配时增加输入桌面访问诊断，保留原有断言。
- [x] 本轮独立原生剪贴板复验通过。普通权限 CreateWindowStation 返回 5，仅对本次构建的 clipboard-test.exe 进行 UAC 提权后退出码 0。创建具名窗口站后，原主线程 SetThreadDesktop 失败。改为新线程先切换桌面，确认隔离后再建立窗口，退出并回收线程后才关闭桌面。
- [x] 单文件发行与 Windows 10 1809 x64 编译目标（本阶段本机范围）。目标 win10_rs5，使用 icuuc.dll、GUI 子系统和父控制台连接。Windows 11 build 26300 的系统 ConPTY 会吞掉部分查询，改用内嵌运行库并在缓存不可用时回退系统版。ReleaseSafe 首轮 415/415，最后一轮 66/66 步、实跑 204/204，含管道会话和许可查询。独立目录仅 termole.exe，Shell 启动 cmd.exe 时未新增 Windows Terminal，PrintWindow 采到 2228 个非背景样本，管道 CLI 返回 42。交互式 CMD 需 start /wait 获取同步等待语义。Windows 10 1809 与旧版 Windows 11 尚未实机验收。
- [x] 按[验收缺口](gaps.md)完成 foot 1.28.0 本阶段本机可验范围。
  - 收尾回归。真实拖动改用 SendInput 并读回指针位置，Debug 和 ReleaseSafe 各连续两轮 15/15 步。托管搜索核对原窗口标题转换，仅对未生效的空搜索启动补发一次 F5。响铃焦点与限频专项随输入测试通过。最终默认回归两种构建各 66/66 步、实跑 240/240 项通过，未变化项复用缓存。
  - 范围外。旧系统实机、跨屏 DPI、触屏和人工感知验收另列。Windows 平台适配及已确认的行为差异保留。历史指针错误 5、标题超时及注入轮单次探针管道关闭未能确定唯一诱因，最终回归未复现。详见[逐项验证记录](foot-evidence.md)。
  - [逐项验证记录](foot-evidence.md) · 输入、渲染、协议与桌面测试。已实测 Windows 通知横幅、焦点抑制、人工点击恢复窗口并置前、OSC 99 关闭，修复仅删除托盘图标后横幅仍可见的问题。独立与托管各复验 7 组命令行参数，受控延迟复现 `keypad-probe-ready` 超时并修复跨阶段共用计时器的问题，单阶段超时负例通过。独立与托管 普通及管道会话已读回默认及显式行列数，`test-hosted` 两种构建均通过 22/22 步。
  - I397、I426 的 12 种窗口启动组合通过，覆盖像素尺寸、最大化与全屏优先级和恢复。新增检查前后两轮默认套件 Debug、ReleaseSafe 均通过 66/66 步，实跑 191/191。
  - I201、I384、I448 已核对 WARP 字形边缘、主题切换和粗体提亮。I234 按确认保留末键 Shift 规则，URL 和命名正则的复制与粘贴均已验证。 修正 DXGI 回退装饰线跨帧采样。最终 Debug、ReleaseSafe 默认套件各 66/66 步、实跑 194/194。
  - I873、I886 已按确认对齐 foot 的 URL 下划线默认值，保留显式旧外观并更新 README。I465、I1766 已验四种复制目标和双向拖选。
  - 已隔离剪贴板命令测试的焦点和修饰键，并为管道会话 EOF 增加输入同步标记。两项受控复现及负例见[验证记录](foot-evidence.md)。I460、I1776、I1783 已通过双击选词与搜索边界对照。 最终两种构建输入专项各 49/49，默认套件各 66/66 步，Debug 实跑 197/197、ReleaseSafe 228/228。
  - [鼠标绑定](parity/configuration/mouse-bindings.md)已实测三击、四击、右键扩选、双轴滚轮、应用捕获覆盖、中键粘贴和缩放重绑。 Debug 和 ReleaseSafe 输入专项各 52/52，默认套件各 66/66 步、实跑 200/200。
  - I1328–I1351 按确认对齐备用屏幕普通输入的八种回滚快捷键，已更新 README。I1520–I1648 [搜索绑定](parity/configuration/search-bindings.md)已补本机验证。
  - 托管重载与 URL 确认框改用原窗口按键往返确认，脚本退出改为隔离桌面、独立限时、ConPTY 字节与真实 Shell 双重验证。历史三次异常的确切诱因未复现。I1365、I1659、I1663 已核对搜索入口及 URL 动作优先级。Debug、ReleaseSafe 输入各 55/55，完整默认各 66/66 步、234/234。管道会话重载追加各五轮均 16/16 步，含错误字节负例的说明见[验证记录](foot-evidence.md)。
  - I1458、I1462 已按确认对齐备用屏幕提示符跳转键并更新 README。I1324、I1368–I1376、I1466、I1492 已补[快捷键验收](parity/configuration/key-bindings.md)。Debug、ReleaseSafe 输入各 57/57，WARP 渲染各 38/38，默认套件各 66/66 步、236/236。
  - I1379–I1393、I1511 已验证派生终端、窗口状态往返、四种 Pipe 来源与定向关闭。修复重复进入全屏时普通边框回返，按确认转交备用屏幕的 pipe-scrollback 快捷键。Debug、ReleaseSafe 输入各 57/57，默认套件各 66/66 步、实跑 205/205，见[窗口与 Pipe 验证](foot-evidence.md)。
  - I506、I841–I858、I1354–I1361、I1432、I1452 已补环境变量、回滚指示器、双来源粘贴和命名正则多目标[验证](foot-evidence.md)。Debug、ReleaseSafe 输入各 58/58，WARP 渲染各 39/39，默认套件各 66/66 步、实跑 207/207。
  - I975、I981 已按确认对齐下划线光标粗细及位置，更新 README，并修正 DXGI 固定贴底采样。I995、I999 已核对指针隐藏及滚轮模式。Debug、ReleaseSafe 输入各 58/58、渲染各 40/40、默认各 66/66 步及 208/208，真实桌面各 15/15 步。中间失败见[验证记录](foot-evidence.md)。

## 范围与验收资料

- [已确认范围](scope.md)
- [已有成果](results.md)
- [验收记录与缺口](gaps.md)
- [功能对照清单](parity/README.md)
- [已完成：验证共享 VT 核心并修复已复现的差异](shared-vt.md)
- [v0.2.1 单文件发行](release-021.md)
- [已发布：Windows 11 x64 正式版 v0.2.0](release-020.md)
- [后续工作建议](suggestions.md)
- [待确认](questions.md)
