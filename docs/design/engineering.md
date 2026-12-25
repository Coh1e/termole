# 2. 工程约束

- Windows 最低运行目标为 Windows 10 1809 x64。正式版只分发一个 `termole.exe`。双击直接打开终端窗口，Windows 11 24H2（内部版本 26100）及以上不得额外分配控制台，旧系统允许出现额外控制台。使用控制台子系统保证 Shell 同步等待，内嵌 [Windows 控制台分配策略](https://learn.microsoft.com/en-us/windows/console/console-allocation-policy)。
- 目标平台为 Windows、Linux、macOS，使用原生窗口和共享 C 软件渲染器。优先复用旧版 C 代码，可适度使用现代 C++。编译和依赖集成只用根目录的 `CMakeLists.txt`，不维护平台构建脚本。
- 允许复用成熟的第三方 C 库，保留必要的来源和许可声明。
- 所有终端共用 Termole 自研 VT 核心。foot 仅供设计参考，不移植源码，不要求逐项兼容。
- 允许重新设计全部历史接口，无向后兼容义务。
