# 2. 工程约束

- 最低运行目标为 Windows 10 1809 x64。正式版只分发一个 `termole.exe`。双击直接打开终端窗口，Windows 11 24H2（内部版本 26100）及以上不得额外分配控制台，旧系统允许出现额外控制台。使用控制台子系统保证 Shell 同步等待，内嵌 [Windows 控制台分配策略](https://learn.microsoft.com/en-us/windows/console/console-allocation-policy)。
- 自研代码全部使用 Zig，构建与依赖集成统一使用 `build.zig`。
- 允许复用成熟的第三方 C 库，保留必要的来源和许可声明。
- 所有终端共用同一个 VT 核心 libghostty-vt。通过 build.zig.zon 固定上游源码及哈希，直接导入原生 Zig 模块 ghostty-vt。终端与解析流的地址在会话期间保持稳定，跟踪位置按屏幕和代次校验。遇到能力缺口时参考 foot 源码补充。
- 允许重新设计全部历史接口，无向后兼容义务。
