# Termole

Termole 是一个使用原生窗口的终端模拟器。当前实现以 C 为主入口，复用项目历史中的 C++ 终端状态机和会话管理代码。三个平台共用 C 软件渲染器。Windows 使用系统 ConPTY，Linux 和 macOS 使用 POSIX PTY。

## 下载与启动

从 [GitHub Releases](https://github.com/Coh1e/termole/releases/latest) 下载。Windows x64 直接运行 `termole.exe`。Linux x86-64 解压 `termole-linux-x86_64.tar.gz` 后在 X11 或 XWayland 桌面运行 `./termole`，需要 Xlib、FreeType、Fontconfig 和匹配的系统运行库。各版本的运行库要求见发布说明。运行 `termole --version` 查看版本。

## 构建与测试

使用 CMake、C17 编译器和支持 C++23 的工具链。Windows x64 使用 MinGW-w64 和 Ninja，Linux 使用 X11、FreeType 和 Fontconfig 开发包。Ubuntu 可安装 `build-essential cmake ninja-build libx11-dev libfreetype-dev libfontconfig-dev`，另装 `xvfb xauth` 可运行窗口像素测试。

~~~sh
cmake -S . -B build/native -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/native
ctest --test-dir build/native --output-on-failure
~~~

macOS 入口使用 AppKit 和 CoreText，需 Apple 开发工具及 macOS SDK，尚未实机验证。在不同系统上使用不同构建目录。Linux 已有 Make 时可以省略 `-G Ninja`。构建不需要额外脚本。Windows 生成 `build/native/termole.exe`，Linux 生成 `build/native/termole`。

## 运行

不带参数启动默认 Shell。可直接传入命令，也可以用 `-e` 或 `--` 标明命令起点。子进程结束后窗口关闭，Termole 返回子进程退出码。

~~~powershell
.\build\native\termole.exe -e cmd.exe
"hello" | .\build\native\termole.exe --pipe -e more.com
~~~

~~~sh
./build/native/termole -- /bin/sh
printf 'hello\n' | ./build/native/termole --pipe -e cat
~~~

`--pipe` 要求提供命令。子进程的标准输入和输出连接调用方，标准错误默认在窗口中显示。添加 `--stderr` 可将标准错误也交给调用方。Linux 需要可用的 X11 显示器。

## 用内置 QuickJS 运行 TUI

`--js FILE` 在当前进程中运行单个可信 UTF-8 脚本，脚本参数放在 `--` 后。它与外部命令互斥。可用 `--borderless` 隐藏窗口边框，`-T` 指定标题，`-W` 指定初始网格尺寸。

~~~powershell
.\build\native\termole.exe --js examples/tui/hello.js
.\build\native\termole.exe --pipe --borderless -W 40x6 --js examples/tui/confirm.js
~~~

~~~sh
printf 'one\n中文\n' | ./build/native/termole --pipe -W 60x15 --js examples/tui/select.js
~~~

[hello.js](examples/tui/hello.js) 显示终端尺寸，按 Esc 退出。[confirm.js](examples/tui/confirm.js) 用 Tab 切换，按 Enter 确认。[select.js](examples/tui/select.js) 按行读取输入，用方向键选择并通过标准输出返回结果。

- `tty.write(text)` 只更新终端画面。`tty.size()` 返回列数和行数，`tty.width(text)` 估算文本列宽。
- `tty.onKey(fn)`、`tty.onMouse(fn)`、`tty.onResize(fn)` 分别接收键名或字符、鼠标事件和网格尺寸。
- `stdin.onData(fn)` 接收 UTF-8 文本块，`stdin.onEnd(fn)` 接收输入结束通知。`--pipe` 将 `stdout.write(text)` 交给调用方，加上 `--stderr` 后也会转发 `stderr.write(text)`。其余输出显示在终端。当前结果写入是同步的，调用方应及时读取。
- `args` 和 `env` 提供参数和环境快照。可用 `setTimeout`、`setInterval` 及对应清理函数，最多同时登记 64 个定时器。`exit(code)` 结束程序并返回退出码。

TUI 与启动配置使用独立的 JavaScript 环境。TUI 不提供宿主 `termole` 对象，也不加载其他模块。脚本可以读取进程环境，勿运行来源不明的脚本。

## 启动配置

用 `-c FILE`、`--config FILE` 或 `--config=FILE` 指定 TOML 文件。省略时优先查找 `$XDG_CONFIG_HOME/termole/termole.toml`，没有绝对路径的 XDG 配置根时使用 `~/.config/termole/termole.toml`。Windows 在该文件不存在时还会查找 `%APPDATA%\Termole\termole.toml`。缺少默认文件时使用内置设置。显式文件缺失、语法错误和未知键会阻止启动。部分已识别的旧版外观和输入选项尚未生效，启动时会在标准错误中提示。

~~~toml
[main]
title = "开发窗口"
initial-window-size-chars = "100x30"
font = "Consolas:pixelsize=18"

[colors]
foreground = "daeeff"
background = "123456"
~~~

还可以在 `[main]` 中指定 `shell` 作为默认命令。Windows 按 Windows 命令行拆分，Linux 和 macOS 通过 `/bin/sh -c` 执行。显式指定的命令优先。请仅使用可信配置。`initial-color-theme` 可选 `dark` 或 `light`，分别从 `[colors-dark]` 或 `[colors-light]` 读取前景和背景色。字体列表目前使用第一个字体，可追加 `:pixelsize=18` 或 `:size=15`，后者按 96 DPI 换算。颜色使用六位十六进制字符串，可带 `#`。

显式传入 `--script FILE` 可加载启动配置脚本。请只加载可信脚本。启动脚本在 TOML 之后执行，可用 `termole.set` 覆盖上述选项。脚本最大 1 MiB，运行时内存上限 16 MiB，执行预算约一秒。

~~~js
termole.set("main.title", "Night");
termole.set("colors.background", "101820");
~~~

可用 `termole -c termole.toml --script init.js -e PROGRAM` 组合两种配置。用 `termole --licenses` 查看随程序分发的许可。

### 本地模块和手动重载

启动脚本可通过 `import "./theme.js"` 或 `await import("../theme.js")` 加载可信本地模块。路径相对于发起导入的文件。每个文件上限 1 MiB。每次启动或重载都会创建新的脚本环境，同一次加载中的相同模块只执行一次。

按 `Ctrl+Shift+F5` 重新读取 TOML、显式指定的启动脚本和依赖文件。成功后更新标题、字体和配色，继续使用原有窗口与子进程。`initial-window-size-chars` 只在启动时设置窗口大小。解析或脚本执行失败时保留上一次生效的配置，诊断写入标准错误。Linux 已通过隔离 X11 的窗口重载测试，Windows 和 macOS 的实际快捷键尚未验证。

## 迁移范围

独立窗口默认不共享。启动时加 `--share` 后，同一用户可用 `termole cli list --server PID` 查询该窗口的会话编号和管道模式，再用 `termole cli info --server PID --id ID` 核对。PID 是 Termole 窗口进程号。窗口内的子进程也可运行 `termole cli info --current`，它会用环境变量 `TERMOLE_SESSION_ID` 定位并向宿主核实。窗口关闭后查询失效。

当前仅支持上述元数据查询，未接入 Server 模式、屏幕读取、附加会话或远程输入。macOS 尚未验证。[v0.2.9 使用说明](https://github.com/Coh1e/termole/blob/v0.2.9/README.md) 仅适用于旧版。

[设计索引](docs/design/README.md) · [开发与验证规则](AGENTS.md) · [项目许可](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
