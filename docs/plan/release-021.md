# v0.2.1 单文件发行

- `zig build single test -Doptimize=ReleaseSafe -p dist` 通过 66/66 步，404 项通过，独立剪贴板测试未在本次常规套件中运行。Windows 11 x64 上通过 Shell 启动，默认 cmd.exe 可见，未新增 Windows Terminal，CLI 返回 42。运行库按需展开，系统 ConPTY 作为后备。
- 最低目标调整为 Windows 10 1809 x64，尚未在该版本与早期 Windows 11 实机验证。GUI 子系统下交互式 CMD 的同步调用请使用 `start "" /wait`。
