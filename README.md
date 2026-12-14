# Termole

Termole 是面向 Windows 11 x64 的原生终端。你可以在窗口中运行 Shell 和 TUI，也可以从脚本打开一次性交互窗口，拿到结果后继续工作。

**项目状态**　Zig 重写已确定[设计规格](SPEC.md)，尚未提供 `build.zig`。下文的安装、运行和构建步骤适用于仓库中保留的 C/C++ 版本。新版 CLI、配置和脚本接口可能变化。

## 三种使用场景

| 场景 | 谁发起 | 数据如何流动 |
| --- | --- | --- |
| Terminal | 用户打开终端 | 在窗口中输入命令，查看 Shell 或 TUI 的输出 |
| Pipe | 用户触发终端快捷键 | 把终端文本单向发送给外部命令，例如用编辑器打开选中的路径 |
| Applet | 脚本或桌面程序 | 调用方向 TUI 发送数据，用户在独立窗口交互，结果返回调用方 |

例如，PowerShell 可以把文件名交给 fzf。Termole 提供交互窗口，fzf 负责搜索和选择。选定文件后，PowerShell 拿到路径，可以继续打开编辑器或执行其他操作。

## 试用现有 Windows 版本

从 [GitHub Releases](https://github.com/Coh1e/termole/releases/latest) 下载 Windows x64 便携 ZIP，解压后在含有 `bin` 和 `share` 的目录打开 Windows PowerShell 5.1。运行以下命令启动默认 Shell。

~~~powershell
.\bin\termole.exe
~~~

要试用文件选择示例，请先安装 [fzf](https://github.com/junegunn/fzf)，把 `fzf.exe` 所在目录加入 `PATH`。回到解压目录运行以下命令。

~~~powershell
fzf --version
$file = .\share\termole\examples\select-file.ps1 -Directory .
$file
~~~

输入文件名的一部分筛选当前目录的文件。按 Enter 确认后，脚本返回完整路径。按 Esc 取消。

## 从源码构建现有版本

准备 x64 MinGW-w64（GCC、G++、windres）、MSYS2 make 和 CMake 3.28 或更新版本。将便携 CMake 解压到 `.local/toolchains/cmake/`，确保版本子目录下有 `bin/cmake.exe`，或设置 `TERMOLE_CMAKE` 指向已有的 `cmake.exe`。仓库脚本无需将 CMake 加入 `PATH`。

在仓库根目录运行以下 PowerShell 命令。按实际安装位置调整 MinGW-w64 前缀。

~~~powershell
$env:MINGW_PREFIX = "C:/msys64/mingw64"
$env:PATH = "$env:MINGW_PREFIX/bin;$env:PATH"
.\scripts\cmake.ps1 --workflow --preset windows-mingw
.\.local\build\msys-debug\bin\termole.exe
~~~

## Zig 版方向

新版计划默认独立运行，也可由 Server 统一托管多个单终端窗口。Terminal 和 Applet 将共享 libghostty-vt 与 Windows 原生渲染。常用设置通过 TOML 调整，深度定制可启用 QuickJS，使用 JavaScript 控制窗口、会话和交互行为。

[设计与验收标准](SPEC.md) · [开发与验证规则](AGENTS.md) · [项目许可](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
