# Termole

[项目文档](docs/README.md)

Termole 是原生 Windows 终端。你可以在窗口中运行 Shell 和 TUI，也可以从脚本打开交互窗口，通过 `--pipe` 收发数据并取得退出状态。

从 v0.2.2 升级时，请将 `applet -- PROGRAM` 改为 `--pipe -e PROGRAM`。旧子命令已移除。脚本请改用 [termole.run 的管道选项](#从脚本启动管道任务)。

## 下载并运行 v0.2.9

[下载 termole.exe（Windows x64）](https://github.com/Coh1e/termole/releases/download/v0.2.9/termole.exe)

只需下载这一个文件，双击即可打开默认 Shell。无需安装或解压。目标系统为 Windows 10 1809 及以上版本（x64），已在 Windows 11 x64 验证，Windows 10 1809 和早期 Windows 11 尚未实机验证。

在下载目录打开 PowerShell，可检查版本、查看许可或指定 Shell。

~~~powershell
.\termole.exe --version
.\termole.exe --licenses
.\termole.exe -- cmd.exe
~~~

首次启动终端时，Termole 会在 `$XDG_CACHE_HOME/termole/conpty-1.25.261109001`（默认位于 `~/.cache/termole/`）展开内嵌的微软运行库，加载前逐字节核对。缓存不可用时回退到系统 ConPTY，部分终端控制序列可能被系统拦截。

Termole 支持 CMD 和 PowerShell 直接等待进程并接收结果。Windows 11 24H2（内部版本 26100）及以上使用内嵌的[控制台分配策略](https://learn.microsoft.com/en-us/windows/console/console-allocation-policy)，双击只打开 Termole 窗口。仍以 Windows 10 1809 x64 为最低目标，较旧系统双击时可能出现额外控制台。

[发布说明](https://github.com/Coh1e/termole/releases/tag/v0.2.9) · [foot 1.28.0 功能对照](https://github.com/Coh1e/termole/blob/v0.2.9/docs/plan/parity/results.md)

## 构建和测试 Zig 版

在 Windows x64 上使用 Zig 0.17.1，在仓库根目录执行以下 PowerShell 命令。首次构建需要联网获取 [libghostty-vt 1.0.1 源码](https://github.com/ghostty-org/ghostty/tree/vt-1.0.1) 及其依赖。构建直接使用原生 Zig 模块 `ghostty-vt`，版本及哈希见 [build.zig.zon](build.zig.zon)。

~~~powershell
zig build single -Doptimize=ReleaseSafe -p zig-single
zig build test install
"old`r$([char]27)[Knew" | zig build replay
~~~

单文件发布只取 `zig-single\bin\termole.exe`。离线回放工具通过 `zig build replay` 调用。

使用 ncurses 的程序需要在运行该程序的环境中找到对应的 terminfo 条目。可选步骤 `zig build terminfo` 使用 PATH 中的 `tic`，将 foot 1.28.0 的 `foot` 和 `foot-direct` 编译到 `zig-out\share\terminfo`。也可以指定编译器和安装前缀。

~~~powershell
zig build terminfo "-Dtic=C:\Program Files\Git\usr\bin\tic.exe" -p zig-info
~~~

在目标环境中用 `infocmp foot` 或 `infocmp foot-direct` 确认条目可用，再设置 `[main] term`。一般选 `foot`，它声明 256 色，应用仍可直接输出真彩色。需要通过颜色索引指定 24 位 RGB 时可选 `foot-direct`。远端缺少条目时，可在远端用 `tic -x -o "$HOME/.terminfo" -e foot,foot-direct foot.info` 编译仓库中的 `third_party/foot/foot.info`。本地构建不会更改远端或系统数据库。

以下专项测试可单独运行。

- `zig build test-desktop` 在已解锁的 Windows 11 桌面上移动系统鼠标，拖动测试窗口右下角，并用 ConPTY 子进程核对行列数。运行时请暂停鼠标操作，单独执行此命令。测试还会采样窗口下方黑白条纹的合成效果，记录静止窗口 5 秒内的进程 CPU 时间。系统“透明效果”开启时检查 Acrylic 模糊，关闭时检查普通透明回退。命令本身不会修改系统设置。默认套件不运行此项。
- `zig build test-clipboard` 单独检查原生剪贴板延迟渲染和焦点变化时的授权失效。此项需要创建具名私有窗口站的权限，普通账户可能收到 Windows 错误 5。默认套件仅模拟这一回调，不会执行独立的原生测试。
- `zig build test-vt` 运行 VT 单元测试和真实 ConPTY 协议探针。
- `zig build test-input` 检查日志自动着色、URL 标签、正则匹配、高精度滚轮的累积和方向切换。键盘测试向窗口处理函数传入固定的修饰键状态和按键消息，由真实 ConPTY 子进程核对收到的字节。完整测试已包含这些用例，请分开运行两个命令，以免窗口争抢焦点。
- `zig build test-script` 检查 QuickJS 模块、脚本重载、事件、定时器、外部进程和本地 HTTP 请求。
- `zig build test-render` 用 Direct2D 在内存位图中检查文字压缩、矩形选区、链接下划线和 Sixel 边界，覆盖开启和关闭伽马校正两种设置。该测试不涉及桌面合成和窗口呈现。
- `zig build test-tui` 检查内置 QuickJS、ANSI 窗口、鼠标消息、双向管道、Server 并发与真实 Shell 回传。`zig build test-tui-paste` 在真实桌面验证已配置的脚本弹窗和失败处理。两项均使用 pwsh，需单独运行。后者也需要 Clink，并与下面的粘贴测试使用相同的剪贴板保护。
- `zig build test-shell-paste` 在已解锁的桌面验证 CMD、Clink、Windows PowerShell 的 Ctrl+Shift+V、确认框像素、拒绝、同意和长预览翻页。需要 PATH 中有 pwsh 和 clink。单独运行，期间暂停键鼠操作。两项粘贴测试在前台激活失败时可能移动鼠标，核对命中窗口后点击测试窗口空白处并恢复指针。测试会临时替换系统剪贴板，结束时尝试恢复，建议先保存重要内容。
- `zig build test-shell` 在隔离桌面验证交互式 CMD 直接输出、PowerShell 直接赋值与退出码。默认使用系统 findstr，PATH 中有 pwsh 或 fzf 时也覆盖相应程序。在 Windows 11 24H2 及以上还检查无父控制台启动未分配额外控制台。
- `zig build test-hosted` 在独立的 Windows 桌面上启动真实窗口和子进程，检查 Server 会话隔离、管道任务双向字节流、热重载、Pipe、搜索和脚本控制。确认浮层、系统菜单和键盘移动窗口都在该桌面内操作，不切换用户桌面。此步骤不检查渲染像素。
- `zig build test-pipe-reload` 启动两个管道任务，连续重载脚本两次，核对任务 ID、二进制输出、写入完成通知、EOF、诊断和退出码。每次执行都会重新启动测试进程。

完整的 `zig build test` 需要已解锁的交互式桌面。托管交互用例在单独的 Windows 桌面运行，避免用户输入混入快捷键与字节流测试。活动桌面另行检查管道任务收到 EOF 后、热重载后及保留终端窗口中的 Sixel 和反色像素。任一组失败都会使完整测试失败。

示例先写入 `old`，再回到行首、擦除并写入 `new`，预期输出为 `new`。回放工具使用 80 列、24 行的网格，在标准输入结束后输出纯文本，供开发测试使用。它不会启动 Shell 或打开窗口。

运行 `.\zig-out\bin\termole.exe` 打开默认的 cmd.exe，或运行 `.\zig-out\bin\termole.exe -- powershell.exe -NoProfile` 指定程序。窗口支持基本键盘输入和调整尺寸。网格可显示真彩色前景与背景、反显、粗体、斜体、上划线和删除线。部分文本样式和 TUI 输入协议仍待实现。

程序可用 SGR `4:1` 至 `4:5` 依次绘制单线、双线、波浪线、点线和虚线，用 SGR 58 指定独立的下划线颜色，SGR 59 恢复跟随文字颜色。例如在 PowerShell 7 中运行以下命令显示金色波浪线。

~~~powershell
[Console]::WriteLine("`e[4:3;58:2::255:192:36mexample`e[0m")
~~~

在窗口内按住鼠标左键拖选文字，双击选择单词，第二次按下后继续拖动可按整词扩展选区，支持反向和跨行拖选。单击可清除选区。默认双击 `[dir/name.txt]` 中的文件名会选中 `dir/name.txt`，按住 Ctrl 双击只按空白分隔，会保留方括号。

程序用 SGR 8 隐藏的文字在选中时会暂时显示，取消选区后重新隐藏。复制时会包含这些文字。矩形选区即使只碰到宽字符或指定列宽文本的一部分，也会显示并复制整个字形或组合文本。

拖选时，把指针移出文本网格的上沿或下沿可自动滚动，越过边缘越远，滚动越快。移回网格或松开按键即可停止。反向拖动时，选区起点仍固定在原文位置。

按住 Ctrl 用左键拖动可选择矩形区域，适合从多行输出中提取相同的几列。矩形选区按屏幕行保留换行，边界经过中文等宽字符的一半时，该行会高亮并复制完整字符。应用启用鼠标跟踪时，按住 Ctrl+Shift 从非链接位置开始拖动可使用本地矩形选区。

连续三击可选中英文单引号或双引号内的文字，不包含引号本身。用 OSC 66 单独指定引号的列宽时，引号占用的所有列都排除在选区外。组合文本内部的引号不单独参与配对。不同引号嵌套时优先选内层，不解析反斜杠转义。找不到包围点击位置的成对引号时选中整行。连续四击直接选中整行，自动折行的内容算同一行。

最后一次按下后继续拖动，选中引号内容时按整词扩展，选中整行时按行扩展。连续点击的时间和位置容差采用 Windows 双击设置。

已有选区时，右键单击或拖动可调整较近的一端，保留原来的逐字符、整词或整行模式。矩形选区会移动较近的角，固定对角。按住 Ctrl 右键调整可切换到逐字符模式，后续右键调整也沿用这个模式。矩形选区忽略 Ctrl 右键。应用接管鼠标时可按住 Shift 临时调整本地选区，链接上的 Ctrl+Shift+右键仍优先复制链接。

在 `[main]` 中设置 `word-delimiters = "[]/。"` 可替换默认标点分隔符。此时双击上例中的文件名会选中 `name.txt`。Unicode 空白字符始终作为分隔符，设为 `""` 可只按空白分隔。也可用 `termole.set("main.word-delimiters", "[]/。")` 动态修改。

按住 Ctrl+Shift 左键单击链接可查看实际目标，确认后由系统打开 HTTP(S) 地址，默认选择“否”。按住 Ctrl+Shift 右键单击可复制目标。OSC 8 链接的目标可以与显示文字不同。下划线是否显示不影响点击和复制。普通文本中的 ASCII HTTP(S) 地址也可点击，识别范围限于可见区域，支持自动折行。

默认的鼠标复制和键盘复制标签还识别以 `www.`、`mailto:`、`ftp://`、`file:`、`ssh:`、`git://`、`tel:`、`magnet:`、`ipfs://`、`ipns://`、`gemini://`、`gopher://`、`news:` 开头的 ASCII 地址。复制时保留地址内成对的圆括号、方括号和引号。含双引号的地址只可复制。

链接标签出现后，按 T 可显示或隐藏目标地址，适合核对 OSC 8 链接的实际去向。过长的地址会被窗口边缘截断。Esc、Ctrl+G、Ctrl+C 或 Ctrl+D 可取消。可在 `[url-bindings]` 中改写 `toggle-url-visible` 和 `cancel`。动作优先于标签输入，单字母快捷键应避开 `url.label-letters`。

相同目标共用一组按键。标签从画面末尾向前分配，单键不够用时只扩展必要的组合。例如 `label-letters = "ab"` 且有三个不同目标时，从最后一个目标往前依次按 B、AA、AB。按 B 可立即选择，无需等待第二个字母。

程序用 OSC 8 把链接分成多段时，具有相同非空 `id` 和相同目标地址的片段只在首个可见位置显示标签。相同 `id` 指向不同地址时，各地址仍可单独选择。矩形属性修改和反色操作会保留原有链接标识。

当前源码按需扩展 OSC 8 缓冲区。超过 VT 核心 2046 字节限制时，终端单独保存长地址和长标识，相同内容只保存一次。临时缓冲区在消息结束或取消时释放，长字段保留到终端完全重置（RIS）或销毁。大量不同的长链接会增加内存占用。如果无法扩展缓冲区，消息结束时会关闭之前的链接，后续文字不会沿用旧地址。

按 Ctrl+Shift+O 可冻结当前画面并显示黄色链接标签。按标签上的字符选择目标，Backspace 可撤回一个字符，Esc 退出。期间终端继续接收输出，退出后显示最新画面。可在 `[key-bindings]` 中修改 `show-urls-launch`，或另行绑定 `show-urls-copy`（复制目标）和 `show-urls-persistent`（确认后保留标签，可连续选择）。

在 `[url]` 下设置 `regex = '(https?://[[:alnum:]./-]+)'` 可替换普通文本的默认识别规则。标签和 Ctrl+Shift 点击都采用第一个捕获组。OSC 8 指定的真实地址优先。复制模式允许选择非网页文本，打开操作仍只接受 HTTP(S) 地址。正则语法见[用正则表达式选择屏幕文字](#用正则表达式选择屏幕文字)。

当前源码支持 `[url] launch`。例如在该节添加 `launch = '"C:\Program Files\Mozilla Firefox\firefox.exe" -new-tab ${url}'`，请按实际安装路径修改。省略时使用系统默认浏览器。占位符必须是独立参数，不能放在程序名中或写成 `--url=${url}`。Termole 直接启动程序，不经过 Shell。每次打开都会显示待执行命令供确认。请使用可信的浏览器程序，避免将地址交给命令解释器。

默认只在链接模式中为 OSC 8 链接和自动识别的网址画点线。若要恢复旧版始终为 OSC 8 链接画单下划线的外观，在 `[url]` 中设置 `osc8-underline = "always"` 和 `style = "single"`。以下示例保留默认的显示时机和样式，自定义标签和颜色。

标签可使用 2 至 36 个不重复的字符，ASCII 字母忽略大小写。数字也可用开启 Num Lock 的小键盘输入。修改后，下次进入链接模式时生效。

当前源码还支持标点和当前键盘布局能直接输入的基本多文种平面（BMP）字符。例如能直接键入 ä 和 é 时，可用 `label-letters = "äé.,ab"`。非 ASCII 字母区分大小写。请避开需要输入法组字或死键组合的字符，不支持空白、组合标记和表情图符。

```toml
[url]
label-letters = "asdfjkl"
osc8-underline = "url-mode" # always 或 url-mode
style = "dotted" # none、single、double、curly、dotted、dashed

[colors]
urls = "ff9955"
```

脚本可用 `termole.set("url.style", "double")` 覆盖样式。应用自己输出的文字下划线独立保留。

Ctrl+Shift+C 将选区复制到 Windows 剪贴板，Ctrl+Shift+V 从剪贴板粘贴 Unicode 文本。鼠标选中文字后松开按键，默认还会在当前窗口保存一份独立的主选区。用鼠标中键或 Shift+Insert 粘贴主选区。单击清除高亮后仍可粘贴，同一 Server 的其他窗口不会共享这份文字。

支持 Windows 通过 `WM_APPCOMMAND` 发送的专用复制键和粘贴键。默认 `XF86Copy` 复制选区，`XF86Paste` 粘贴到终端或搜索框，仅在窗口有焦点时处理。覆盖 `clipboard-paste` 时可写 `"Control+Shift+v XF86Paste"` 保留两种按键。搜索框使用独立的 `[search-bindings]`。

也可绑定 `XF86Cut`、`Undo`、`Redo`、`Find`、`Help`、`XF86Open`、`XF86Close`、`XF86Save`、`XF86Print`、`XF86New`、`XF86Reply`、`XF86Send` 和 `XF86MailForward`。例如在 `[key-bindings]` 写入 `search-start = "Control+Shift+r Find"`，即可用专用查找键打开搜索。URL 提示期间，专用键只匹配 `[url-bindings]`。

浏览器和媒体键支持 `XF86Back`、`XF86Forward`、`XF86Refresh`、`XF86Stop`、`XF86Search`、`XF86Favorites`、`XF86HomePage`、`XF86Mail` 和 `XF86AudioMedia`。`Prior`、`Next` 是 `Page_Up`、`Page_Down` 的别名，小键盘对应 `KP_Prior`、`KP_Next`。

应用启动键可绑定为 `XF86Launch1` 和 `XF86Launch2`。播放键和播放／暂停组合键共用 `XF86AudioPlay`（别名 `XF86AudioPlayPause`）。Windows 单独发送暂停、录制、快进、快退、麦克风静音和频道切换消息时，可分别绑定 `XF86AudioPause`、`XF86AudioRecord`、`XF86AudioForward`、`XF86AudioRewind`、`XF86AudioMicMute`、`XF86ChannelUp` 和 `XF86ChannelDown`。

在 `[main]` 中设置 `selection-target` 可指定完成鼠标选择时自动复制到哪里。支持 `"primary"`（默认，仅主选区）、`"clipboard"`（仅系统剪贴板）、`"both"`（两者）和 `"none"`（不自动复制）。修改设置不会清空已保存的内容，也不影响手动复制。

Termole 在终端内绘制确认浮层。读取剪贴板时通常在底部提示，打开链接、执行外部命令或粘贴可能执行命令的文本时会居中显示预览。默认选中 `No`。用 Tab 或方向键切换 `Yes` 和 `No`，按 Enter 提交，Esc 取消，也可以直接点击选项。长预览可用 Page Up、Page Down 或鼠标滚轮翻页。

`[security]` 下的 `osc52` 控制终端程序通过 OSC 52 访问纯文本剪贴板。默认 `"disabled"`，`"copy-enabled"` 允许程序写入，`"paste-enabled"` 允许程序请求读取，`"enabled"` 允许两个方向。只有焦点窗口处理请求，读取时需逐次确认，最多返回 64 KiB UTF-8 文本。`c` 对应 Windows 剪贴板，`p` 和 `s` 对应当前窗口的主选区。写入 `cp` 会更新两处，查询 `pc` 优先读取主选区，主选区没有数据时才请求读取 Windows 剪贴板。确认浮层显示本次读取的来源，拒绝后不会尝试其他来源。此设置不控制手动快捷键和脚本 API。切换到其他应用、重新应用权限或终端收到软重置（DECSTR）或硬重置（RIS）时，未完成的请求会被丢弃，正在等待的剪贴板确认浮层也会关闭。仓库随附的 ConPTY 已验证可转发 `cp` 写入和 `pc`、`sc` 查询。

搜索时，两种来源的文字都粘贴到搜索框。每个换行（CRLF、LF 或 CR）转换为一个空格，保留原有的连续空格。向终端粘贴时会过滤 ESC、BEL 和 Unicode C1 控制字符，保留制表符。粘贴含回车或换行的文本（包括末尾的单个换行）会先请求确认。开启括号粘贴模式时也会提示，同意后才发送带括号粘贴标记的内容。应用接管鼠标时，按住 Shift 再按中键可使用本地粘贴。

在 `config.toml` 中可以设置鼠标指针和备用屏幕滚动行为。

~~~toml
[mouse]
hide-when-typing = true
alternate-scroll-mode = true
~~~

`hide-when-typing` 默认关闭。启用后，在有焦点的终端里打字会隐藏内容区中的鼠标指针，移动鼠标、按下鼠标按钮或滚动滚轮即可恢复。重载配置关闭该选项也会恢复指针。

触屏单指轻点对应鼠标左键。按下后在 `touch.long-press-delay` 指定的时间内移动满一格会滚动，支持水平和垂直方向。超过时限后才开始移动会按住左键拖动。默认时限为 400 毫秒，可在 TOML 的 `[touch]` 下设置 `long-press-delay = 600`。操作沿用鼠标绑定，开启鼠标上报的应用也可接收。真实触屏尚未验收。

`alternate-scroll-mode` 默认开启。程序使用备用屏幕且未接管鼠标时，滚轮可发送上下方向键。此设置决定新会话的初始值和该会话硬复位后的默认值。程序可用 `CSI ? 1007 h` 开启、用 `CSI ? 1007 l` 关闭。重载配置保留现有会话的模式。

程序通过 DEC 47、1047 或 1049 从主屏幕进入备用屏幕时，备用屏幕从空白开始。已经在备用屏幕时重复进入会保留当前内容。返回主屏幕后，备用屏幕的 Sixel 图像和命令输出记录会被释放，主屏幕的内容仍然保留。

窗口初始网格为 80 列、24 行。按 Ctrl 加等号或减号键可放大或缩小字体，Ctrl+0 恢复默认字号，也可按住 Ctrl 滚动滚轮。默认调整字号时，浮动窗口会随字号一起缩放，行列数保持不变。

`[main]` 的 `font-size-adjustment` 控制每次缩放的步长，默认是 0.5 磅。可填正数（磅）、`"4px"`（4 个物理像素）或 `"7.5%"`（放大时乘以 1.075，缩小时除以 1.075）。步长适用于键盘和鼠标绑定。只修改步长并重载时，当前字号保持不变，新步长从下一次缩放开始生效。Ctrl+0 清除所有累计缩放量，恢复配置中的字号。

在 `[main]` 中可以配置普通浮动窗口的尺寸调整方式。最大化、全屏和系统贴靠窗口沿用 Windows 分配的大小。

- `resize-by-cells` 默认开启。拖动边框时，客户区按整行整列和配置的内边距取整。设为 `false` 可按像素调整。
- `resize-delay-ms` 默认为 100。连续拖动边框时先裁切原网格，停顿指定毫秒数后重排文字并通知子进程。松开边框立即提交最终尺寸。设为 0 可关闭延迟。
- `workers` 限制位图字形缩放和 10 位色深回退路径中 CPU 像素转换的并行度，包含窗口线程。默认按逻辑处理器数和图像大小自动选择。设为 0 或 1 时串行处理。小图直接在窗口线程处理。该选项不改变 Direct2D 的 GPU 绘制方式。
- `resize-keep-grid` 默认为 `true`。缩放字体或热重载改变单元格大小时，浮动窗口会随之调整以保留原有行列数。要保持窗口大小不变，请设为 `false`。

终端程序可发送 `CSI ? 2048 h` 开启尺寸报告，发送 `CSI ? 2048 l` 关闭。开启时以及网格行列数或单元格像素尺寸变化后，程序会从终端输入通道收到 `CSI 48 ; 行数 ; 列数 ; 高度 ; 宽度 t`。高度和宽度以像素计，不含窗口边框和内边距。拖动过程中按已提交的网格尺寸报告。在 Windows 控制台中读取这些字节时需启用虚拟终端输入。

用 `CSI ? 998 n` 单次查询窗口可见性，或用 `CSI ? 2033 h` 立即获取当前状态并订阅变化。返回 `CSI ? 999 ; 1 n` 表示窗口已显示且未最小化，即使被其他窗口遮挡也可能返回此值。`CSI ? 999 ; 2 n` 表示隐藏或最小化。`CSI ? 2033 l` 和终端硬复位会取消订阅。

Termole 部分支持 Kitty 文本宽度协议。以 BEL 或 ST 结尾的 `OSC 66 ; w=0 ; 文本` 按普通文本输出。指定 `w=1` 到 `w=7` 时，开启自动换行且行尾容不下指定宽度，文本会从下一行开始。宽度最多取一行的列数。普通选区从补位列开始时会包含完整的组合文本。矩形复制在每一行内单独处理组合文本。复制、搜索和脚本读取文本时会跳过补位单元，保留程序输出的空格。指定宽度的文本作为一个组合单元保存，绘制时按需横向压缩。每个会话最多保存 4096 种超过 25 个 UTF-8 字节的组合文本，硬复位会清空记录。达到上限后，已有内容仍可复用，新的长文本按自然宽度输出。单次文本提取时，若还原组合文本需要额外超过 64 MiB 的空间，提取会失败。暂不支持独立的字号缩放参数。包含控制字符、无效 UTF-8 或超过 4096 字节的 OSC 66 消息体会被忽略。

紧跟在字符后的 `CSI n b`（REP）会再输出该字符 `n` 次，省略次数或指定 0 时重复一次。单次重复次数以当前网格的行数乘以列数为上限，最多 65535 次。组合重音和 OSC 66 指定宽度的文本按完整单元重复。例如，`e` 加组合重音符 U+0301 后发送 `CSI 2 b`，三个字母都会带重音。

Termole 还会回答下列到达 VT 核心的查询。ConPTY 可能自行回答部分查询。

| 查询 | 返回内容 |
| --- | --- |
| `CSI 5 n`、`CSI 6 n` | 分别返回设备正常状态 `CSI 0 n` 和光标位置 `CSI 行 ; 列 R`。行列从 1 开始。启用原点模式后，行号相对滚动区域顶部计算 |
| `CSI c`、`CSI 0 c` | 主设备属性始终包含 VT220 类型（62）、ANSI 颜色（22）和矩形编辑（28）。启用 Sixel 时在 62 后加入 4。OSC 52 允许复制到剪贴板（`copy-enabled` 或 `enabled`）时在 28 后加入 52。两者均启用时返回 `CSI ? 62 ; 4 ; 22 ; 28 ; 52 c` |
| `CSI > c`、`CSI = c` | 二级设备属性返回 VT220 类型和构建版本号，主、次、补丁版本各至少两位。三级设备属性返回 `TERM` 的十六进制编码 `5445524d` |
| `CSI Ps $ p`、`CSI ? Ps $ p` | 查询 ANSI 或 DEC 私有模式。回复保留查询前缀，模式号后跟 `; 状态 $ y`。状态 0 表示未知，1 表示启用，2 表示禁用，3 和 4 表示固定启用和固定禁用 |
| `CSI 11 t` | 窗口可见时返回 `CSI 1 t`，隐藏或最小化时返回 `CSI 2 t` |
| `CSI 13 t`、`CSI 13 ; 2 t` | 与 foot 一样返回零坐标，不提供桌面位置 |
| `CSI 14 t` | 纯文本网格的像素高度和宽度 |
| `CSI 14 ; 2 t` | 客户区的像素高度和宽度，含内边距，不含系统边框 |
| `CSI 15 t` | 当前显示器的像素高度和宽度 |
| `CSI 16 t` | 单元格的像素高度和宽度 |
| `CSI 18 t` | 当前网格的行数和列数 |
| `CSI 19 t` | 当前显示器按单元格尺寸可容纳的完整行数和列数 |

无法获取显示器信息时，`CSI 15 t` 和 `CSI 19 t` 的两个尺寸值均返回 0。`CSI 18 t` 仍返回终端网格的实际行列数。

嵌套程序可用 `CSI 22 ; 2 t` 保存当前窗口标题，用 `CSI 23 ; 2 t` 恢复最近保存的标题。第二个参数也可省略或设为 0。每个会话最多保存 128 层，栈满时忽略新的保存请求，硬复位会清空标题栈。

对于到达 VT 核心的同步输出序列，`CSI ? 2026 h` 暂停常规网格绘制，`CSI ? 2026 l` 恢复绘制。终端复位、网格尺寸变化或等待约一秒后也会恢复。 兼容旧式 `DCS = 1 s ST` 和 `DCS = 2 s ST`，可与 DEC 2026 混用。

程序可用 `CSI 字符;上;左;下;右 $ x`（DECFRA）填充矩形，或用 `CSI 上;左;下;右 $ z`（DECERA）擦除矩形。行列从 1 开始，包含下边界和右边界。填充字符使用十进制编码，支持 32 到 125 和 160 到 255。两种操作都会清除对应区域内的 Sixel 像素。矩形编辑保留光标坐标和应用保存的光标位置。若上一字符刚写满行尾，普通字符、宽字符和组合字符仍会在下次输出时自动换行。行尾的 OSC 8 链接目标和 DECSCA 写保护也会保留。

`CSI 上;左;下;右;源页;目标行;目标列;目标页 $ v`（DECCRA）复制活动屏幕内的矩形文字和样式。仅支持第 1 页。源区域可与目标重叠，超出目标边界的部分会被裁掉。目标区域的 Sixel 像素会被清除，图片和原有 OSC 8 链接目标不会随文字复制。

`CSI 上;左;下;右;属性列表 $ r`（DECCARA）修改矩形内文字的粗体、下划线、闪烁和反色，分别用 `1`、`4`、`5`、`7` 开启，`22`、`24`、`25`、`27` 关闭，`0` 清除这四种属性。将末尾的 `r` 换成 `t`（DECRARA）可用开启编号反转对应属性，`0` 反转全部四种。属性编号用分号分隔，最多 12 项。未写入的空白单元在属性改变时会写入带样式的空格。修改样式时保留写保护和 OSC 8 链接目标。重写单元时无法恢复原链接的 `id`。若当前 OSC 8 内容超过 4096 字节或含控制字符，无法安全恢复链接时会跳过相关行的重写。

程序可发送 `CSI ! p`（DECSTR）软复位。Termole 返回主屏幕，恢复键盘、鼠标、输入法和滚动区域等交互状态，清除临时标题和 Sixel 图片，并保留主屏幕文字、回滚历史及调色板。复位会结束当前 OSC 8 链接，已有文字上的链接仍可使用。

程序可用 DECRQSS（`DCS $ q 查询项 ST`）读取滚动区域 `r`、文字属性 `m` 和光标样式 `空格 q`。XTGETTCAP（`DCS + q 能力名 ST`）支持用分号分隔多个十六进制编码的能力名，按顺序返回结果。当前源码在 libghostty 应答基础上补充 foot 1.28.0 的能力值，参数化字符串返回实际控制字节。`XF` 和 `bw` 为布尔项，`pairs` 为 65536，`query-os-name` 为 Windows，`name` 与已配置的 `TN` 一致。未知项返回 `DCS 0 + r 能力名 ST`。`TN` 取自会话启动时的 `TERM`，未设置或超过 128 字节时不提供该值。

方向键会跟随应用程序光标模式切换。方向键、功能键和编辑键由 libghostty-vt 编码。程序启用焦点报告（DEC 模式 1004）或恢复到启用状态时，窗口立即报告当前焦点，之后在获得或失去焦点时继续通知程序。有焦点时发送 `CSI I`，无焦点时发送 `CSI O`。

鼠标跟踪模式 1000（点击）、1002（按住按钮移动）和 1003（所有移动）互斥，以最后启用的模式为准。坐标编码可独立切换。SGR 1006 按单元格报告，SGR 1016 按像素报告，文本区左上角均为 `1;1`。关闭已被替换的模式不会中断当前报告。

传统单字节报告只覆盖前 223 行和前 223 列，超出范围的事件不发送。传统格式和 urxvt（1015）在释放时使用固定按钮码 3，SGR 保留按钮和修饰键。窗口失去键盘焦点时，发给程序的鼠标报告不包含 Shift、Alt 或 Ctrl 状态。

应用启用终端鼠标跟踪时，点击、移动和滚轮事件按应用请求的模式发送。按住 Shift 可临时使用本地选区和历史回滚。例如，

### 用内置 QuickJS 运行 TUI

从 v0.2.9 起，下载单文件 `termole.exe` 即可运行自己的 TUI 脚本。示例文件随源码提供，EXE 不内嵌业务脚本。请只运行可信脚本。

在仓库根目录打开 CMD，确保新版可执行文件已加入 PATH。

~~~cmd
termole --js examples\tui\hello.js
termole --pipe --borderless -W 40x6 --js examples\tui\confirm.js
echo %errorlevel%
chcp 65001 >nul
dir /b | termole --pipe --borderless -W 60x15 --js examples\tui\select.js
termole --borderless -W 80x24 -e cmd.exe
~~~

[hello.js](examples/tui/hello.js) 用 ANSI 设置颜色、隐藏光标，调整窗口后重新显示尺寸，Esc 退出。[select.js](examples/tui/select.js) 逐行读取 UTF-8 候选，使用上下键和 Enter 选取一行。CMD 的代码页影响 `dir` 的输出，中文文件名请使用 UTF-8。

PowerShell 可以直接接收 [confirm.js](examples/tui/confirm.js) 的选择结果。默认 No，Tab 或左右键切换，Enter 确认。Yes 返回 `yes` 和退出码 0，No 返回 `no` 和 1，Esc 不输出并返回 130。

~~~powershell
$result = termole --pipe --borderless -W 40x6 --js examples\tui\confirm.js
"选择 $result，退出码 $LASTEXITCODE"
~~~

`--js FILE` 将单个 UTF-8 文件作为终端程序执行，文件上限 1 MiB。它和外部命令、`-e`、`-H`、`-N` 互斥。脚本参数放在 `--` 后，例如 `termole --js menu.js -- one two`。`--script` 仍加载宿主配置扩展，两者使用独立的全局环境。TUI 脚本没有宿主 `termole.*` 接口、Node.js 或 DOM。`--borderless` 也可用于外部程序，Alt+F4 关闭窗口。

| 脚本接口 | 行为 |
| --- | --- |
| `tty.write(text)` | 将字符串送到本窗口 VT，支持 ANSI，不写入结果流 |
| `tty.size()`、`tty.width(text)` | 返回 `{cols, rows}`，或按终端码点宽度累计的列数 |
| `tty.onKey(fn)` | 回调收到可打印字符或键名，如 Left、Right、Up、Down、Tab、Enter、Escape、PageUp、PageDown、Home、End、Delete、Backspace |
| `tty.onMouse(fn)` | 回调收到 `{type, x, y}`，网格左上角为 (0, 0)。类型为 down、up、rightDown、rightUp、move、wheelUp、wheelDown |
| `tty.onResize(fn)` | 尺寸变化后传入新的 `{cols, rows}` |
| `stdin.onData(fn)`、`stdin.onEnd(fn)` | 顺序接收 UTF-8 文本块及 EOF。块可能只有一行的一部分。没有重定向输入时收到 EOF |
| `stdout.write(text)`、`stderr.write(text)` | `--pipe` 将 stdout 返回调用方，附加 `--stderr` 才单独返回诊断。未重定向的输出显示在本窗口。不会自动补换行 |
| `args`、`env` | 参数数组、会话环境快照 |
| `setTimeout`、`setInterval`、`clearTimeout`、`clearInterval` | 毫秒定时器，最多同时登记 64 个 |
| `exit(code)` | 提交整数退出码，当前回调仍会运行到结束。建议使用 `return exit(code)`，正常退出前排空已接受的输出 |

每类事件保留最后注册的回调。脚本应尽快交还控制权，单次执行有 2 秒预算。未注册继续交互的回调、输入已结束且没有待处理定时器时，脚本须显式退出。普通窗口关闭返回 130。脚本文件变动在下一次启动时读取。

#### 用脚本接管确认

把 [paste.js](examples/tui/paste.js) 复制到 `termole.toml` 同目录下的 `tui` 子目录，按需设置以下键。相对路径基于声明它的 TOML 文件所在目录。各场景独立选择，未配置的场景继续使用 Zig 自绘确认浮层。

~~~toml
[tui]
paste = "tui/paste.js"
# url = "tui/paste.js"
# launcher = "tui/paste.js"
# command = "tui/paste.js"
# clipboard = "tui/paste.js"
# primary = "tui/paste.js"
~~~

六个键依次对应多行粘贴、打开链接、URL 自定义启动器、正则外部命令、读取 Windows 剪贴板和读取主选区。脚本只能替换已触发的确认界面。OSC 52 仍受原来的授权策略和焦点检查限制。

宿主在同一进程内打开属于当前终端的无边框窗口，通过 stdin 发送一份 UTF-8 JSON 后结束输入。脚本可以像独立启动时一样累积数据并在 `stdin.onEnd` 解析。

~~~json
{"type":"paste","title":"Paste text that may run commands?","preview":"echo Hello\necho World","lines":2,"bytes":21}
~~~

`preview` 将 CRLF、CR 统一为 LF，将其他控制字符转换为可见符号或替代字符。`bytes` 是预览正文的 UTF-8 字节数，`lines` 为 LF 数加一，空预览为零。读取剪贴板或主选区的授权请求始终使用空预览。示例支持方向键、Tab、Enter、Esc、鼠标点击、滚轮和翻页。

**只配置你信任的脚本。** 脚本有权直接批准请求。宿主只接受脚本正常完成的显式 `exit(0)`，忽略脚本输出，批准后使用原来的快照。拒绝、取消、异常、关闭、其他退出码均不授权。文件缺失或编译失败时改用原生浮层，执行开始后出错不会再次询问。

### 在终端中使用外部管道

交互式 Shell 使用 `termole -e pwsh.exe`。即使调用方重定向标准流，Shell 仍连接终端。只有显式指定 `--pipe` 才把调用方的输入和输出交给程序。必须指定程序，不能与 `-H` 或 `-N` 合用。`--stderr` 仅可配合 `--pipe`。程序名可以直接写在选项后，也可用 `-e` 或 `--` 引出。

将 `fzf.exe` 加入 PATH，在下载的 `termole.exe` 所在目录执行以下命令，选择后按 Enter。默认 CMD 直接显示结果。

~~~cmd
(for /L %i in (1,1,100) do @echo %i) | .\termole.exe --pipe -e fzf.exe
~~~

也可在 CMD 输入 `powershell`，再在 PowerShell 中取得选择结果和退出码。

~~~powershell
$result = 1..1000 | .\termole.exe --pipe -W 60x15 -T "选择数字" -e fzf.exe --layout=reverse
"你选择了：$result"
"退出码：$LASTEXITCODE"
~~~

开发管道任务时，用 `stdin` 读取调用方输入，用 `stdout` 返回原始字节。调用方可以边写边读，关闭输入后仍可继续接收结果。程序可通过 `CONIN$` 读取窗口按键，默认用 `stderr` 绘制界面。若使用 `--pipe --stderr -e PROGRAM` 将程序的 `stderr` 也重定向给调用方，请改用 `CONOUT$` 绘制界面。Termole 自身的诊断写入调用方的 `stderr`。

管道任务等待用户确认打开链接、运行外部命令、粘贴多行文本或读取剪贴板时，如果调用方或任务退出，窗口会自动取消确认并关闭。任务正常退出时，调用方仍取得任务的退出状态。

热重载成功后，窗口会取消旧配置下待确认的操作，保留当前会话。仅准备或取消重载时，原确认浮层仍然有效。

即使系统菜单已打开或正在用键盘移动窗口，关闭窗口或退出调用方也会终止任务。使用 Server 时，如果连接该窗口的客户端进程退出，Server 会清理对应的管道任务，原调用方可以继续运行。

程序退出时窗口自动关闭，调用方取得程序的退出状态。关闭窗口或退出调用方会结束该任务，其他托管窗口继续运行。

滚轮默认每格滚动三行。高精度滚轮按 `scrollback.multiplier` 累积到一行就滚动，默认每 40 个 Windows 滚轮单位滚动一行。备用屏幕上的方向键滚动也遵循此规则。应用接管鼠标后，每 120 个单位发送一次滚轮报告。切换修饰键或滚动目标时清除该轴的余量。

在主屏幕上，Shift+Page Up 和 Shift+Page Down 按页浏览历史。进入备用屏幕后，普通输入状态下的翻页、半页、逐行和跳到历史首尾的回滚快捷键会交给当前程序处理。搜索框、链接模式和鼠标滚轮仍按各自的规则处理。输入文字会回到底部。Shell 输出 OSC 133 提示符标记时，在主屏幕可用 Ctrl+Shift+Z 和 Ctrl+Shift+X 跳到上一个或下一个提示符。备用屏幕的普通输入状态会将这两个快捷键及其重绑按键交给当前程序。

`[scrollback]` 下的 `lines` 指定新会话的历史容量，默认 1000 个物理行，活动屏幕另计。设为 0 可关闭历史，仍能读取活动屏幕。libghostty-vt 按整页回收历史，实际保留行数会随列宽和内容变化。也可以在启动脚本里使用 `termole.set("scrollback.lines", 5000)`。热重载不会裁剪已有会话的历史或改变其容量。

浏览历史时，窗口右侧默认显示一个随滚动位置移动的色块。回到底部后色块消失。以下设置支持热重载。

- `scrollback.indicator-position` 默认为 `"relative"`，也可以设为 `"fixed"` 固定在右上方，或 `"none"` 隐藏。
- `scrollback.indicator-format` 默认为空字符串。`"percentage"` 显示从历史顶部算起的百分比，`"line"` 显示当前视口首行在保留内容中的行号（从 1 开始）。其他单行字符串按原文显示。
- `colors.scrollback-indicator` 按文字、背景的顺序指定两个六位十六进制颜色，默认使用调色板的 `regular0` 和 `bright4`。
- `colors.cursor` 依次指定块状光标内的文字颜色和光标颜色。默认反转所在单元格的前景和背景。竖线、下划线及空心光标使用第二个颜色。终端收到 OSC 12 时临时覆盖光标颜色，收到 OSC 112 后恢复。
  在本机 Windows 11 的 ConPTY 下，重置时需保留空参数前的分号。PowerShell 7 可运行 ``[Console]::Write("`e]112;`a")``。省略分号时，光标仍显示覆盖色。
- `colors.jump-labels` 依次指定链接和正则匹配跳转标签的文字、背景颜色，默认使用 `regular0` 和 `regular3`。这些颜色也可在 `[colors-dark]` 和 `[colors-light]` 中分别设置。

按 Ctrl+Shift+U 进入 Unicode 输入模式，直接键入最多六位十六进制码点，再按 Enter 或空格确认。例如输入 `1F60D` 得到 😍。输入时 `U+` 提示框保留前导零，使用搜索匹配配色。当前值是代理码点或超过 `10FFFF` 时，提示框改用搜索未匹配配色。Backspace 删除上一位，Esc、Q、Ctrl+C、Ctrl+D 或 Ctrl+G 取消。空输入、代理码点及超过 `10FFFF` 的值不会发送。搜索时字符写入搜索框。

按 Ctrl+Shift+R 或从窗口系统菜单选择 Find，输入要查找的文字。窗口内的搜索框和标题栏显示当前匹配序号和总数，序号 1 对应最新匹配。搜索框用 `│` 标记插入位置，长查询随插入位置横向滚动。当前匹配靠近窗口底部时，搜索框移到顶部。按 Enter 保留选区，将匹配文本保存到窗口主选区，随后可用 Shift+Insert 粘贴。按 Esc 取消搜索并返回原来的浏览位置。 搜索期间调整窗口大小后，取消搜索会回到原视口左上角文字所在的行。如果该行已被回滚历史淘汰，则回到最早保留的行。若从底部开始搜索，取消后继续跟随最新输出。

查询包含大写字母时区分大小写。例如 `Foo` 只匹配 `Foo`，`foo` 也匹配 `FOO`。含有可变大小写的非 ASCII 小写字母时，使用 ICU 的 Unicode 简单大小写折叠，例如 `été` 可匹配 `ÉTÉ`。选区和复制结果保留原文。自动折行不会打断匹配。

智能大小写搜索最多缓存 65,536 个匹配位置。搜索期间，窗口将连续输出、网格重排或历史容量变化触发的刷新合并到约 150 毫秒一次。按 Enter 时会立即复核匹配，若已无匹配则保留原主选区。超过上限时优先保留当前匹配附近的结果，首尾仍可循环跳转，移出缓存范围时再扫描。可用 `zig build bench-search -Doptimize=ReleaseFast` 在 80 列、10,000 行的固定输入上（包括 16 万个匹配项的密集场景）分别测量首次搜索和连续五次跳转的耗时，不含窗口绘制。

搜索框按 Windows 11 系统 ICU 划分的字素簇移动光标和删除文字。例如 `👩🏽‍💻`、`🇨🇳` 和带组合重音的字母各按一次退格即可删除。查询最多容纳 4096 个 UTF-8 字节，超过上限的单次插入会被整体忽略。

`colors.search-box-match` 设置空查询或有匹配时的文字和背景颜色，默认使用 `regular0` 和 `regular3`。`colors.search-box-no-match` 设置找不到匹配时的颜色，默认使用 `regular0` 和 `regular1`。两者均可按明暗主题分别配置。

可在 `[search-bindings]` 中单独改键，例如 `find-prev = "Control+r F3"`。写法与 `[key-bindings]` 相同，搜索期间优先匹配搜索动作。每项替换该动作的所有默认按键，`"none"` 可解除绑定。

| 搜索动作 | 默认快捷键 |
| --- | --- |
| 取消 `cancel`、确认 `commit` | Esc、Ctrl+G 或 Ctrl+C 取消，Enter 确认 |
| 较早 `find-prev`、较新 `find-next` | Ctrl+R、Ctrl+S |
| 按字符移动 `cursor-left`、`cursor-right` | ← 或 Ctrl+B、→ 或 Ctrl+F |
| 按词移动 `cursor-left-word`、`cursor-right-word` | Ctrl+← 或 Alt+B、Ctrl+→ 或 Alt+F |
| 开头 `cursor-home`、末尾 `cursor-end` | Home 或 Ctrl+A、End 或 Ctrl+E |
| 删除前后字符 `delete-prev`、`delete-next` | Backspace、Delete |
| 删除前后单词 `delete-prev-word`、`delete-next-word` | Ctrl+Backspace 或 Alt+Backspace、Ctrl+Delete 或 Alt+D |
| 删除到开头 `delete-to-start`、末尾 `delete-to-end` | Ctrl+U、Ctrl+K |
| 剪贴板粘贴 `clipboard-paste` | Ctrl+V、Ctrl+Y 或 Ctrl+Shift+V |
| 主选区粘贴 `primary-paste` | Shift+Insert |
| 上下翻页 `scrollback-up-page`、`scrollback-down-page` | Shift+Page Up、Shift+Page Down |

搜索时也可以单独绑定 `unicode-input` 和下列回滚动作。未单独配置时仍可用同名全局快捷键。显式改键或设为 `"none"` 会在搜索时替换同名全局绑定。例如在 `[search-bindings]` 中写入 `scrollback-up-half-page = "Alt+Page_Up"`，即可保持搜索框打开并向上滚动半页。

搜索框为空时，Ctrl+R 或 Ctrl+S 会恢复该窗口上次提交或取消的非空搜索词，并按相应方向查找。关闭窗口后不保留搜索词。

找到匹配后，可以把相邻的终端文字加入搜索词。向前扩展从选区左端开始，向后扩展从右端开始。自动折行会拼接，显式换行保留在搜索词中，标题栏用 ↵ 表示。扩展后仍可按 Ctrl+R 或 Ctrl+S 查找其他匹配。

逐字符扩展会跨过行末未写入的空位和空行，程序输出的空格仍算一个字符。按词扩展会跳过宽字符自动折行时留下的补位列。双击选词、按词拖选和搜索扩展都按指定列宽组合文本的首字符判断单词边界，选取整个组合。

按词向左扩展时，紧邻的连续分隔符或空格单独算一组。向右扩展时还会带上紧随其后的单词。例如在 `one::two  three` 中搜索 `two`，向左扩展一次得到 `::two`，再向右扩展一次得到 `::two  three`。

扩展时保留已输入的大小写。例如用 `foo` 匹配 `xFoo`，向左扩展一个字符后查询为 `xfoo`，仍能匹配 `xfoo` 和 `xFoo`。复制选区保留屏幕原文。插入光标位于查询开头或末尾时会跟随该边界，位于中间时留在原来的字符之间。

| 扩展范围 | 向左或向上 | 向右或向下 |
| --- | --- | --- |
| 一个字符 | Shift+← `extend-backward-char` | Shift+→ `extend-char` |
| 到词边界，使用 `word-delimiters` | Ctrl+Shift+← `extend-backward-to-word-boundary` | Ctrl+Shift+→ 或 Ctrl+W `extend-to-word-boundary` |
| 仅以空白分词 | 默认未绑定 `extend-backward-to-next-whitespace` | Ctrl+Shift+W `extend-to-next-whitespace` |
| 到相邻屏幕行的同一列 | Shift+↑ `extend-line-up` | Shift+↓ `extend-line-down` |

### 加载和重载 TOML 配置

从 v0.2.6 起优先使用 XDG 目录。用 `termole -C` 检查配置。

- 显式 `-c FILE` 优先。未指定时读取 `$XDG_CONFIG_HOME/termole/termole.toml`，未设置有效的根目录时读取 `~/.config/termole/termole.toml`。仅当这个文件不存在时兼容读取旧的 `%APPDATA%\Termole\termole.toml`。都不存在时使用内置设置。文件有误会报错，不会继续回退。
- 内嵌 ConPTY 缓存使用 `$XDG_CACHE_HOME/termole/conpty-1.25.261109001`，默认在 `~/.cache/termole/` 下。缓存要求本地盘符路径，不可用时回退到系统 ConPTY。
- `~` 优先取 `HOME`，其次取 `USERPROFILE`。目录环境变量必须是绝对路径，空值和相对路径会被忽略。托管窗口使用 Server 的目录环境，`-E` 只影响子进程。不会搜索当前目录或自动执行旁边的 `init.js`。

使用 `-c FILE`、`--config FILE` 或 `--config=FILE` 可直接指定入口文件，跳过默认查找。v0.2.1 需要显式指定配置。窗口启动时已加载的文件在重载时若被删除，重载失败并保留生效中的配置。首次创建默认文件后请新开窗口。

将以下内容保存为 UTF-8 编码的 `termole.toml`。

~~~toml
[main]
shell = "cmd.exe /d"
login-shell = false
font = "Consolas:size=15"
font-size-adjustment = 0.5
title = "Termole"
locked-title = false
initial-window-size-chars = "100x30"
initial-window-mode = "windowed"
bold-text-in-bright = "palette-based"
box-drawings-uses-font-glyphs = false

[tweak]
dim-amount = 1.5
bold-text-in-bright-amount = 1.3
box-drawing-base-thickness = 0.04
box-drawing-solid-shades = true
grapheme-shaping = true
grapheme-width-method = "double-width"
overflowing-glyphs = true
render-timer = "none"
surface-bit-depth = "auto"
damage-whole-window = false
scaling-filter = "lanczos3"
delayed-render-lower = 500000
delayed-render-upper = 8333333

[colors]
foreground = "f7e390"
background = "173320"
regular1 = "cc4444"
dim1 = "883333"
bright1 = "ff7777"
dim-blend-towards = "black"
bright4 = "7398ff"
200 = "cc66aa"
selection-foreground = "ffffff"
selection-background = "265b98"
cursor = "102040 f7e390"
jump-labels = "141414 ffd34b"
search-box-match = "102030 8ce8bc"
search-box-no-match = "ffffff b32640"
scrollback-indicator = "102040 ffc036"

[scrollback]
lines = 1000
multiplier = 3.0
indicator-position = "relative"
indicator-format = "percentage"

[cursor]
style = "block"
unfocused-style = "hollow"
blink = true
blink-rate = 500
beam-thickness = 1.5
underline-thickness = "2px"

[key-bindings]
clipboard-paste = "Control+Shift+v"
primary-paste = "Shift+Insert"
scrollback-home = "Control+Home"
scrollback-end = "Control+End"
maximize = "F11"
~~~

运行 `.\zig-out\bin\termole.exe --config .\termole.toml`。可在文件名后追加 `-- powershell.exe -NoProfile` 覆盖默认 Shell。

用 `termole -h` 或 `termole --help` 查看命令行选项。用 `termole -v` 或 `termole --version` 将构建版本写到标准输出后退出。这些命令不加载用户配置或脚本。

用 `-C` 或 `--check-config` 在打开窗口前检查配置。以下命令读取文件，临时修改字体和回滚行数，再检查合并后的设置和快捷键。

~~~powershell
.\zig-out\bin\termole.exe -C -c .\termole.toml -o 'font=Consolas:size=15' --override=scrollback.lines=5000
$LASTEXITCODE
~~~

检查成功返回 0，配置加载或校验失败返回 230，命令用法错误返回 2。检查模式不能与 `--client` 或子进程命令合用，也不测试实际渲染。**如果指定了 `--script`，检查时会执行该脚本，可能产生外部副作用。请只使用可信脚本。**

脚本初始化或回调失败时，`stderr` 中的 `ScriptEvaluation` 会附上可用的异常消息。消息按 UTF-8 边界截短，换行和终端控制字符替换为空格。托管窗口的回调异常发给对应的 `--client`。避免在异常消息里包含密钥等敏感信息。

`-o` 和 `--override` 接受 `[表名.]键=值`，省略表名时使用 `main`。含空格的参数在 PowerShell 中可整体加单引号。文件和脚本加载完成后，按命令行顺序应用覆盖项，同一设置以后者为准。窗口尺寸、模式和工作目录的专用参数优先。重载时会重新应用覆盖项，通过 `spawn-terminal` 打开的新窗口也会继承这些覆盖项。

要复用配色或快捷键，可在已有的 `[main]` 中加入 `include`。它接受单个路径或路径数组。使用 Windows 绝对路径，或用 `~/` 指向宿主进程的主目录。TOML 单引号字符串中的反斜杠无需转义。

~~~toml
[main]
include = ['~/termole/base.toml', 'D:\Themes\night.toml']

[colors]
background = "102040"
~~~

先按数组顺序加载文件，后面的同名设置覆盖前面的。当前文件的设置最后应用，与 `include` 在文件中的位置无关。示例中的背景色始终覆盖两个引入文件中的背景色。之后仍可用启动脚本和 CLI 覆盖。

脚本和命令行也接受单个路径或路径数组。脚本在调用处应用整组文件，命令行按 `-o` 的顺序应用。若其中一个文件读取或解析失败，脚本可以捕获异常，继续使用调用前的设置。整组文件及其嵌套引用共用一次加载的文件数和大小限制。

~~~js
termole.set("main.include", ["~/termole/base.toml", "D:/Themes/night.toml"]);
~~~

~~~powershell
.\zig-out\bin\termole.exe -C -o "main.include=['~/termole/base.toml', 'D:/Themes/night.toml']"
~~~

文件可以嵌套引入。每次加载含入口文件在内最多 16 层、128 个文件，单个文件最多 1 MiB，合计最多 8 MiB。重复引入按次数计算。重载会重新读取所有引入文件。文件缺失、循环引用或配置无效都会使本次 TOML 加载失败，已运行的窗口继续使用原配置。


### 子进程环境变量

通过 `[environment]` 为新会话和外部程序设置环境变量。变量名在 Windows 上不区分大小写，值为字符串，允许空字符串。用 `[main]` 下的 `term` 设置 `TERM`，未设置时继承宿主的值。

所有终端 的新 ConPTY 会话默认设置 `COLORTERM=truecolor`，并把 `PWD` 设为启动工作目录的绝对路径。为避免程序误认外层终端，会话会移除继承的终端标识和控制通道变量，例如 `WT_SESSION`、`TERM_PROGRAM`、`KITTY_WINDOW_ID` 和 `WEZTERM_PANE`。显式的 `[environment]` 设置优先。脚本和管道通过标准流启动的外部程序沿用宿主环境和窗口配置。

~~~toml
[main]
term = "xterm-256color"

[environment]
PROJECT_LABEL = "项目 A"
EDITOR = "notepad.exe"
~~~

独立模式以 Termole 进程环境为基础，托管模式默认以 Server 进程环境为基础，使用 `-E` 时改用客户端环境。每次启动子进程时单独合并该窗口的设置。其他窗口和宿主自身的环境不变。配置重载不会修改已运行的 Shell 或管道任务。

脚本可以调用 `termole.set("environment.PROJECT_LABEL", "项目 B")` 覆盖设置。同一回调中随后调用的 `termole.run` 会使用新值。管道动作、铃声命令和正则启动命令也使用当前窗口的环境设置。

终端可显示子进程输出的 Sixel 图像。`[tweak]` 下的 `sixel` 默认为 `true`，关闭后会清除已显示的图像。`[colors]` 下的 `sixel0` 到 `sixel15` 设置初始调色板。不透明图像的空白像素优先使用显式配置的背景色，否则使用建立图像时的 0 号颜色。透明模式（P2=1）保留下层内容。单条图像序列最多 8 MiB，单边最多 10000 像素。每个会话最多保留 256 张图像，共计最多 16777216 像素，超过容量时优先移除最早的图像。

默认每张 Sixel 图像使用独立调色板。程序可用 `CSI ? 1070 l` 在当前会话内共享颜色，用 `CSI ? 1070 h` 切回独立调色板，也可用 `s` 和 `r` 保存和恢复该模式。`XTSMGRAPHICS` 支持查询、重置和设置颜色寄存器数量（2 到 1024）及图像宽高上限。`CSI ? 2 ; 1 S` 返回当前网格可用的像素尺寸，受宽高上限约束。单张图像仍受总像素预算限制。

Sixel 默认从当前光标绘制，跨越滚动区底部时向上滚动。绘图结束后，光标位于最后绘制行的起始列。`CSI ? 8452 h` 将光标移到图像右侧，最远到最后一列。`CSI ? 80 h` 改为从屏幕左上角绘图，保持原光标位置且不滚动。两种模式均可用 `l` 关闭、`s` 保存、`r` 恢复。

### 新窗口和启动配置

按 Ctrl+Shift+N 打开新终端。新窗口重新读取相同的配置和脚本，启动配置中的 Shell，不会重跑原窗口命令或管道任务。独立模式创建新进程，托管模式连接原 Server。关闭原窗口不影响新会话。

如果 Shell 用 OSC 7 报告了可访问的本机目录，例如 `file:///D:/Projects/my%20app`，新窗口优先从该目录启动。主机名可留空、写 `localhost` 或本机计算机名。没有有效报告时，沿用原来的工作目录启动参数和配置。

新会话默认继承调用方的工作目录。可在 `[main]` 下设置 `working-directory = 'D:\Projects'`，也可在脚本中调用 `termole.set('main.working-directory', 'src')`。命令行参数 `--working-directory DIR`（简写 `-D DIR`）优先级最高，放在 `-e` 或 `--` 之前。相对路径以启动 Termole 时的工作目录为基准。重载不会改变已有会话的工作目录。 托管窗口在脚本回调中修改 `main.working-directory` 时，相对路径始终以客户端启动目录为基准。同一回调中随后调用的 `termole.run` 会使用新目录，已经运行的程序不受影响。

保存修改后按 Ctrl+Shift+F5，或从窗口系统菜单选择 Reload config。字体、调色板、默认颜色、选区颜色、滚轮倍率和快捷键随重载更新，当前 Shell 和会话继续运行。配置解析或校验失败时保留原设置，诊断写入标准错误。

Zig 版也支持从另一个终端执行 `termole reload PID`。请将 `PID` 换成目标独立窗口的 `termole.exe` 进程号，可在任务管理器的“详细信息”中查看。目标窗口会重新读取启动时指定的配置和脚本。成功返回 0，找不到目标、未指定配置源或加载失败返回 1，参数错误返回 2。等待超过 5 秒时调用方无法确认结果，目标窗口仍可能完成重载。

所有终端默认使用 80 列、24 行，包括带 `--pipe` 的窗口。可通过配置、脚本或 `-W`、`-w` 指定初始尺寸。`[main]` 中的 `initial-window-size-chars` 指定列数和行数，也可换成 `initial-window-size-pixels = "960x540"` 指定客户区宽高，两项不能同时使用。像素尺寸以 96 DPI 为基准，随显示器缩放，包含内边距，不含系统边框和标题栏。重载不会调整现有窗口的初始尺寸。

Windows 11 原生窗口支持以下 `[csd]` 设置。颜色使用六位 RGB，分别请求设置标题栏背景、标题栏文字和窗口边框。按钮图标和悬停效果由系统绘制。省略颜色时沿用系统默认值，重载时移除颜色设置可恢复默认值。双击标题栏默认会切换最大化状态，设为 `false` 后仍可使用最大化按钮。

~~~toml
[csd]
preferred = "server"
hide-when-maximized = true
color = "123456"
button-color = "abcdef"
border-color = "112233"
border-width = 2
double-click-to-maximize = false
~~~

`preferred` 默认为 `"server"`。`"server"` 和 `"client"` 默认使用 Windows 原生窗口装饰。`"none"` 隐藏标题栏和边框，也会移除用于拖动和调整大小的系统边缘。若只想在最大化时隐藏标题栏，可设置 `hide-when-maximized = true`，默认关闭。

在同一 `[csd]` 分区加入以下任意一项，Termole 会自行绘制标题栏。标题栏高度 `size` 和按钮宽度 `button-width` 默认均为 26，按 96 DPI 的逻辑像素计。`size = 0` 隐藏标题栏并保留边框，`button-width = 0` 隐藏三个按钮。按钮背景色默认依次取 `regular4`、`regular2` 和 `regular1`。

~~~toml
size = 30
font = "Segoe UI:weight=bold, Microsoft YaHei UI"
button-width = 36
button-minimize-color = "30568a"
button-maximize-color = "30704a"
button-close-color = "a83242"
~~~

`font` 按顺序列出标题字体，省略或全部未安装时使用终端主字体列表。标题字号取缩放后标题栏高度的一半并四舍五入，忽略字体项中的 `:size` 和 `:pixelsize`，不随终端文字缩放。也可用 `termole.set("csd.font", "Segoe UI:weight=bold")` 动态修改。

`border-width` 默认为 0。Windows 由系统控制原生外框的宽度，Termole 在客户区四边额外绘制指定宽度的边框，按 96 DPI 的逻辑像素计，位于文字内边距之外。颜色依次取 `border-color`、`color` 和当前终端前景色。全屏、`preferred = "none"` 或最大化且启用 `hide-when-maximized` 时不绘制，也不占用网格空间。

已验证配置解析、字体回退、自绘标题栏离屏像素、按钮命中范围和移出取消操作。实际桌面外观及拖动仍待验收。

命令行可在 `-e` 或 `--` 前使用 `-W 100x30`（`--window-size-chars`）或 `-w 960x540`（`--window-size-pixels`）覆盖文件和脚本设置。大小写有区别。

`-f`（`--font`）、`-t`（`--term`）和 `-T`（`--title`）分别设置字体、子进程的 `TERM` 和初始标题。这些选项优先于同名的 `-o` 设置。要阻止程序更改标题，可加上 `-o locked-title=yes`。

用 `-a Termole.Work` 或 `--app-id=Termole.Work` 设置当前窗口的 Windows 任务栏分组标识，也可在 `[main]` 中写 `app-id = "Termole.Work"`。`--class` 是 `--app-id` 的别名。命令行专用选项优先于 `-o app-id=...`。标识不能为空，不含空格或控制字符，最长 128 个 UTF-16 代码单元。同一 Server 下的窗口可使用不同标识。未设置时沿用 Windows 默认分组。

终端程序可发送 `OSC 176 ; Termole.Work ST` 临时覆盖当前窗口的分组标识。覆盖保留到程序发送 `OSC 176 ; ST` 或终端硬复位，随后恢复最近一次成功加载的配置值。无效标识和 `?` 查询会被忽略。由于终端输出可以改变分组，请勿用它判断程序身份。

普通终端可直接在选项后写程序名和参数，例如 `termole -T "Build log" zig build` 或 `termole --client PID cmd.exe /d /c dir`。程序名之后的参数原样交给子进程。程序名为 `reload` 或以 `-` 开头时，请用 `--` 或 `-e` 明确程序名。

普通终端可用 `-e` 代替 `--` 引出命令。例如 `termole -H -T "Build log" -e zig build` 会在构建结束后保留窗口，关窗时返回构建进程的退出码。`-H`（`--hold`）也适用于 `--client PID` 启动的普通终端。管道窗口随程序退出关闭，使用该选项会返回参数错误。

`-L`（`--login-shell`）或 `[main]` 下的 `login-shell = true` 会给普通终端启动的程序名（`argv[0]`）加上 `-` 前缀，后续参数保持原样。该选项也作用于 `--` 或 `-e` 后指定的程序。只有识别这种约定的 Shell 才会进入登录模式。可执行文件路径包含空格时，请用双引号括起路径。默认关闭，不影响管道任务。

`-d`（`--log-level`）控制 Termole 写入调用方 `stderr` 的日志。默认 `warning` 包含警告和错误，`info` 还会报告配置检查成功和会话启动，`error` 只保留错误，`none` 关闭日志。参数用法错误仍会显示帮助。`--log-colorize=auto` 仅在 `stderr` 已启用虚拟终端处理且调用方的 `NO_COLOR` 环境变量未设置或为空时着色，`-lalways` 强制着色，`-lnever` 关闭着色。单独使用 `-l` 等同于 `auto`。

当调用方用管道接收 `stderr` 时，Termole 在后台写入自身的日志。请持续读取管道。待写日志达到 256 KiB 后，放不下的新日志会被丢弃。退出时最多等待 250 毫秒排空队列，随后取消未完成的写入。这些限制不作用于 管道子程序的标准流。

每个 `--client PID` 请求独立设置日志。日志选项不改变退出码、结果流或 `--pipe --stderr` 转发的子进程输出。Windows 版只使用标准错误流，Server 接受 `-S`（`--log-no-syslog`）。

`initial-window-mode` 支持 `windowed`（默认）、`maximized` 和 `fullscreen`。命令行用 `-m`（`--maximized`）最大化启动，用 `-F`（`--fullscreen`）全屏启动，同时指定时取最后一个。按 Ctrl+Shift+F11 切换全屏，退出后恢复之前的窗口位置和大小，或恢复最大化状态。重载启动模式不会改变当前窗口。

`[main]` 的 `font` 支持按优先顺序列出最多 8 个系统字体族，例如 `font = "Consolas, Microsoft YaHei, Segoe UI Emoji:size=15"`。末尾的 `size` 以磅为单位（4 到 96），也可换成 `pixelsize` 指定像素字号（1 到 128）。每个字体只能选一种字号单位。只有列表末尾带参数时，参数适用于整组字体。Termole 跳过未安装的字体，使用第一个能显示数字 0 的字体测量列宽、行高和基线。建议将等宽字体放在首位。找不到合适的主字体时使用 Consolas。

如果要单独调整回退字体，请在第一个字体后也写上字号，例如 `font = "Consolas:size=12, Microsoft YaHei:size=11, Segoe UI Emoji:pixelsize=15"`。此时各项单独解析，省略字号的字体沿用网格主字体的字号。`font-bold`、`font-italic` 和 `font-bold-italic` 也支持逐项设置字号、`weight=bold` 和 `slant=italic`。

默认检查实际选中的主字体。若常用拉丁字母的前进宽度不一致，Termole 会向调用方的标准错误输出警告，仍然使用该字体。可在 `[tweak]` 中设置 `font-monospace-warn = false` 关闭检查。

`[main]` 中的 `dpi-aware` 默认关闭。此时两种字号都跟随 Windows 显示缩放比例。例如在 150% 缩放下，`size=12` 和 `pixelsize=16` 对应的字号均为 24 像素。

启用 `dpi-aware = true` 后，`size` 按显示器报告的物理 DPI 换算，`pixelsize` 使用固定物理像素。无法获取有效物理 DPI 时，磅值回退到 Windows 缩放比例。窗口内边距和初始窗口像素尺寸始终随 Windows 缩放。常规字体、粗体、斜体和粗斜体可以各自选择字号单位。例如要将常规字体固定为 20 像素，可使用以下设置。

~~~toml
[main]
dpi-aware = true
font = "Consolas:pixelsize=20"
~~~

Termole 默认启用字符簇模式（DEC 2027）。遇到组合重音或连接符表情时，按顺序查找能覆盖整个字符簇中可见码位的字体，连接符和变体选择符由 DirectWrite 排版。候选字体均不匹配时使用系统回退。应用可以用 `CSI ? 2027 l` 关闭字符簇模式。若程序已把字符转换成问号，请检查程序的输出编码。

当前源码支持为单个字体指定 OpenType 特性。例如 `font = "Calibri:fontfeatures=onum, Consolas:fontfeatures=ss01:fontfeatures=cv01=1"`。每项使用 4 个 ASCII 字母或数字作为标签，省略参数时取 1，设为 0 可关闭。每个字体最多 16 个不同标签，重复标签采用最后一次设置。实际效果取决于所选字体，终端仍按字符网格排版。字体列表只有末项带选项时，沿用整组共享选项的规则。

常规字体和回退字体均可设置字重和倾斜，例如 `font = "Consolas:weight=medium:size=12, Courier New:weight=regular:slant=oblique"`。`weight` 支持 `thin`、`extralight`、`light`、`semilight`、`regular`、`medium`、`semibold`、`bold`、`extrabold`、`black` 和 `extrablack`。`slant` 支持 `roman`、`oblique` 和 `italic`。DirectWrite 会匹配可用字形，字体没有对应字重时，相邻设置可能显示相同。

字体参数 `antialias` 默认为 `true`。例如 `font = "Consolas:antialias=false, Segoe UI Emoji:antialias=true"` 可关闭 Consolas 的文字抗锯齿，同时保留回退字体的平滑边缘。自动生成的变体继承各自字体的设置。关闭抗锯齿后，该字体不经过灰度蒙版的伽马校正。

Termole 使用 Direct2D 绘制彩色 Emoji。可以将 `Segoe UI Emoji` 加入回退列表，也可以让 Windows 自动匹配。彩色字体和需要系统回退的部分符号由 Direct2D 直接混合，跳过 Termole 的灰度蒙版，以保留字形自带的颜色。实际字形取决于已安装字体和 Windows 的支持。 对带有变体选择符的字符，`U+FE0E` 优先使用文字样式，`U+FE0F` 优先使用彩色样式。例如 `❤︎` 和 `❤️` 可以在同一行显示为不同样式。

自动生成粗体时，低于 `bold` 的字重提升到 `bold`，更重的字重保持原值。自动生成斜体时，已有倾斜样式保持原值。

默认使用常规字体的粗体、斜体和粗斜体变体。可在 `[main]` 分别指定字体列表，也可以通过 `termole.set` 修改相同设置。下面的例子让粗体文字用常规字形显示，另外两种样式使用 Courier New。

~~~toml
[main]
font = "Consolas, Microsoft YaHei, Segoe UI Emoji:size=15"
font-bold = "Consolas, Microsoft YaHei, Segoe UI Emoji"
font-italic = "Courier New:size=13:slant=italic"
font-bold-italic = "Courier New:size=13:weight=bold:slant=italic"
~~~

显式指定样式字体时，省略字号会继承常规字号，省略字重或倾斜选项会使用正常字形。指定的样式字体均未安装时恢复默认变体。所有样式共用常规字体的网格与基线。只重载样式字体不会改变行列数。修改常规字体时，浮动窗口默认调整外框以保留行列数。设置 `resize-keep-grid=false` 后，窗口外框保持不变，终端行列数和鼠标命中区域按新的字体度量更新。

默认按网格绘制线框、块元素、盲文和部分传统计算机符号。若希望沿用字体字形，可在 `[main]` 设置 `box-drawings-uses-font-glyphs = true`。在 `[tweak]` 中，`box-drawing-base-thickness` 控制细线粗细，随网格尺寸与 DPI 缩放，最细为一个像素。将 `box-drawing-solid-shades` 设为 `false` 可让 `░▒▓` 使用点阵。组合字符仍由字体绘制。

在 `[main]` 中设置 `gamma-correct-blending = true` 可让终端文字的抗锯齿边缘在线性颜色空间混合。深色背景上的亮字会显得更粗，浅色背景上的暗字会显得更细。该选项默认关闭。网格文字会按 `alpha-mode` 对应的背景透明度和实际覆盖的 Sixel 像素混合，透明图像区域会透出下层图像或单元格背景。搜索框、链接标签、滚动位置提示和渲染计时浮层也支持线性混合。透明窗口与桌面之间的最终合成由 Windows 负责。

`[tweak]` 中的 `grapheme-shaping` 默认开启。重载时修改它会改变后续输入的字素簇合并方式，已有文本保持原样。应用可用 `CSI ? 2027 h` 和 `CSI ? 2027 l` 临时开启或关闭，终端复位后恢复配置值。

`grapheme-width-method` 控制字素簇占用的列数。默认 `"double-width"` 采用 libghostty-vt 的字素宽度，最多两列。`"max"` 取各码点宽度的最大值，`"wcswidth"` 把各码点宽度相加。例如 `👩‍💻` 在前两种模式下占两列，在求和模式下占四列。可按终端程序的光标计算方式选择。重载后仅影响新输出，关闭字素合并时由 VT 按单个码点处理。

`overflowing-glyphs` 默认允许斜体或图标字形向右多绘制一格，最远到网格右边缘。设为 `false` 后，字形会裁剪到自身占用的列，双宽字符仍保留两列。切换 `overflowing-glyphs` 不改变光标步进。

`[tweak]` 的 `damage-whole-window` 默认为 `false`。支持局部提交的 8、10、16 位 DXGI 窗口在文本和 Sixel 显示时（含透明背景）只重绘从首个变化行到最后一个变化行的区域，画面相同时跳过提交。图像移动或删除时会重绘原位置。显示搜索框、自绘标题栏等内容时仍整帧重绘。若遇到局部刷新残影，可设为 `true` 强制整帧绘制和提交。

`[tweak]` 的 `scaling-filter` 用于缩小带内嵌位图的字体。支持 `"none"`、`"nearest"`、`"bilinear"`、`"impulse"`、`"box"`、`"linear"`、`"cubic"`、`"gaussian"`、`"lanczos2"`、`"lanczos3"`（默认）和 `"lanczos3-stretched"`。Termole 根据 CBLC、EBLC 或 sbix 表选择最接近字号的位图尺寸，交给 DirectWrite 绘制后再缩小。`"none"` 沿用系统绘制。此选项不缩放 Sixel 图片。强制压缩到指定列宽的文字仍使用原来的列宽处理路径。

`[tweak]` 的 `surface-bit-depth` 控制 DXGI 交换链的颜色精度。`"auto"` 通常使用 `"8-bit"`，开启 `gamma-correct-blending` 时优先使用 `"16-bit"` 浮点格式。`"10-bit"` 请求每个 RGB 通道 10 位、透明度 2 位，若 Direct2D 无法直接绘制，Termole 在 16 位浮点缓冲区完成混合后，由 CPU 读回重绘区域并转换为 10 位。这会增加内存占用和绘制延迟。无法建立 10 位绘制路径时依次尝试 16 位和 8 位。16 位不可用或切换到软件 HWND 绘制时使用 8 位。该设置不改变显示器输出模式。

调整窗口大小时，如果旧缓冲区仍被占用，Termole 会先用原来的 10 位或 16 位格式重建交换链。窗口已切到软件渲染时，热重载若改变了请求的颜色精度，会重新尝试 DXGI。仅修改标题、快捷键等设置会保留当前渲染方式。

用 `[tweak]` 的 `render-timer` 查看每帧的 CPU 绘制耗时。`"osd"` 在右上角显示微秒数，`"log"` 写入调用方的 `stderr`，`"both"` 同时启用两者。默认值 `"none"` 关闭计时。热重载即可切换。计时从处理重绘开始，到网格和回滚指示器绘制命令发出为止，不包括 GPU 完成绘制和等待显示器刷新。计时本身不会触发额外重绘。

托管窗口的日志由对应的 `--client` 输出。管道任务的 `stdout` 保留给程序结果。启用日志并通过管道捕获 `stderr` 时，请持续读取，避免管道写满阻塞窗口。

程序分多次写入画面时，`[tweak]` 中的 `delayed-render-lower` 指定停写多久后请求绘制，默认 0.5 毫秒。持续输出时，`delayed-render-upper` 从这批输出的第一次写入开始计时，默认约 8.33 毫秒，到期即请求绘制。两项均以整数纳秒配置，取值为 0 到 16666666。任一项为 0 即关闭合并，否则下限必须小于上限。Windows 计时器按 100 纳秒向上取整，实际显示时间还受线程调度和刷新率影响。程序主动开启同步输出时，仍遵循 DEC 2026 的暂停和恢复规则。

在 `[main]` 中用 `pad = "8x6"` 设置水平和垂直内边距（默认值）。也可以按左、上、右、下分别设置，例如 `pad = "36x24x12x8 center"`。数值是随 DPI 缩放的非负整数像素，与字体缩放无关。每边换算后最多为 32767 像素。

窗口容纳整数行列后，多余像素默认留在右侧和底部。`center` 将余量平分到两侧，`center-when-fullscreen` 只在全屏时居中，`center-when-maximized-and-fullscreen` 在最大化或全屏时居中。热重载内边距会保持窗口外框不变，重新计算行列数和鼠标命中区域。

下例加大行高和字间距，并调整文字及装饰线的位置。数值以磅为单位，随显示器 DPI 换算。带 `px` 后缀的字符串使用物理像素。JavaScript 可通过 `termole.set("main.letter-spacing", "3px")` 等方式修改同一组设置。

~~~toml
[main]
line-height = "32px"
letter-spacing = "3px"
horizontal-letter-offset = "2px"
vertical-letter-offset = "-2px"
underline-offset = "3px"
underline-thickness = "2px"
strikeout-thickness = "3px"
~~~

- `line-height` 指定行高，随字体缩放按比例变化。`letter-spacing` 在字体测量宽度上加减间距，列宽最小为 1 像素。行高过小或间距为负可能使文字重叠。
- 两个 `letter-offset` 只移动字形，正值向右或向下。光标、选区和鼠标命中仍按网格定位。
- `underline-offset` 相对基线定位，正值向下。下划线和删除线默认采用主字体的度量。这里的 `underline-thickness` 控制文字下划线，`[cursor]` 下的同名设置控制光标。

`[main]` 的 `title` 设置初始标题。默认允许程序通过 OSC 0 或 OSC 2 改变标题，清空后恢复初始标题。设置 `locked-title = true` 可固定标题。搜索期间标题栏临时显示搜索状态，退出搜索后恢复当前标题。

`[colors]` 使用六位十六进制 RGB 字符串。可用 `0` 到 `255` 指定调色板索引。`regular0` 到 `regular7` 对应索引 0 到 7，`bright0` 到 `bright7` 对应索引 8 到 15。重载会更新已有的索引色文本。程序用 OSC 4 覆盖的色槽会保留覆盖值，直到程序重置该色槽。

搜索框、跳转标签和滚动指示器默认跟随当前会话的调色板。程序通过 OSC 4 修改色槽或通过 OSC 104 重置色槽时，这些控件会在重绘时同步更新。主题中明确指定的控件颜色优先。

应用可用 `OSC 4 ; 索引 ; ?` 查询调色板，也可连续写入多组 `索引 ; ?`。`OSC 10 ; ?`、`OSC 11 ; ?` 和 `OSC 12 ; ?` 分别查询前景、背景和光标颜色。未单独指定光标颜色时，查询返回默认前景色。响应使用 `rgb:rrrr/gggg/bbbb`，并沿用请求的 BEL 或 ST 终止符。

应用可用 `CSI # P` 保存当前 256 色调色板、前景、背景、光标、选区颜色和背景不透明度，用 `CSI # Q` 恢复。可在 `#` 前指定 1 到 128 的槽号。`CSI # R` 返回 `CSI ? 当前位置 ; 已分配槽数 # Q`。恢复后位置退到所选槽的前一位，槽仍可再次读取。各会话独立保存，终端硬复位会清空所有槽。

`OSC 17` 设置选区背景，`OSC 19` 设置选区文字。例如 `OSC 17 ; #265b98 BEL` 临时改变当前会话的选区背景，`OSC 17 ; ? BEL` 查询当前值。支持 `#` 十六进制和 `rgb:` 写法，`[百分比]#` 和 `rgba:` 中的透明度对选区无效。切换主题或重载配色时保留临时覆盖。`OSC 117` 和 `OSC 119` 分别恢复当前主题的选区背景和文字颜色。

程序请求粗体（SGR 1）时，`[main]` 中的 `bold-text-in-bright` 默认是 `false`，只改变字重。设为 `true` 会把文字颜色向白色混合。设为 `"palette-based"` 时，匹配 `regularN` 的前景色变为 `brightN`，其他颜色不变。

程序请求淡色（SGR 2）时，`dim-blend-towards` 控制混合方向。深色主题默认向黑色（`"black"`）混合，浅色主题默认向白色（`"white"`）混合。可在主题中设置 `dim0` 到 `dim7`。设置了 `dim1` 后，匹配 `regular1` 的文字改用 `dim1`，匹配 `bright1` 的文字改用 `regular1`。两种模式都按实际 RGB 匹配，真彩色文字也适用。

`[tweak]` 中的 `dim-amount` 和 `bold-text-in-bright-amount` 分别控制自动混合强度，默认值为 1.5 和 1.3。可设为 0 或不小于 1 的有限数值。0 和 1 保留原色，2 表示原色和目标色各占一半。强度不影响直接替换的调色板颜色。

SGR 5 开启文字闪烁，SGR 25 关闭后续文字的闪烁。闪烁文字每 500 毫秒在正常亮度和向黑色混合的暗色之间切换，与光标闪烁独立。暗相时，识别出的 COLR 彩色表情会暂时隐藏，独立指定颜色的下划线仍然可见。用 OSC 66 指定列宽时，表情隐藏后仍占据原来的位置，旁边的普通文字照常变暗。暗色强度由 `dim-amount` 控制，设为 0 或 1 可停用文字闪烁。闪烁文字滚出视口后，窗口会停用对应的定时器，滚回后再恢复。

程序可用 `OSC 11 ; [50]#804020 BEL` 将当前会话的背景临时设为 50% 不透明，也可用 `OSC 11 ; rgba:80/40/20/8000 BEL`。查询 `OSC 11 ; ? BEL` 只返回 RGB。设置不带透明度的普通 RGB 背景时恢复主题的不透明度，`OSC 111 BEL` 同时恢复当前主题的背景颜色和不透明度。

在 `[colors]` 中设置 `alpha = 0.75` 可让背景保留 75% 的不透明度。范围为 0 到 1，默认值 1 完全不透明。文字、光标和跳转标签仍保持不透明。用 `alpha-mode` 选择透明度的作用范围。

- `"default"` 只改变默认背景。程序显式指定的相同颜色仍然不透明。
- `"matching"` 还会改变与默认背景 RGB 相同的单元格。
- `"all"` 改变所有单元格背景，包括程序指定的其他颜色。

可在同一配色表设置 `blur = true`，让半透明窗口请求 Windows 11 的 Acrylic 背景模糊。默认关闭。`alpha = 1` 时不请求模糊。系统关闭“透明效果”或不支持该背景材质时，窗口沿用普通透明背景。实际效果由桌面合成器决定。

深色和浅色主题可分别写在 `[colors-dark]` 和 `[colors-light]` 下，两者支持相同的配色项。`[colors]` 是深色主题的别名。默认使用深色主题，浅色主题默认黑字白底。将以下设置合并到对应的表中，可用 F8 切换当前窗口的主题。

~~~toml
[main]
initial-color-theme = "dark"

[colors-dark]
alpha = 0.85
alpha-mode = "matching"
background = "162030"
foreground = "eeeeee"

[colors-light]
background = "f2edd0"
foreground = "101820"
regular1 = "a01010"

[key-bindings]
color-theme-toggle = "F8"
~~~

重载时若 `initial-color-theme` 没有变化，当前窗口保留手动选择的主题，立即应用新的配色。将该设置从 `"dark"` 改为 `"light"` 或反向修改会切换主题。也可单独绑定 `color-theme-switch-dark` 和 `color-theme-switch-light`。

终端程序可用 `CSI ? 996 n` 查询当前主题。深色主题返回 `CSI ? 997 ; 1 n`，浅色主题返回 `CSI ? 997 ; 2 n`。报告依据所选主题，与实际背景亮度无关。`CSI ? 2031 h` 订阅后续主题变化，开启时不主动报告。快捷键切换或成功重载使主题改变时会收到通知。`CSI ? 2031 l` 或终端硬复位可取消订阅。

`[cursor]` 支持 `block`、`beam`、`underline` 和 `hollow`，默认使用不闪烁的实心方块。终端程序可以通过 DECSCUSR 改变光标。闪烁间隔以毫秒计，默认 500。光标闪烁时，收到程序输出会让光标在下一帧重新显示并重新计时，不影响文字闪烁。窗口失焦时停止闪烁。当前源码的 `unfocused-style` 默认为 `hollow`（空心方块）。想保留原形可显式设为 `unchanged`，设为 `none` 则隐藏光标。粗细用数字指定点数，或用带 `px` 后缀的字符串指定像素。 下划线光标默认采用主字体的下划线粗细，可用 `[cursor] underline-thickness` 单独指定。光标从文字下划线位置向下偏移一个光标厚度，超出时贴紧单元格底边。`[main] underline-offset` 同时影响两者的位置，文字下划线粗细不影响光标。

`CSI 0 SP q` 恢复配置的光标形状和闪烁设置。配置为 `hollow` 时，程序请求方块光标仍显示空心轮廓，也可以切换为竖线或下划线。DEC 私有模式 12 单独控制闪烁，开启该模式或选择闪烁样式都会让光标闪烁。`CSI ? 12 $ p` 只查询该模式，DECRQSS 查询光标样式时只反映样式本身的闪烁设置。

`[key-bindings]` 每项替换该动作的全部默认绑定。用空格分隔多个组合键，用 `"none"` 取消绑定。支持 `Control`、`Shift`、`Alt`（`Mod1`）和 `Super`（`Mod4`，Windows 键），按修饰键精确匹配。搜索、URL、文本和鼠标绑定使用相同的修饰键名称。Windows 保留的组合键可能由系统先行处理。TOML 和脚本合并后，同一组合键只能绑定一次。

快捷键中的 `ISO_Left_Tab` 等同于 `Shift+Tab`。例如 `Control+ISO_Left_Tab` 和 `Control+Shift+Tab` 不能在同一组绑定中重复使用。未绑定时，Shift+Tab 默认发送 `CSI Z`，在 `modifyOtherKeys` 第 2 级发送 `CSI 27 ; 2 ; 9 ~`。

小键盘可用 `KP_0` 到 `KP_9`、`KP_Add`、`KP_Subtract`、`KP_Multiply`、`KP_Divide`、`KP_Decimal` 和 `KP_Separator`。用 `KP_Enter` 单独绑定小键盘回车。关闭 Num Lock 后，可用 `KP_Left`、`KP_Home`、`KP_Page_Up`、`KP_Begin` 等名称绑定导航键。未单独绑定时，回车和导航键沿用普通绑定。终端程序启用应用数字键盘模式后，未绑定的数字键和运算符可发送 SS3 序列。

Kitty 键盘协议仅开启消歧时，未加修饰键的小键盘数字、运算符和小数点按 Windows 键盘布局输入。程序同时请求全键上报和关联文本时，按下和重复事件会携带布局转换后的字符。例如 Num Lock 开启且其他锁定键关闭时，小键盘 2 发送 `CSI 57401 ; 129 ; 50 u`。释放事件不附带文本。

绑定时可以分别指定 `F13` 到 `F24` 和 `Shift+F1` 到 `Shift+F12`。普通模式下，未绑定且不带修饰键的 F13 到 F24 按 foot 的规则发送对应的 Shift 组合序列。Kitty 键盘协议为 F13 到 F24 保留独立键码。窗口收到的 Super 与方向键、Home、End、Insert、Delete、Page Up、Page Down 组合会在普通模式的修饰参数中保留 Super。

普通模式下，默认未绑定的 Alt 加字符发送 `ESC` 和该字符的 UTF-8 字节，Alt+空格保留给系统菜单。终端程序启用 Kitty 键盘协议的全部按键报告和事件类型报告后，可区分左右修饰键及按下、重复、释放事件。输入法和死键仍由 Windows 处理。可打印键上的 Ctrl+右 Alt 按 AltGr 交给 Windows，避免触发 Ctrl+Alt 快捷键。Ctrl+左 Alt 仍参与快捷键匹配。

终端程序可用 `CSI ? 737769 l` 禁用本窗口的输入法，用 `CSI ? 737769 h` 恢复。`CSI ? 737769 $ p` 查询程序设置的状态，回复 `CSI ? 737769 ; 1 $ y` 表示启用，`2` 表示禁用。`CSI ? 737769 s` 和 `CSI ? 737769 r` 保存和恢复该状态。初始及硬复位后默认启用。本地搜索期间临时允许输入法，退出搜索后沿用程序最新设置。链接标签、正则标签和 Unicode 码位输入期间暂停输入法，结束时恢复当前模式所需的状态。此开关不改变 Windows 全局输入语言。

`CSI ? 1036 l` 关闭 Alt 的 ESC 前缀。此时默认开启的 DEC 1034 会将单字节字符的最高位置 1，再按 UTF-8 编码，例如 Alt+a 发送 `á`。多字节字符保持原样。再发送 `CSI ? 1034 l` 可忽略 Alt 修饰。对应的 `h`、`s` 和 `r` 分别用于开启、保存和恢复。

应用可发送 `CSI ? u` 查询当前 Kitty 键盘标志。`CSI > 4 ; 2 m` 启用 `modifyOtherKeys` 第 2 级，`CSI > 4 n` 恢复第 1 级，`CSI ? 4 m` 查询当前级别。第 2 级下 Shift+A 发送 `CSI 27 ; 2 ; 65 ~`，只按 Shift 输入标点仍发送键盘布局对应的字符。可用 `CSI > q` 查询终端名称和版本，响应中的版本来自 `build.zig.zon`。

标点键按 Windows 美式键盘位置命名，例如 `semicolon`、`comma`、`period`、`slash`、`bracketleft`、`bracketright`、`backslash`、`grave`、`apostrophe`。带 Shift 的符号名称会自动加入该修饰键，例如 `Control+question` 与 `Control+Shift+slash` 表示同一绑定。其他布局上的实际字符可能不同。

当前可配置的动作如下。

- `clipboard-copy`、`clipboard-paste`、`primary-paste`、`search-start`、`unicode-input`、`prompt-prev`、`prompt-next`
- `scrollback-up-page`、`scrollback-down-page`、`scrollback-up-half-page`、`scrollback-down-half-page`、`scrollback-up-line`、`scrollback-down-line`、`scrollback-home`、`scrollback-end`
- `font-increase`、`font-decrease`、`font-reset`、`minimize`、`maximize`、`fullscreen`、`reload-config`、`spawn-terminal`
- `color-theme-toggle`、`color-theme-switch-dark`、`color-theme-switch-light`
- `noop` 拦截按键且不发送给程序。`quit` 关闭当前窗口并结束对应会话。两者默认均未绑定。

未配置 `primary-paste` 时，已有的 Shift+Insert 显式绑定优先。将 `primary-paste` 设为 `"none"` 仅取消键盘绑定，中键仍可粘贴。

### 把终端文本发送给外部程序

在已有的 `[key-bindings]` 下添加动作。例如，安装了支持从标准输入读取文本的 VS Code 命令行工具后，可使用以下配置。

~~~toml
pipe-selected = '[cmd.exe /d /c code -] Control+Shift+F8'
~~~

同一动作要发给不同程序时，在 `[key-bindings]` 或 `[mouse-bindings]` 中用字符串数组替代上面的单条配置。例如，下面两个快捷键分别把选区送到 VS Code 或 Windows 剪贴板。

~~~toml
pipe-selected = [
  '[cmd.exe /d /c code -] Control+Shift+F8',
  '[clip.exe] Control+Shift+F9',
]
~~~

所有 `pipe-*`、`regex-copy` 和 `regex-launch` 动作都支持这种写法。正则动作的方括号中填写规则名。脚本可向 `termole.set` 传入相同的字符串数组。每次设置替换该动作的全部绑定，数组可含 1 到 1024 项。用字符串 `"none"` 解除全部绑定。重复快捷键或未定义的正则规则会导致配置校验失败。

命令行也可用 `-o` 或 `--override` 传入完整的 TOML 数组。下面的 PowerShell 命令会检查绑定配置。移除 `-C` 即可用这组快捷键启动终端。热重载时，命令行数组仍会覆盖文件和脚本中同一动作的绑定。

~~~powershell
.\zig-out\bin\termole.exe -C -o "key-bindings.pipe-selected=['[cmd.exe /d /c code -] Control+Shift+F8', '[clip.exe] Control+Shift+F9']"
~~~

方括号内是 Windows 命令行。只使用可信程序。接收程序优先使用 Shell 通过 OSC 7 报告的可访问本机目录，否则使用会话启动目录。Termole 在后台将 UTF-8 文本写入接收程序的标准输入，随后关闭写端。接收程序的标准输出和错误输出均丢弃。窗口关闭时取消未完成的写入，不强行终止已启动的编辑器。窗口仍打开时，Termole 将启动失败、写入失败或非零退出码报告到调用方的标准错误流。

- `pipe-visible` 发送当前可见文本。
- `pipe-scrollback` 发送完整缓冲区，包括回滚历史和活动屏幕。在备用屏幕中不启动接收程序，普通输入状态下将绑定的快捷键交给当前程序。
- `pipe-selected` 发送当前选区。没有选区时不启动接收程序。
- `pipe-command-output` 发送当前屏幕最近完成的命令输出。主屏幕和备用屏幕各自保存输出，切回主屏幕后可继续捕获先前未结束的命令。Shell 需要用 OSC 133 的 C 标记输出开始，用 D 标记命令结束。省略 D 时，下一个主提示符（A）也可结束输出。右侧提示符和续行提示符不会截断输出，重复的 D 标记不会清除已保存的内容。Termole 在提示符重绘前保存文本，因此支持多行提示符和末尾没有换行的输出。D 标记位于下一行行首时，管道和 `termole.text("command-output")` 都会保留末尾的硬换行（LF），包括连续空行。自动折行不会产生额外的 LF。没有可用输出时不启动接收程序。

### 用正则表达式选择屏幕文字

下例用 F8 标记可见区域内的编号。输入黄色标签上的字母即可复制编号，按 T 可预览匹配内容，Esc 取消。F9 使用同一规则，选择标签后会显示命令，确认后运行。请将示例程序换成可信的本地工具。

~~~toml
['regex:ticket']
regex = 'ticket:([A-Z]+-[0-9]+)'
launch = 'ticket-viewer.exe ${match}'

[key-bindings]
regex-copy = '[ticket] F8'
regex-launch = '[ticket] F9'
~~~

表名中的冒号需要用引号保护。匹配逐逻辑行进行，跨越自动折行，遇到显式换行结束。只使用第一个捕获组，组号 1 为空时跳过该次匹配。例如 `ticket:APP-42` 得到 `APP-42`。

URL 和命名正则使用 QuickJS 的 Unicode 正则引擎，无需开启脚本。普通分支在同一起点优先选择最长匹配，例如 `(a|abc)` 会选中完整的 `abc`。行尾锚点 `$` 只匹配真实输入末尾，例如 `(a|abc$|ab)` 在 `abc` 中选择 `abc`，在 `abcd` 中选择 `ab`。

每次从完整匹配结束后的剩余文本重新搜索。`^` 可匹配这段文本的开头。例如 `^:([a-c]+)` 在 `:a:bc` 中依次捕获 `a` 和 `bc`。普通表达式的 `.` 可以匹配逻辑行内的 Unicode 分隔符，搜索不会跨越硬换行。含单词边界 `\b`、`\B` 或 `(?` 扩展语法的表达式保留 QuickJS 的上下文、点号行为和分支顺序。

字符组使用固定的 Unicode 规则，不随系统区域设置变化。`[[:alpha:]]` 包括中文，`[[:digit:]]` 匹配 ASCII 数字。排序元素和等价类只接受单个 Unicode 码点，例如 `[[.a.]-[.c.]]` 等同于 `[a-c]`，`[[=a=]]` 只匹配 `a`。不支持区域特有的多字符排序或等价关系。命名字符类与等价类不能作为范围端点。

普通表达式先确定同一起点的最长完整匹配，再取第一组。例如 `(a*)(ab)?` 在 `aaab!` 中匹配 `aaab`，第一组是 `aa`。完整匹配等长时，第一组不一定最长。`(a|aa)(a?)` 匹配 `aa` 时第一组为 `a`，交换分支为 `(aa|a)(a?)` 后第一组为 `aa`。支持 GNU ERE 省略下限的写法，`{,2}` 等同于 `{0,2}`。普通表达式中的 `a+?` 表示可选的贪婪重复，`(a+?)(a*)` 匹配 `aa` 时第一组为 `aa`。需要 QuickJS 的惰性匹配时可用 `((?:a+?))`。

字符组外单独出现的 `]` 和没有配对左花括号的 `}` 按普通字符匹配。支持用反斜杠转义冒号、井号、连字符等 ASCII 标点。例如 TOML 中的 `regex = '(id\:[[:digit:]]{2}])'` 能捕获 `id:42]`。

只复制时可以省略 `launch`。启动命令中 `${match}` 必须单独占一个参数，程序名必须固定。匹配内容来自终端输出，请勿把它作为脚本或 Shell 命令执行。脚本可用 `termole.set("regex:ticket.regex", "ticket:([0-9]+)")` 修改规则。

在 `regex-copy` 和 `show-urls-copy` 模式下，按住 Shift 输入标签最后一个字母会同时粘贴复制的内容。可在 `[main]` 设置 `uppercase-regex-insert = false` 关闭。

### 用快捷键发送文本或转义序列

在 `[text-bindings]` 中，左侧是要发给终端会话的内容，右侧是一个或多个快捷键。普通文字按 UTF-8 编码，`\xNN` 写入一个十六进制字节。建议用 TOML 单引号保留反斜杠。

~~~toml
[text-bindings]
'\x1b[A' = 'Alt+k'
'你好' = 'F7 Control+F7'
~~~

按 Alt+K 发送三个字节 `1B 5B 41`，按 F7 或 Ctrl+F7 输入“你好”。这些字节直接写入 ConPTY 输入流，子进程看到的按键或字符还取决于控制台模式。绑定中的 `\x0d` 会发送回车，可能立即执行命令。搜索和链接标签模式下不触发文本绑定。

脚本可用 `termole.set("text-bindings.\\x1b[A", "none")` 解除第一个绑定。相同的输出字节共用一组快捷键。文本绑定与显式普通快捷键、脚本快捷键冲突时，重载失败并保留原配置。

### 自定义鼠标手势

以下配置把矩形拖选改到中键，右键双击选行，滚轮向右倾斜放大字体。先解除中键原有的主选区粘贴绑定，Shift+Insert 仍可粘贴主选区。

~~~toml
[mouse-bindings]
primary-paste = "none"
select-begin-block = "BTN_MIDDLE"
select-row = "BTN_RIGHT-2"
font-increase = "Control+BTN_WHEEL_BACK BTN_WHEEL_RIGHT"
~~~

每项替换该动作的全部鼠标绑定，多个手势以空格分隔。左、中、右键分别写作 `BTN_LEFT`、`BTN_MIDDLE`、`BTN_RIGHT`。鼠标侧键 X1 和 X2 分别写作 `BTN_SIDE` 和 `BTN_EXTRA`。后缀 `-2` 表示双击，连击时采用不超过实际次数的最高匹配。滚轮向上、下、左、右分别用 `BTN_WHEEL_BACK`、`BTN_WHEEL_FORWARD`、`BTN_WHEEL_LEFT`、`BTN_WHEEL_RIGHT`，不支持连击。

应用开启鼠标跟踪时，两个侧键也会发送给应用。在 SGR 模式下，X1 和 X2 的基础按钮码分别为 `128` 和 `129`。默认按住 Shift 可临时使用本地鼠标绑定和选区。用 `selection-override-modifiers` 指定保留的修饰键，例如 `"Shift+Alt"`，或用 `"none"` 关闭临时接管。保留键不能出现在其他鼠标绑定中。脚本可用 `termole.set("mouse-bindings.select-row", "BTN_RIGHT-2")` 修改绑定。合并后的手势若有冲突，重载失败并保留原配置。

### 使用 JavaScript 配置

Zig 构建使用 Windows 自带的 `tar.exe` 解压仓库内的 QuickJS 源码包。只在命令行显式指定 `--script` 时创建脚本运行时。请仅加载可信文件。将以下内容保存为 `init.js`。

~~~js
termole.set("main.font", "Consolas:size=15");
termole.set("colors.background", "143a4b");
termole.set("scrollback.multiplier", 2 + 1);
~~~

~~~powershell
.\zig-out\bin\termole.exe --script .\init.js
.\zig-out\bin\termole.exe --config .\termole.toml --script .\init.js
~~~

混用时先读取 TOML，再执行脚本，命令行指定的程序优先。Zig 版的 `termole.set` 使用与 TOML 相同的配置项和校验规则。

脚本按 ES 模块执行。可用 `import "./theme.js";` 加载同目录下的本地模块。`./` 和 `../` 相对于写出导入语句的文件解析。Termole 不会自动执行工作目录中的 `init.js`。在 Windows 不区分大小写的目录中，同一脚本环境内通过不同大小写导入同一路径时，模块只执行一次。请只加载可信的脚本及其依赖。手动重载会重新读取依赖，文件缺失、语法错误或执行失败时保留原配置。每个脚本文件限 1 MiB，初始化和单次定时器回调各有约两秒的执行时限。

Zig 版为入口脚本和每个本地模块分别提供 `import.meta`。其中 `filename` 是当前文件的 Windows 绝对路径，`dirname` 是所在目录，`url` 是按 UTF-8 百分号编码的文件 URL。只有入口脚本的 `main` 为 `true`。例如，插件可用以下方式读取与自己放在一起的文件。

~~~js
const theme = termole.readTextFile(import.meta.dirname + "/配色.txt");
~~~

直接传给 `termole.readTextFile` 的相对路径仍以入口脚本所在目录为准。

模块导入也支持 Windows 绝对路径、以 `.\` 或 `..\` 开头的相对路径和 `file://` URL。比如 `await import("file:///D:/plugins/my%20theme.js")` 可加载文件名含空格的模块。同一脚本环境中，解析到相同路径字符串的导入共用一个模块实例。文件 URL 中的 `#` 和 `%` 分别写成 `%23` 和 `%25`。不接受查询参数、片段、编码后的路径分隔符或无效 UTF-8。

脚本可用 `setTimeout(callback, ms)` 和 `setInterval(callback, ms)` 安排一次或重复执行的回调，返回的编号可传给 `clearTimeout` 或 `clearInterval`。回调在窗口线程执行，建议保持简短。下面的例子会更新三次窗口标题。

~~~js
termole.set("main.locked-title", true);
let count = 0;
const timer = setInterval(() => {
    termole.set("main.title", "Termole " + ++count);
    if (count === 3) clearInterval(timer);
}, 1000);
~~~

回调中的配置更改在回调和当前微任务执行完毕并通过校验后生效。模块或回调创建的 Promise 如果在本轮微任务结束时仍有未处理的拒绝，Termole 会向标准错误流报告异常，放弃本次配置更改和重载请求。同一轮内用 `.catch()` 处理的拒绝不会触发该错误。

每个脚本环境只执行自己的微任务。若同步回调或 Promise 链超时，Termole 会丢弃该环境中尚未执行的微任务，其他窗口和后续定时器可以继续运行。重载成功会清除旧脚本的定时器和监听器，重载失败则保留它们。初始化时不要用顶层 `await` 等待定时器，窗口消息循环会在初始化完成后才开始处理回调。

`termole.send`、`termole.writeFile`、`termole.run` 和 `termole.writeTask` 的字符串数据按 UTF-8 编码。字符串包含未配对的 UTF-16 代理项时，调用会在写入前抛出 `TypeError`。传送任意字节请使用 `ArrayBuffer` 或类型化数组。

`termole.on(name, callback)` 注册监听器并返回编号，`termole.off(id)` 注销监听器并取消它尚未执行的回调。窗口事件包括会话启动 `ready`、新脚本重载成功 `reload`、窗口获得或失去焦点 `focus` 和 `blur`、网格尺寸变化 `resize`、铃声 `bell`、通知请求 `notification` 和通知点击 `notificationClick`。事件对象包含 `type`、`cols` 和 `rows`。连续调整尺寸时，每个监听器只保留尚未处理的最新尺寸。

启用 Shell 集成后，`termole.on` 还可监听 OSC 133 标记。`promptStart` 和 `inputStart` 分别表示提示符和输入区开始。`commandStart` 的 `command` 是 Shell 主动提供的命令行，`commandEnd` 的 `exitCode` 和 `error` 分别是退出码和错误说明，缺失值为 `null`。这些标记来自终端输出，程序也能伪造。不要据此自动执行命令。Shell 可能省略或重复标记。

每个窗口在两次事件分发之间最多暂存 32 个 Shell 标记，命令行和错误说明共用 4096 字节，空间不足时省略该字段。重载成功后，旧脚本尚未处理的事件不会转交新脚本。

每个脚本环境最多排队 1024 个事件和快捷键回调，定时器与异步任务单独计算。同一种事件最多注册 1024 个监听器，超出时 `termole.on` 抛出 `RangeError`。宿主在启动会话或提交重载前为 `ready` 或 `reload` 回调排队，排队失败会中止启动或保留旧环境。其他事件在空间不足时跳过整组新回调，已绑定的按键仍由终端截获。已排队的 `resize` 回调会更新为最新尺寸。注销监听器或清除定时器时请使用注册时返回的正整数编号。`termole.off` 对小数和越界编号抛出 `TypeError`，`clearTimeout` 和 `clearInterval` 忽略无效编号。

~~~js
termole.set("main.locked-title", true);
function showSize({ cols, rows }) {
    termole.set("main.title", `Termole  ${cols} × ${rows}`);
}
termole.on("ready", showSize);
termole.on("reload", showSize);
termole.on("resize", showSize);
~~~

在定时器或事件回调中调用 `termole.reload()` 可请求重载。为避免直接递归，初始化和 `reload` 事件回调中不能直接调用此方法。一次回调内的多个请求合并为一次，回调及其当前微任务成功完成后才执行。重载请求优先于同一回调中的临时配置变更。不要在每次启动时无条件安排重载定时器，否则新环境也会重复安排重载。

Zig 版可用 `termole.bind(组合键, 回调)` 注册当前窗口的快捷键。返回的编号可传给 `termole.off(id)` 注销，同时取消尚未执行的按键回调。下面的示例在第一次按 F8 时把选区文本显示在标题栏中，然后注销快捷键。

~~~js
const id = termole.bind("F8", () => {
    termole.set("main.locked-title", true);
    termole.set("main.title", termole.text("selected") || "Termole");
    termole.off(id);
});
~~~

组合键沿用 `[key-bindings]` 的写法，每次注册一个。初始化时如需替换内置动作，可在同一脚本中用 `termole.set("key-bindings.clipboard-copy", "none")` 等设置先解除原绑定。最终配置存在冲突时加载失败。Alt+F4、Alt+Tab 和 Alt+Escape 保留给系统。重载成功会清除旧脚本注册的快捷键。

Zig 版脚本可用 `termole.registerCommand(name, callback)` 注册命名命令，再通过 `termole.executeCommand(name, ...args)` 从快捷键、事件或其他模块调用。下例让 F8 和 F9 共用一个命令。

~~~js
const commandId = termole.registerCommand("history.speed", value => {
    termole.set("scrollback.multiplier", value);
});
termole.bind("F8", () => termole.executeCommand("history.speed", 1));
termole.bind("F9", () => termole.executeCommand("history.speed", 3));
~~~

命令名区分大小写，不能为空或包含 ASCII 空格、控制字符。同一脚本环境内重复注册或调用未注册的命令会抛出 `TypeError`。调用直接返回回调的结果（包括 Promise），异常传给调用方。`termole.off(commandId)` 注销命令，单独注册的快捷键仍然有效。重载成功会清除旧环境的命令和快捷键，重载失败则保留它们。

在事件、快捷键或定时器回调中，脚本可以读写当前窗口的会话。脚本初始化时会话接口尚不可用。`ready` 表示会话已启动，程序可能还没有输出提示符。

- `termole.text()` 或 `termole.text("visible")` 返回可见文本的快照。`"scrollback"` 返回包含活动屏幕的完整缓冲区。`"selected"` 和 `"command-output"` 分别读取选区和上一条命令输出，内容不可用时返回 `null`。
- `termole.select(0, 0, 5, 0)` 选中可见区首行前六格。参数依次为起点列、起点行、终点列和终点行，坐标从零开始，包含两端。调用 `termole.select()` 清除选区。
- `termole.selectBlock(1, 0, 3, 2)` 选中前三行的第 2 到第 4 列。可以从任意对角开始，末尾可追加目标会话编号。用 `termole.text("selected")` 读取结果。
- `termole.send("示例")` 将字符串按 UTF-8 发送到终端输入通道，不自动添加回车。也接受 `ArrayBuffer` 和类型化数组，例如 `termole.send(Uint8Array.of(27, 91, 65))` 发送上方向键序列。类型化数组只发送当前视图覆盖的字节，跨窗口调用在入队时复制。ConPTY 会按终端输入协议解释这些字节。显式发送 `"\r"` 相当于按 Enter，可能执行命令。脚本发送输入不会触发剪贴板粘贴确认，回调失败也不会撤销已发送的输入或选区操作。
- 每个会话独立排队写入 ConPTY，按入队顺序发送，等待写入和正在写入的数据合计最多 16 MiB。当前窗口调用 `termole.send` 成功表示数据已入队，程序可能尚未读取。队列容量不足时整次输入会被拒绝，脚本收到异常。跨窗口请求先进入目标窗口的命令队列，目标窗口无法把数据放入输入队列时会报告错误。管道在入队后断开时，已入队的数据可能丢失，后续非空输入会失败。关闭会话会取消尚未完成的写入。
- `termole.clipboardRead()` 读取 Windows 剪贴板中的 Unicode 文本。没有文本时返回 `null`，空文本返回 `""`。剪贴板被占用时抛出异常。
- `termole.clipboardWrite(text)` 替换系统剪贴板内容。参数须为不含零字符的字符串。剪贴板由桌面上的应用共享，脚本回调失败不会撤销已完成的写入。

### 铃声和桌面通知

收到 BEL（字符 7）时，默认请求 Windows 播放系统提示音。下面的 TOML 改为短暂闪烁窗口，并在窗口失去焦点时请求闪烁任务栏按钮和显示桌面通知。

~~~toml
[bell]
system = false
visual = true
urgent = true
notify = true

[colors]
flash = "ff8800"
flash-alpha = 0.5

[desktop-notifications]
enabled = true
inhibit-when-focused = true
~~~

在 PowerShell 中运行 `[Console]::Write([char]7)` 可测试铃声。脚本可通过 `termole.on("bell", callback)` 监听提示。每个窗口在 200 毫秒内最多处理一次铃声。可选的 `[bell]` 设置 `command` 指定固定的 Windows 命令行，仅在后台触发，设置 `command-focused = true` 可允许前台触发。任何能输出 BEL 的程序都能触发该命令，请只配置适合自动重复运行的命令。

程序可以发送 `OSC 555 ; ST` 请求闪屏 50 毫秒，颜色和透明度沿用 `flash` 与 `flash-alpha`。该请求独立于 BEL，不触发铃声、通知或外部命令。

用 `OSC 22 ; pointer ST` 请求手形鼠标指针，用 `OSC 22 ; ST` 恢复文本指针。支持常用的 CSS 指针名称，如 `crosshair`、`wait`、`not-allowed` 和 `ew-resize`，按 Windows 系统指针映射。输入时隐藏指针的设置仍然有效。

程序可用 `CSI ? 1042 l` 暂停当前会话的所有 BEL 动作，包括脚本事件和外部命令，用 `CSI ? 1042 h` 恢复。独立的 OSC 桌面通知不受影响。也支持用 `CSI ? 1042 s` 保存开关状态、用 `CSI ? 1042 r` 恢复已保存的状态。终端硬复位后重新启用 BEL。

在已测试的 Windows 11 环境中，ConPTY 会自行回答 `CSI ? 1042 $ p` 状态查询，返回 `CSI ? 1042 ; 0 $ y`（未知模式）。开关、保存和恢复仍然有效。程序临时静音时可先保存状态，结束时再恢复，避免根据查询结果推断原来的设置。

收到 OSC 9、OSC 777 或 OSC 99 通知时，Termole 会按同一焦点策略向 Windows 提交通知请求。设置 `[desktop-notifications]` 的 `enabled = false` 可关闭桌面通知。通知和铃声命令各自每秒最多触发一次。

`OSC 9;标题;正文` 和 `OSC 777;notify;标题;正文` 可省略正文，正文中的分号会保留。Termole 忽略带数字子命令的 OSC 9，例如 Windows Terminal 的进度指令 `OSC 9;4;1;75`。

也可以在 `[desktop-notifications]` 中配置外部通知程序。以下示例假设你已安装支持这些参数的 `notify-helper.exe`。

```toml
[desktop-notifications]
command = 'notify-helper.exe --title ${title} --body ${body} --replace ${replace-id} ${action-argument}'
command-action-argument = '--button ${action-name} ${action-label}'
close = 'notify-helper.exe --close ${id}'
```

省略 `command` 使用 Windows 通知，空字符串关闭显示。可执行文件名必须固定。参数先按 Windows 规则拆分再替换，通知内容来自终端程序，请直接调用接收数据参数的程序，避免把内容传给命令解释器执行。

还可使用 `${app-id}`、`${window-title}`、`${category}`、`${urgency}`、`${expire-time}`（毫秒，未指定时为 -1）、`${muted}`、`${sound-name}` 和 `${icon}`。只有命令引用 `${icon}` 时，Termole 才会把自定义 PNG 写入 Windows 临时目录并传入文件的绝对路径。系统图标直接传名称。图标不可用时传空字符串。辅助程序应在返回动作前关闭文件，通知结束、被替换或启动失败时 Termole 会尝试删除临时文件。`${action-argument}` 必须单独占一个参数，按默认动作 `default`（标签 `Activate`）和从 1 开始的自定义按钮逐个展开。

辅助程序可向标准输出逐行写入 `id=42` 和 `action=2` 或 `default`。首个无前缀数字表示通知编号，后续数字表示按钮。每个窗口跟踪当前通知，更新同一 OSC 99 通知时传入已知编号，否则传入 0。已知编号的通知被关闭时可通过 `close` 请求辅助程序撤销。

重载时，如果外部通知命令、动作参数、关闭命令、工作目录或环境变量发生变化，Termole 会先按原配置清理当前通知。新程序不会收到旧程序分配的通知编号。

OSC 99 支持标题、正文、`e=1` 的 Base64 内容和 `p=?` 能力查询。用 `d=0` 继续分段，最后一段省略 `d` 或设置 `d=1`。每个会话保留一条未完成通知，换用其他 `i` 标识会丢弃旧分段。单段（含元数据，不含 `99;` 前缀）最多 8192 字节，合并后的标题和正文各最多 8192 字节。提交给 Windows 和脚本时，标题和正文分别最多保留 63 和 255 个 UTF-16 代码单元。 同一批输出中交错发出的通知存活查询（`p=alive`）和能力查询（`p=?`）按请求顺序回复。

`p=icon:e=1` 传入 Base64 编码的 PNG。大图可分成多段，每段单独编码，最后一段之前使用 `d=0`。用 `g` 指定缓存名，之后可在同一会话中用相同的 `g` 引用图标。仅上传图标不会弹出通知。每个会话最多缓存 8 张图标，硬复位会清空缓存。每张 PNG 限 256 KiB，宽高各不超过 512 像素。图标不可用时使用默认图标。Windows 端将自定义图标用于临时托盘图标和通知请求，系统可能调整实际显示。

`n` 可传入 Base64 编码的系统图标名，支持 `error`、`warn`、`warning`、`info`、`question` 和 `help`。重复指定时采用第一个能识别的名称，也可配合 `g` 缓存。

`p=buttons` 用 Unicode 行分隔符 U+2028 分隔动作标签。右键点击当前通知的临时托盘图标，可从菜单选择动作。左键点击仍执行默认激活。最多接受 8 个非空标签，合计最多 256 个 UTF-16 代码单元（每个标签含一个结束符）。标签中不能包含 ASCII 控制字符。请求 `a=report` 后，选择动作会返回从 1 开始的编号，默认激活返回空载荷。菜单关闭前通知若已过期或被替换，选择会被忽略。

每个窗口保留一条活动通知。OSC 99 的 `p=alive` 查询该窗口的活动标识，没有活动通知时返回空列表。`i=标识:p=close` 只关闭标识匹配的通知。标识最长 128 字节，可用 ASCII 字母、数字和 `_-+.`。用 `a=report` 请求点击回执，`a=-focus,report` 可同时禁止点击时主动切换前台。用 `c=1` 请求关闭回执。点击时先发送点击回执，再发送关闭回执。窗口每批最多处理 8 条显示通知，另可排队 128 条 `p=alive` 和 `p=close` 请求，控制请求的标识合计最多 8192 字节。超过相应容量的请求会被丢弃。

OSC 99 可用 `o=unfocused` 限定仅在窗口失焦时通知，`o=invisible` 限定窗口隐藏或最小化时通知。`o=always` 仍遵守 `inhibit-when-focused`。`u=0`、`u=1`、`u=2` 分别请求无图标、信息图标和错误图标。默认静音，`s=c3lzdGVt` 请求系统提示音，`s=c2lsZW50` 请求静音。只有标题时，Windows 横幅使用 Termole 作为标题、原始标题作为正文，脚本仍收到原始字段。

`s` 的值为 Base64 编码的 UTF-8 声音名称，最多 255 字节。Windows 通知在系统允许时为 `error`、`warn`、`warning`、`info` 和 `question` 请求对应的系统提示音。其他自定义名称在 Windows 通知中使用默认提示音。外部通知程序通过 `${sound-name}` 收到 `dialog-error`、`dialog-warning`、`dialog-information`、`dialog-question` 或原样传入的自定义名称。系统默认音和静音都传空名称，用 `${muted}` 区分。脚本的 `notification` 和 `notificationClick` 事件提供原始名称 `soundName`（未指定时为空）和布尔值 `muted`。

`w` 按毫秒指定 Termole 清理通知的时间，最大值为 2147483647。省略或写 `w=-1` 时使用 30 秒，`w=0` 关闭本地超时。Windows 仍可自行提前隐藏横幅或抑制声音。

通过启用、焦点和频率检查的通知会触发 `notification`，不保证 Windows 已显示横幅。`notification` 和 `notificationClick` 事件都带有 `title`、`body`、`appName` 和 `category` 字符串、动作标签数组 `buttons` 和所选动作编号 `button`。通知请求和默认激活的编号均为 0。程序可控制这些文本，请勿将它们直接拼入命令行。脚本环境成功替换时会移除旧通知，取消尚未执行的旧回调。

OSC 99 的 `f` 和 `t` 分别指定应用名和分类，值为 Base64 编码的 UTF-8 文本。`f` 采用最后一个有效值，多个 `t` 按顺序用逗号连接。两个字段各限 255 字节，忽略无效或导致超限的值。缺省时脚本收到空字符串。应用名只供脚本读取，不改变 Windows 任务栏分组。

点击当前通知横幅或临时托盘图标时，Termole 默认请求 Windows 恢复并激活发出通知的窗口，触发该窗口的 `notificationClick` 事件。事件表示收到了点击，能否切到前台由 Windows 决定。通知被替换、超时或关闭后，旧回调失效。OSC 消息解析已通过离线测试，实际横幅显示还受 ConPTY 转发和 Windows 通知设置影响，尚未完成桌面验收。

### 从脚本访问文件和环境变量

Zig 版支持在初始化和回调中直接访问小文件。相对路径以 `--script` 指定的入口文件所在目录为准，导入模块中的调用也使用这个目录。也可传入包含盘符的绝对路径。

~~~js
const settings = JSON.parse(termole.readTextFile("./theme.json"));
termole.set("colors.background", settings.background);
termole.bind("F9", () => {
    termole.writeFile("./visible.txt", termole.text("visible"));
});
~~~

- `readTextFile(path)` 返回 UTF-8 字符串，编码无效时抛出异常。`readFile(path)` 返回原始字节组成的 `ArrayBuffer`。
- `writeFile(path, data)` 接受字符串、`ArrayBuffer` 或类型化数组。字符串编码为 UTF-8，数组视图只写入选定范围。父目录须已存在。写入临时文件后原子替换目标，已有内容会被覆盖。
- `getenv(name)` 读取宿主进程的环境变量，不存在时返回 `null`。在 Server 中读取的是 Server 的环境。配置中的 `[environment]` 只影响子进程。

文件路径不能以目录分隔符结尾，最后一段也不能是 `.` 或 `..`。为避免 Windows 自动去掉文件名末尾的点或空格后覆盖其他文件，`writeFile` 会拒绝这类普通路径。

每次读写最多 1 MiB。操作同步执行，慢速存储会阻塞同一宿主的脚本回调。请只加载可信脚本。`--check-config` 也会执行初始化代码，已写入的文件不会随配置检查或重载失败而回滚。

如果 `writeFile` 报告 `TempFileAccessDenied (Windows 5)`，表示创建临时文件时 Windows 拒绝了访问。该操作需要能在目标所在目录创建文件。若报告 `FileReplaceFailed`，请检查目标文件是否只读或正被其他程序独占。

### 从脚本异步读取 HTTP 响应

Zig 版的 `termole.httpGet(url, callback)` 在事件、快捷键或定时器回调中发起 HTTP 或 HTTPS GET 请求，返回任务编号。下面的示例查询本机服务。

```js
termole.on("ready", () => {
  termole.httpGet("http://127.0.0.1:8080/health", result => {
    termole.set("main.title", result.error ?? `HTTP ${result.status} · ${result.body.byteLength} bytes`);
  });
});
```

响应体 `body` 是 ArrayBuffer，最多 4 MiB。收到 404 等 HTTP 响应时仍可读取状态码和正文，`error` 为 `null`。传输失败或正文超限时，`error` 为错误名称，正文为空，未收到状态码时 `status` 为 0。URL 最多 8192 个 UTF-8 字节，不接受内嵌账号密码。

每个脚本环境最多保留 16 个请求，宿主进程最多同时运行 32 个请求线程。`termole.cancelHttp(id)` 成功取消回调时返回 `true`。重载成功或关闭窗口也会取消旧回调。正在执行的 WinHTTP 调用可能在返回或超时后才释放资源。已经发出的请求无法撤回。

### 从脚本异步运行外部程序

在事件、快捷键或定时器回调中调用 `termole.run(command, callback)` 启动后台任务。它返回当前脚本环境内的任务编号。下面的示例按 F9 运行 Windows 的 `ver` 命令，并在标题中显示退出码和输出字节数。

~~~js
termole.set("main.locked-title", true);
termole.bind("F9", () => {
  termole.run("cmd.exe /d /c ver", result => {
    const output = new Uint8Array(result.stdout);
    termole.set("main.title", result.error ??
      ("Exit " + result.code + " · " + output.length + " bytes"));
  });
});
~~~

命令使用 Windows 命令行语法，不自动启动 Shell。含空格的可执行文件路径需加双引号。任务使用配置的工作目录，省略输入时标准输入接到 NUL。

用 `termole.run(command, input, callback)` 可以把选区、其他终端文本或二进制数据交给外部程序。字符串按 UTF-8 编码，不追加换行。传入 `ArrayBuffer` 或类型化数组时，只发送指定缓冲区或视图内的原始字节。调用时复制输入，最多 4 MiB，发送完成后关闭写端。下面的示例按 F10 统计选区的 UTF-8 字节数。

~~~js
termole.set("main.locked-title", true);
termole.bind("F10", () => {
  const selection = termole.text("selected");
  if (selection === null) return;
  const command = 'powershell.exe -NoProfile -NonInteractive -Command "$m=New-Object IO.MemoryStream; [Console]::OpenStandardInput().CopyTo($m); [Console]::Write($m.Length)"';
  termole.run(command, selection, result => {
    if (result.error || result.code !== 0) return;
    const count = String.fromCharCode(...new Uint8Array(result.stdout));
    termole.set("main.title", count + " bytes");
  });
});
~~~

启动失败或输入超限会直接抛出异常。启动成功后，完成回调收到以下字段。

| 字段 | 含义 |
| --- | --- |
| `code` | 进程退出码，未取得时为 `null` |
| `stdout`、`stderr` | 分别保存原始字节的 `ArrayBuffer` |
| `error` | 读写或等待失败时的错误名，正常完成时为 `null`。例如，子进程提前关闭输入管道导致写入失败时返回 `WriteFailed`，仍可通过 `code` 获取退出码 |

每个脚本环境最多同时运行 16 个任务。两条输出流各限 4 MiB，超限会终止任务并返回 `OutputTooLarge`，此时输出可能不完整。主进程结束时，任务内仍在运行的子进程也会结束。

`termole.cancelProcess(id)` 取消任务并跳过完成回调，成功返回 `true`，找不到任务返回 `false`。关闭窗口或成功替换脚本环境时，旧环境的后台任务也会取消。终端中运行的 Shell 和管道任务不受脚本重载影响。

### 从脚本启动管道任务

在会话回调中调用 `termole.run(command, {pipe: true}, callback)`，可在独立的交互窗口中运行 Windows 命令行。它用当前程序的 `--pipe` 参数启动，采用当前配置的工作目录。Server 模式下，新窗口由同一 Server 托管。返回值是脚本任务编号，与 `termole.sessions()` 的会话编号分开使用。

下例先等子程序写出一个字节，再发送三个原始字节并结束输入。子程序读到 EOF 后回显输入，返回 37。

~~~js
termole.bind("F8", () => {
    const command = 'powershell.exe -NoProfile -NonInteractive -Command "$o=[Console]::OpenStandardOutput();$o.WriteByte(1);[Console]::OpenStandardInput().CopyTo($o);exit 37"';
    let bytes = 0;
    const id = termole.run(command, {pipe: true}, result => {
        if (result.error) throw Error(result.error);
        if (!bytes && result.stdout.byteLength) {
            termole.writeTask(id, new Uint8Array([0, 128, 255]));
            termole.endTask(id);
        }
        bytes += result.stdout.byteLength;
        if (result.done) {
            termole.set("main.locked-title", true);
            termole.set("main.title", bytes + " bytes, exit " + result.code);
        }
    });
});
~~~

- `termole.writeTask(id, data)` 接受字符串、ArrayBuffer 或类型化数组。每次最多 4 MiB，返回 `true` 表示已复制并安排写入。上一次写入尚未完成时返回 `false`，本次数据未接收，可稍后用定时器重试。
- 连续发送多块数据时，可用 `termole.writeTask(id, data, true)` 请求一次写入完成通知。返回 `true` 后，等到管道任务回调收到 `result.writeComplete === true` 再提交下一块。写入完成表示本次管道写操作已结束，子程序可能还没读完。请先检查 `result.error` 和 `result.done`。通知可与输出或退出状态一起到达，子程序没有输出时也会触发回调。
- 若同一次轮询发现客户端已退出且写入完成，`writeComplete` 会随 `done=true` 的最终回调一起送达。即使上一次回调中 `done=false`，客户端也可能在下一次写入前退出。此时对仍有任务记录的管道任务调用 `writeTask` 会抛出包含 `InputClosed` 的异常，包括写入空数据。
- `termole.endTask(id)` 让已接收的写入完成后发送 EOF。此后仍可交互和读取输出，再次写入会抛出异常。
- 回调的 `stdout` 和 `stderr` 是本次新增的原始字节，分块边界与行或字符无关。默认程序诊断显示在 管道窗口。使用 `termole.run(command, {pipe: true, stderr: true}, callback)` 可将程序诊断也送到回调的 `stderr`。Termole 自身的诊断始终走 `stderr`。
- 输出到达时 `done` 为 `false`。最终回调的 `done` 为 `true`，通过 `code` 和 `error` 查看退出状态与通道错误。启动 CLI 本身失败会同步抛出异常。
- 与普通后台进程共用 16 个任务名额。`termole.cancelProcess(id)` 或关闭发起窗口会取消该脚本发起的管道任务，不再回调。

以下示例分两次发送数据。子程序在 EOF 后才返回总字节数，脚本无需轮询。

~~~js
termole.bind("F9", () => {
    const command = 'powershell.exe -NoProfile -NonInteractive -Command "$m=New-Object IO.MemoryStream;[Console]::OpenStandardInput().CopyTo($m);[Console]::Write($m.Length)"';
    const chunks = [new Uint8Array(262144), new Uint8Array(262144)];
    let output = "";
    const id = termole.run(command, {pipe: true}, result => {
        if (result.error) throw Error(result.error);
        output += String.fromCharCode(...new Uint8Array(result.stdout));
        if (result.done) {
            termole.set("main.title", output + " bytes, exit " + result.code);
        } else if (result.writeComplete) {
            sendNext();
        }
    });
    function sendNext() {
        if (chunks.length === 0) termole.endTask(id);
        else if (!termole.writeTask(id, chunks.shift(), true)) throw Error("input busy");
    }
    sendNext();
});
~~~

重载失败时原回调继续工作。重载成功时保留管道任务进程、输入通道和任务编号，移除旧回调。任务编号在同一脚本运行时内不重复，只有发起窗口可以用它操作对应的字节流。

用 `termole.pipeTasks()` 查询当前窗口发起的活动任务，在 `reload` 事件中同步调用 `termole.attachTask(id, callback)` 接收后续数据。没有绑定回调时，宿主会继续读取并丢弃输出，以免子程序因管道写满而阻塞。已读取的数据不会重放。

~~~js
termole.on("reload", () => {
    for (const id of termole.pipeTasks()) {
        termole.attachTask(id, result => {
            if (result.done) termole.set("main.title", "Pipe " + id + " exit " + result.code);
        });
    }
});
~~~

### 测试终端双向管道

以下Zig 版命令将输入交给外部 PowerShell 进程。输出应为 `hello`，随后显示退出码 `37`。

~~~powershell
"hello" | .\zig-out\bin\termole.exe --pipe --stderr -e powershell.exe -NoProfile -NonInteractive -Command '[Console]::Write([Console]::ReadLine()); exit 37'
$LASTEXITCODE
~~~

`--stderr` 将外部程序的诊断传给调用方。省略时诊断进入管道窗口。程序退出后窗口自动关闭。

### 试用 Zig 版多窗口 Server

默认独立运行。要让一个进程托管多个窗口，在 PowerShell 中启动 Server 并记下进程号。

~~~powershell
$exe = (Resolve-Path .\zig-out\bin\termole.exe).Path
$server = Start-Process $exe -ArgumentList '--server' -WindowStyle Hidden -PassThru
$server.Id
~~~

`-s` 是 `--server` 的简写。自动化调用可启动 `termole -s -p 1`，从标准输出读取一行十进制 PID。Server 建好监听管道后才写出这一行。`-p 2` 写入标准错误。标准流重定向到管道或普通文件时，写完即关闭该输出端，调用方无需等待 Server 退出。重定向生成的文件由调用方管理。

也可用 `--server --print-pid=termole.pid` 独占新建 PID 文件。文件已存在时启动失败，原文件保持不变。Windows 在 Server 退出或被终止后自动删除该文件。读取时需允许共享写入和删除，例如使用 .NET 的 `[IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete`。纯数字文件名请加路径前缀，如 `./123`。

在同一登录会话、同一权限级别下，从不同的 PowerShell 窗口运行客户端。把下面的 1234 换成上一步的进程号。每个客户端等待自己的窗口结束并返回对应的退出码。

~~~powershell
.\zig-out\bin\termole.exe --client 1234 -- pwsh.exe -NoProfile
"hello" | .\zig-out\bin\termole.exe --client 1234 --pipe --stderr -e powershell.exe -NoProfile -NonInteractive -Command '[Console]::Write([Console]::ReadLine()); exit 37'
~~~

`--client PID` 放在其他选项之前。相对配置路径和初始工作目录以客户端目录为基准。默认使用 Server 环境，客户端等待任务结束，关闭客户端会结束对应任务。所有窗口关闭后 Server 仍在运行，可回到启动它的 PowerShell 中执行 `Stop-Process -Id $server.Id`。

当前源码新增两个客户端选项。请使用同一构建的客户端和 Server。

- `-E`（`--client-environment`）让本次窗口的子进程以调用方环境为基础，保留终端默认处理和配置、脚本的显式覆盖。环境快照最多 1,048,576 个 UTF-16 码元，可能包含敏感变量。仅对可信的本机 Server 使用。
- `-N`（`--no-wait`）在普通终端启动成功后返回 0，窗口继续运行，启动失败仍报错。此时无法取得子进程最终退出码。管道任务不接受此选项。

例如 `termole --client $server.Id -E -N -- cmd.exe` 使用当前 PowerShell 的环境打开命令提示符，并在启动后把控制权交还给 PowerShell。

使用 `termole reload PID` 重载 Server 时，`PID` 为 Server 的进程号。Termole 跳过没有配置来源的窗口，逐窗读取配置、执行入口脚本并校验设置。提交前会为变更的字体和布局创建渲染资源，测量字符网格，并检查新脚本环境能否接管正在运行的管道任务。已准备好的窗口暂停执行旧脚本回调，终端输入输出继续。取消重载后恢复处理排队的回调，提交成功后丢弃旧回调。任一窗口准备失败，所有窗口继续使用原配置和脚本，共享数据也会保留。脚本已经产生的文件写入等外部副作用无法撤销。

全部加载成功后，Termole 逐窗应用新设置。若在应用阶段遇到窗口退出、超时或系统资源错误，已经应用的窗口可能保留新设置。

### 在托管窗口间共享插件数据

同一 Server 按需创建一个 QuickJS 运行时，串行执行脚本。各窗口分别加载入口模块，保留各自的全局变量、事件监听器、快捷键和定时器。事件、快捷键和定时器回调可以使用 `termole.sharedSet(key, value)` 和 `termole.sharedGet(key)` 交换 JSON 数据。例如，用同一个脚本启动多个客户端，按启动回调的执行顺序为窗口编号。

~~~js
termole.set("main.locked-title", true);
termole.on("ready", () => {
  const n = (termole.sharedGet("example/windows") ?? 0) + 1;
  termole.sharedSet("example/windows", n);
  termole.set("main.title", "Termole " + n);
});
~~~

键为字符串，建议加上插件名称以免冲突。读取不存在的键得到 `undefined`。每次读取都得到独立副本，修改后需再次写入。初始化期间不能访问共享数据。关闭单个窗口不会删除数据，独立运行的进程之间也不会共享数据。

成功重载脚本会清空整个运行时的共享数据。批量重载时，在第一个脚本成功替换后清空一次。单独重载 TOML 不影响共享数据。脚本回调已写入的数据不会因回调后续抛错而撤销。

### 从脚本管理同一宿主中的会话

在事件、定时器或快捷键回调里调用 `termole.sessions()`，可以列出同一进程中的活动会话，包括未加载脚本的窗口。每条记录包含数字编号 `id`、是否为当前窗口 `current` 和是否启用了管道 `pipe`。编号在进程内不重复，关闭后失效。独立运行时只能看到当前会话。

Zig 版接口 `termole.sessionInfo()` 返回当前会话的状态快照，传入编号可查询同进程的其他会话。无效或已关闭的编号会抛出异常。快照包含 `id`、网格尺寸 `cols` 和 `rows`、是否处于备用屏幕 `alternateScreen`、终端可见性 `visible`，以及程序报告的标题 `title` 和 OSC 7 目录 `directoryUri`。后两项缺失时为 `null`。标题可能与窗口实际显示的标题不同。目录保留原始 URI，可能指向远程主机。两项均来自终端输出，请勿直接拼入命令行。

下面的示例按 F8 读取其他终端的可见文本，并将含有 `Build failed` 的会话编号显示在当前窗口标题中。

~~~js
termole.set("main.locked-title", true);
termole.bind("F8", () => {
  const failed = termole.sessions()
    .filter(s => !s.current && !s.pipe)
    .filter(s => termole.text("visible", s.id).includes("Build failed"));
  termole.set("main.title", failed.length
    ? "Build failed in " + failed.map(s => s.id).join(", ")
    : "No visible build failures");
});
~~~

可给 `termole.text(source, id)`、`termole.send(data, id)` 和 `termole.select(x1, y1, x2, y2, id)` 指定目标。用 `termole.select(id)` 清除目标选区，`termole.closeSession(id)` 请求关闭窗口并结束任务。向其他窗口发送输入或修改选区时，操作由目标窗口异步处理，立即读取可能仍得到旧内容。目标窗口开始关闭后，尚未执行的排队命令会被丢弃。向正在关闭的窗口提交新命令、使用无效编号或队列已满时会抛出异常。每个窗口最多排队 256 个请求，待发送输入和新窗口命令行合计最多 1 MiB。

在快捷键、事件或定时器回调里调用Zig 版 `termole.openTerminal(command, id)`，可从指定会话打开一个新终端。省略 `id` 时以当前窗口为来源。省略命令或传入 `null` 时使用新窗口配置中的 Shell，也可以传入完整的 Windows 命令行。

~~~js
termole.bind("F7", () => termole.openTerminal());
termole.bind("F8", () => termole.openTerminal("powershell.exe -NoProfile"));
~~~

新窗口沿用 `spawn-terminal` 的工作目录选择规则，优先使用 OSC 7 报告且可访问的本地目录。它会重新加载来源窗口的配置文件、入口脚本和 CLI 覆盖项。避免在 `ready` 回调中无条件开窗，否则新窗口也会触发相同操作。独立模式会启动新进程，托管模式会连接同一个 Server。调用返回仅表示请求已入队，托管窗口启动后可用 `termole.sessions()` 查询。

Zig 版的 `termole.setWindowMode(mode, id)` 向指定会话的窗口发送异步请求，省略 `id` 时操作当前窗口。可选模式为 `"windowed"`（普通窗口）、`"maximized"`、`"minimized"` 和 `"fullscreen"`。重复指定同一模式不会反向切换。调用返回表示请求已入队，窗口尺寸可能稍后才更新。

~~~js
termole.bind("F8", () => termole.setWindowMode("fullscreen"));
termole.bind("F9", () => termole.setWindowMode("windowed"));
~~~

同一 Server 中的可信脚本可以读取其他会话的终端内容、向其发送命令或关闭它们。需要隔离时请使用独立进程。

## 三种使用场景

| 场景 | 谁发起 | 数据如何流动 |
| --- | --- | --- |
| Terminal | 用户打开终端 | 在窗口中输入命令，查看 Shell 或 TUI 的输出 |
| Pipe | 用户触发终端快捷键 | 把终端文本单向发送给外部命令，例如用编辑器打开选中的路径 |
| `--pipe` | 脚本或桌面程序 | 调用方向 TUI 发送数据，用户在独立窗口交互，结果返回调用方 |

例如，PowerShell 可以把文件名交给 fzf。Termole 提供交互窗口，fzf 负责搜索和选择。选定文件后，PowerShell 拿到路径，可以继续打开编辑器或执行其他操作。

[设计索引](docs/design/README.md) · [开发与验证规则](AGENTS.md) · [项目许可](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
