# 2. 工程约束

- 最低支持 Windows 10 1809 x64，覆盖后续 Windows 10 和 Windows 11 x64。正式版只分发一个 `termole.exe`。双击应直接打开终端窗口，保留 CLI、Applet 的标准流与退出状态。
- 自研代码全部使用 Zig，构建与依赖集成统一使用 `build.zig`。
- 允许复用成熟的第三方 C 库，保留必要的来源和许可声明。
- Terminal 和 Applet 共用唯一的 VT 核心 libghostty-vt。遇到能力缺口时参考 foot 源码补充。
- 允许重新设计全部历史接口，无向后兼容义务。
