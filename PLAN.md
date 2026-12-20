# Termole Zig 重写计划

在 Windows 10 1809 及以上 x64 系统上用 Zig 实现 foot 可迁移功能与 [SPEC.md](SPEC.md) 所列能力的超集。用户可以独立运行 Shell 和 TUI，也可以从桌面工作流调用 Applet，通过标准流交换数据并取得退出状态。

## 已确认范围

- 以 foot 1.28.0 为正式验收基线，逐项对照可迁移能力，见规格第 4 节。
- 按规格第 3–6 节交付 Terminal、Pipe、Applet 和可选的 Client/Server 模式。CLI 是外部程序的公开入口。
- 按第 7–10 节交付共享窗口与渲染、TOML 配置、QuickJS 扩展和保留会话的手动热重载。
- 自研代码使用 Zig，通过 [build.zig](build.zig) 集成依赖。Terminal 与 Applet 共用 libghostty-vt。平台差异按 Windows 原生机制处理，范围边界见第 11 节。

## 已有成果

截至 2026-12-18，Zig 开发版仍在本地工作区，包含未跟踪源码。接续时保留现有修改。可用行为与命令见 [README.md](README.md)，完整功能覆盖尚未验收。

### 上个对话

- 建立 Zig 构建、VT 离线回放、ConPTY 会话和 Win32 窗口，接入 Direct2D 渲染、字体、输入、选区、回滚、搜索和 Sixel。
- 实现独立与 Server 托管运行、Applet 双向原始字节流和 Pipe。已有进程退出、并发读写和窗口隔离测试。
- 接入 TOML、QuickJS、脚本事件与异步任务。补充重载失败时保留已有请求、快捷键和命令状态的回归测试。
- 完善 OSC 8 链接分组、跨行识别、矩形编辑和超长地址处理。中断时正在准备真实桌面复验。

### 本轮

- 将 Ctrl+A 等按键测试的修饰键状态固定，保留 Windows 字符转换与真实 ConPTY 字节校验。关闭输入专项测试的运行结果缓存。
- URL 标签按不同目标分配，重复地址共享按键。增加主键盘数字和数字小键盘输入，覆盖多键前缀及退格。
- Applet 测试分别检查窗口隐藏与句柄销毁，等待期间核对同一 Server 上的另一个窗口仍可用。ConPTY 探针增加失败阶段和字节位置诊断。

## 验收记录与缺口

本机使用 Zig 0.17.1。以下结果来自本轮开发，按 [AGENTS.md](AGENTS.md) 区分自动测试、真实桌面和未验证场景。

| 检查 | 最近结果 | 尚需核实 |
| --- | --- | --- |
| `zig build test install` | 70/70 步成功，窗口测试 168 项通过、1 项跳过。真实桌面 DEC 5 反色与 Sixel 像素检查通过 | 其余可见行为需逐场景核对，尤其是链接标签、输入和选区 |
| `zig build test-input` | 禁用运行结果缓存后连续 5 轮各 26/26 通过 | 首次 Ctrl+A 失败根因未证实。与完整套件同时运行时曾出现剪贴板确认框失败，复测应分开运行 |
| `zig build test-clipboard` | 默认套件跳过的独立用例在创建私有窗口站时收到 Windows 错误 5 | 真实延迟渲染及授权失效路径仍未验收 |
| ConPTY 模式探针 | 曾在预期 ESC 时收到 `0x63`，增强诊断后复测通过 | 若复现，保留阶段、偏移及收发字节，定位偏差来源 |
| 格式与差异 | 改动的 Zig 文件通过 `zig fmt --check`，`git diff --check` 通过 | Git 差异检查不覆盖未跟踪文件 |

## 功能对照清单

### 对照口径

本地 `.local/foot-research/meson.build` 第 2 行声明版本 1.28.0。下文 F、C、I、V 分别指该源码树 doc 下的 foot.1.scd、footclient.1.scd、foot.ini.5.scd、foot-ctlseqs.7.scd，数字为行号。Zig 位置省略 `src/` 和 `.zig`，hosted 指 `tests/hosted.zig`，build 指根目录构建文件。静态对照的行号对应建立清单时的工作区，本阶段实测行号对应修复后的工作区。

“有”表示已定位对应实现或针对性测试，“适配”表示有 Windows 对应路径，“部分”和“缺”分别表示已有明确差异和未找到对应入口。“通过”仅指列出的场景已验证。其余条目除上方实测记录外均为静态对照，末栏给出复验方法或差异。相同来源、实现和验证方法的项并列，每个键和动作分别核对。平台项保留原因。

### 配置与动作

I 的分区和名称标识预期行为，Termole 使用 TOML。配置先用 `-C` 核对合法值、非法值与覆盖，再检查实际行为。键盘、鼠标、搜索分别核对默认组合、重绑、取消绑定及冲突。画面变化需像素证据。

#### main

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 36 `shell`、42 `login-shell`、46 `term` | 启动命令、登录语义和终端名 | config:853,1155 / session:94 | 适配，检查指定命令与默认 Shell 环境 |
| 50 `font`、`font-bold`、`font-italic`、`font-bold-italic` | 四种字形及回退列表 | config:1176 / window:393,450,477 | 适配，DirectWrite 字族、粗斜体及字号，未证实完整 fontconfig 语法 |
| 97 `font-size-adjustment` | 缩放步长 | config:1111 / window:352 | 有，点、像素、百分比 |
| 110 `include` | 文件包含顺序与失败回滚 | config:687 / script:2049 | 有，检查嵌套及覆盖顺序 |
| 124 `line-height`、141 `letter-spacing`、152 `horizontal-letter-offset`、`vertical-letter-offset`、162 `underline-offset`、177 `underline-thickness`、189 `strikeout-thickness` | 网格几何、偏移和装饰线 | config:1162–1174 / window:417 | 有，跨 DPI 像素待验 |
| 201 `gamma-correct-blending` | 伽马混合 | config:1016 / window:581 | 有，分别核对开关下的文字边缘 |
| 234 `uppercase-regex-insert` | 大写选择后插入匹配 | config:1021 / window:7436 | 有，Shift 选择后核对粘贴内容 |
| 241 `box-drawings-uses-font-glyphs` | 框线字形来源 | config:871,1855 / window:1255 | 有，比较字体与自绘 |
| 268 `dpi-aware` | 缩放感知 | config:1108 / window:500 | 适配，Windows DPI 与原始像素 |
| 297 `pad` | 内边距 | config:308,1160 / window:331 | 有，检查非对称边距 |
| 334 `resize-delay-ms`、357 `resize-by-cells`、372 `resize-keep-grid` | 调整延迟、按格吸附、保持网格 | config:1118–1125 / window:310,370 | 有，拖动与跨屏待验 |
| 384 `initial-color-theme` | 初始主题 | config:942,784 | 有，核对启动时深浅色 |
| 397 `initial-window-size-pixels`、410 `initial-window-size-chars`、426 `initial-window-mode` | 初始像素、行列与窗口状态 | config:1126–1130 / main:134–145 | 有，核对 CLI 优先级 |
| 430 `title`、433 `locked-title` | 标题与锁定 | config:1140,1152 / vt:6962 | 有，应用改标题时检查锁定 |
| 437 `app-id` | 应用标识 | config:1137 / window:56 | 适配，Windows 任务栏标识 |
| 443 `toplevel-tag` | 合成器顶层标签 | main:93–169 | 平台项，Wayland 窗口分类标签无直接映射 |
| 448 `bold-text-in-bright` | 粗体提亮 | config:864,1871 | 有，核对索引色与真彩色 |
| 460 `word-delimiters` | 分词边界 | config:1144 / vt:8189 | 有，双击与搜索对照 |
| 465 `selection-target` | 选区写入目标 | config:1142 / window:6842 | 适配，核对主选区与系统剪贴板 |
| 469 `workers` | 绘制线程数 | config:1113,1380 | 部分，限制位图缩放及色深回退的 CPU 工作，未控制 GPU |
| 479 `utmp-helper` | 登录记账 | session:79–104 | 平台项，Windows 无 Unix utmp |

#### environment

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 506 `name` | 自定义子进程变量 | config:854,1298 | 有，name 指变量名，核对覆盖和非法名称 |

#### security

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 513 `osc52` | 剪贴板访问策略 | config:1010 / window:7246,8652 | 有，独立延迟渲染受阻 |

#### bell

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 540 `system`、547 `urgent`、560 `notify`、569 `visual`、573 `command`、577 `command-focused` | 响铃、请求关注、通知、闪屏及命令焦点规则 | config:1031–1044,1683 / vt:7104 | 适配，核对有无焦点及限频 |

#### desktop-notifications

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 583 `command`、763 `command-action-argument`、815 `close`、833 `inhibit-when-focused` | 通知命令、动作、关闭和焦点抑制 | config:1051–1068 / script:2991 | 适配，Windows 托盘与外部命令，系统横幅待验 |

#### scrollback

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 841 `lines`、846 `multiplier`、850 `indicator-position`、858 `indicator-format` | 历史容量、滚动倍率与指示器 | config:1227–1240,1456 / window:785 | 有，检查顶端、底端及自定义格式 |

#### url

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 869 `launch` | URL 启动命令 | config:1069–1089 / window:6673 | 缺，未提供自定义 URL 启动模板。内置入口确认后仅打开 HTTP(S) |
| 873 `osc8-underline`、886 `style` | OSC 8 下划线时机和样式 | config:1085–1088,1714 | 有，核对普通及标签模式 |
| 894 `label-letters` | 标签字符集 | config:1075 / window:5348,7458,8442 | 部分，限 2–36 个不重复 ASCII 字母数字，忽略大小写 |
| 904 `regex` | URL 首捕获组 | config:1070 / regex:172,205 | 有，POSIX ERE 全语法兼容性待验 |

#### regex

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 933 `launch`、937 `regex` | 命名规则、首捕获组与启动模板 | regex:217,249–254 / script:2089 | 有，验证参数引用、空匹配和多目标 |

#### cursor

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 952 `style`、957 `unfocused-style`、966 `blink`、970 `blink-rate`、975 `beam-thickness`、981 `underline-thickness` | 光标形状、失焦、闪烁与粗细 | config:1090–1106,1733 / vt:7008 | 有，焦点切换及像素待验 |

#### mouse

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 995 `hide-when-typing`、999 `alternate-scroll-mode` | 输入隐藏指针与备用屏滚动 | config:1004 / window:7576 | 有，比较应用捕获和本地滚动 |

#### touch

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1019 `long-press-delay` | 长按后拖选 | config:996 / window:8938 | 有，真实触屏未验 |

#### colors-dark, colors-light

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1044 `cursor`、1053 `foreground`、1057 `background` | 光标、前景与背景 | config:1208–1217,1349 | 有，检查深浅主题及反色 |
| 1061 `regular0…regular7`、1067 `bright0…bright7`、1073 `dim0…dim7`、1104 `0…255`、1110 `sixel0…sixel15` | 调色板及 Sixel 初值 | config:645,937,1202,1884 / vt:67 | 有，覆盖索引范围、别名和重置 |
| 1116 `alpha`、1120 `alpha-mode`、1135 `blur` | 透明度、作用区域和模糊 | config:1193–1198,1774 | 适配，桌面合成结果待验 |
| 1143 `dim-blend-towards` | 暗色混合目标 | config:933,1871 | 有，核对显式与派生暗色 |
| 1151 `selection-foreground`、`selection-background`、1155 `jump-labels`、1160 `scrollback-indicator`、1165 `search-box-no-match`、1170 `search-box-match`、1175 `urls`、1179 `flash`、1182 `flash-alpha` | 选区、标签、历史、搜索、链接和闪屏色 | config:1191–1222,1349 | 有，各状态像素待验 |

#### csd

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1205 `preferred`、1216 `size`、1222 `color`、1225 `font`、1231 `hide-when-maximized`、1236 `double-click-to-maximize`、1240 `border-width`、1245 `border-color`、1250 `button-width`、1254 `button-color`、1258 `button-minimize-color`、1262 `button-maximize-color`、1266 `button-close-color` | 装饰方式、标题栏、边框及窗口按钮 | config:949–992 / window:83,212,2370 | 适配，核对最大化隐藏、双击和按钮状态 |

#### key-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1324 `noop` | 空动作 | bindings:33 / window:7818 | 有，核对按键消费 |
| 1328 `scrollback-up-page`、1332 `scrollback-up-half-page`、1335 `scrollback-up-line`、1338 `scrollback-down-page`、1342 `scrollback-down-half-page`、1345 `scrollback-down-line`、1348 `scrollback-home`、1351 `scrollback-end` | 历史逐页、半页、逐行和首尾 | bindings:22 / window:7818 | 有，检查边界和方向 |
| 1354 `clipboard-copy`、1358 `clipboard-paste`、1361 `primary-paste` | 剪贴板与主选区 | bindings:4 / window:7818 | 适配，验证复制及两种粘贴 |
| 1365 `search-start` | 开启搜索 | bindings:4 / window:6406 | 有，核对进入和取消 |
| 1368 `font-increase`、1372 `font-decrease`、1376 `font-reset` | 放大、缩小和复位 | window:352,7818 | 有，按步长往返 |
| 1379 `spawn-terminal`、1384 `minimize`、1387 `maximize`、1390 `fullscreen` | 新终端与窗口状态 | window:7774,7818 | 适配，核对工作目录、托管关系及还原 |
| 1393 `pipe-visible`、`pipe-scrollback`、`pipe-selected`、`pipe-command-output` | 四种 Pipe 文本来源 | bindings:38–41 / window:7818 | 有，见规格第 5 节对照 |
| 1417 `show-urls-launch`、1422 `show-urls-persistent`、1426 `show-urls-copy` | 打开、连续打开及复制链接 | window:6673,7418,7436 | 部分，打开受协议限制，复制与持续模式分开验证 |
| 1432 `regex-launch`、1452 `regex-copy` | 正则动作 | bindings:309 / window:7422 | 有，检查命名规则和多目标 |
| 1458 `prompt-prev`、1462 `prompt-next` | 前后提示符 | vt:7605 / window:7818 | 有，核对历史边界 |
| 1466 `unicode-input` | Unicode 输入 | window:5614,8095 | 有，检查有效码点、取消和非法输入 |
| 1492 `color-theme-switch-dark`、`color-theme-switch-light`、`color-theme-toggle` | 主题切换 | config:784 / window:7818 | 有，核对强制与切换 |
| 1511 `quit` | 退出 | bindings:4 / window:7818 | 有，核对只关闭目标窗口 |

#### search-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1520 `cancel`、1525 `commit`、1531 `find-prev`、1535 `find-next` | 结束、提交及查找方向 | bindings:468 / window:6406 / vt:7339 | 有，检查空查询、大小写与回绕 |
| 1539 `cursor-left`、1543 `cursor-left-word`、1547 `cursor-right`、1551 `cursor-right-word`、1555 `cursor-home`、1559 `cursor-end` | 字符、词和首尾移动 | bindings:468 / window:6406 | 有，宽字符与组合字符待逐键验 |
| 1563 `delete-prev`、1566 `delete-prev-word`、1570 `delete-next`、1573 `delete-next-word`、1577 `delete-to-start`、1580 `delete-to-end` | 双向按字、词及行段删除 | bindings:468 / window:6406 | 有，检查空行及端点 |
| 1583 `extend-char`、1587 `extend-to-word-boundary`、1591 `extend-to-next-whitespace`、1595 `extend-line-down`、1598 `extend-backward-char`、1602 `extend-backward-to-word-boundary`、1606 `extend-backward-to-next-whitespace`、1610 `extend-line-up` | 双向扩展命中范围 | window:6406 / vt:7374 | 有，核对换行、词、空白和整行 |
| 1613 `clipboard-paste`、1617 `primary-paste`、1621 `unicode-input` | 搜索中粘贴与码点输入 | bindings:468 / window:6406 | 有，检查输入仅改变查询 |
| 1625 `scrollback-up-page`、1629 `scrollback-up-half-page`、1632 `scrollback-up-line`、1635 `scrollback-down-page`、1639 `scrollback-down-half-page`、1642 `scrollback-down-line`、1645 `scrollback-home`、1648 `scrollback-end` | 搜索中滚动 | bindings:468 / window:6406 | 有，检查滚动后保留查询 |

#### url-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1659 `cancel`、1663 `toggle-url-visible` | 取消和显示实际目标 | bindings:569 / window:7436 | 有，核对动作优先级 |

#### text-bindings

I 1677–1706 任意文本与 `\xNN` 原始字节对应 bindings:276–306、window:7982。已有多组合映射，核对非 ASCII 文本和零字节。XKB 键名按 Win32 虚拟键适配，未逐个验证别名。

#### mouse-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1723 `BTN_WHEEL_BACK`、`BTN_WHEEL_FORWARD`、1728 `BTN_WHEEL_LEFT`、`BTN_WHEEL_RIGHT` | 水平与垂直滚轮 | mouse_bindings:6 / window:9224 | 有，核对高精度滚动及换向 |
| 1736 `selection-override-modifiers` | 覆盖应用鼠标捕获 | mouse_bindings:75 / window:7576 | 有，核对修饰键精确匹配 |
| 1750 `scrollback-up-mouse`、1758 `scrollback-down-mouse` | 本地滚动 | window:7696 | 有，核对倍率与小数累积 |
| 1766 `select-begin`、1771 `select-begin-block`、1776 `select-word`、1783 `select-word-whitespace`、1790 `select-quote`、1817 `select-row`、1822 `select-extend`、1828 `select-extend-character-wise` | 拖选、矩形、分词、引号、整行及扩选 | window:7696 / vt:8189,8254 | 有，核对反向拖动及多击 |
| 1834 `primary-paste`、1837 `font-increase`、1841 `font-decrease` | 中键粘贴与滚轮缩放 | mouse_bindings:131 / window:7696,7814 | 有，核对重绑和冲突 |

#### tweak

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1860 `scaling-filter` | 位图缩小滤镜 | config:898,1800 | 有，输出像素待逐滤镜比对 |
| 1868 `overflowing-glyphs` | 允许宽字形溢出邻格 | config:915 / window:581 | 有，核对相邻空格与非空格 |
| 1886 `render-timer` | 绘制耗时输出 | config:906,1792 | 有，核对输出位置 |
| 1892 `box-drawing-base-thickness`、1899 `box-drawing-solid-shades` | 线宽及阴影块 | config:920,1855 / window:1255 | 有，核对小字号边界 |
| 1909 `delayed-render-lower`、`delayed-render-upper` | 合并绘制上下限 | config:891,1756 / window:867 | 有，核对空闲与连续输出 |
| 1975 `damage-whole-window` | 全窗口重绘 | config:877 | 有，比较局部与全帧结果 |
| 1990 `grapheme-shaping`、2010 `grapheme-width-method` | 字素整形及宽度 | config:882,915 / vt:6655 | 适配，核对 ZWJ、组合符及宽度策略 |
| 2028 `font-monospace-warn` | 非等宽字体警告 | config:886 | 有，日志触发待验 |
| 2039 `max-shm-pool-size-mb`、2083 `min-stride-alignment` | 共享内存池及行步长 | window:91 | 平台项，Wayland SHM 分配策略不适用 DXGI |
| 2109 `sixel` | Sixel 开关 | config:910 / vt:26 | 有，核对禁用时不吞后续查询 |
| 2113 `dim-amount`、2116 `bold-text-in-bright-amount` | 暗化和提亮强度 | config:926,1871 | 有，核对上下限和主题切换 |
| 2121 `surface-bit-depth` | 表面色深 | config:902,1813 | 适配，核对 10 位及回退 |
| 2145 `pre-apply-damage` | 预应用脏区 | window:91 | 平台项，Wayland 缓冲提交机制不适用 DXGI |

### 控制序列

V 表中每个序列按起始行列出，连续同类项共用一行。本阶段对 45 项使用整段和逐字节输入，分别核对文本、光标、响应或像素。真实 ConPTY 和窗口证据单列。

| V 行号 | 序列与行为 | 结论、证据及复验 |
| --- | --- | --- |
| 26 | BEL 响铃 | 有 vt:6324，核对 1042 及焦点策略 |
| 29、32、35、39、42、45 | BS、HT、LF、VT、FF、CR | 通过 vt:6045–6049，退格、反向换行、制表、底行滚动和回车 |
| 48、51 | SO、SI 切换 G1/G0 | 通过 vt:6053，G1 图形与 G0 ASCII 交替 |
| 64、68 | DECSC、DECRC 保存恢复光标 | 有 vt:6280，交错保存模式和位置 |
| 72 | RIS 硬复位 | 有 vt:54,6962，核对图像、标题栈及主题 |
| 76、81、86、90 | IND、NEL、HTS、RI | 通过 vt:6047,6050–6052，制表位及顶底边距 |
| 95、99 | SS2、SS3 单次调用字符集 | 通过 vt:6054，G2、G3 仅影响下一字符 |
| 103、107 | DECKPAM、DECKPNM 小键盘切换 | 有 vt:942，核对数字与应用编码 |
| 111、116、120、124 | SCS 指定 G0、G1、G2、G3 | 通过 vt:6053–6054,6062，四组字符集指定和复位 |
| 144、146、148、150、152、154、156、158、160、162、164、166、168、170、172、174、176 | SGR 0、1–5、7–9、21–25、27–29 | 有 vt:5679，核对复位、粗暗斜体、下划线变体、闪烁、反色、隐藏及删除线 |
| 178、180、182、184、186、188、190、192、194、196 | SGR 30–37、38、39、40–47、48、49、58、59、90–97、100–107 | 有 vt:5518,5679，核对前景、背景、下划线索引及默认色。V199–223 的 RGB 和索引色需分别验证冒号与分号 |
| 233、236、239、242 | DECSET、DECRST、XTSAVE、XTRESTORE | 有 vt:1114,6280,6298，混合模式保存、复位、查询 |
| 253 | ?1 应用方向键 | 有 vt:804,942，比对普通与应用序列 |
| 256、259、262 | ?5 反色、?6 原点、?7 自动换行 | 通过 window:3043、hosted:1623 验证反色，vt:6055–6061 验证原点和换行，hosted:430 核对真实行尾光标 |
| 265、268、271 | ?12 闪烁、?25 可见、?45 反向换行 | 有 vt:7008,7036 / hosted:417，分别核对光标像素、退格和软复位 |
| 274、277 | ?47 备用屏、?66 应用小键盘 | 有 vt:7719,942，检查切换与恢复 |
| 280 | ?1000 点击报告 | 有 vt:356，检查按下与释放 |
| 283 | ?1001 高亮跟踪 | 基线差异，foot csi.c:650 报永久关闭，核对查询响应即可 |
| 286、289 | ?1002 拖动、?1003 全移动 | 有 vt:356，比较有无按键时的移动 |
| 292 | ?1004 焦点报告 | 有 vt:7060，失焦与恢复不改变视口 |
| 295、298、301、304 | ?1006 SGR、?1007 备用屏滚动、?1015 urxvt、?1016 像素鼠标 | 有 vt:356 / window:7576，逐项比较编码、单元格和像素坐标 |
| 307、310、313 | ?1034 高位 Meta、?1035 Num Lock、?1036 ESC 前缀 | 有 vt:955 / window:4208，核对锁定与 Unicode 字节 |
| 316 | ?1042 铃声开关 | 有 vt:6324，检查屏蔽与复位 |
| 319、322、325 | ?1047 备用屏、?1048 光标、?1049 组合 | 有 vt:6280,7719,7769，检查别名与内容隔离 |
| 328 | ?1070 Sixel 私有色表 | 有 vt:67，检查共享色表保留 |
| 331 | ?2004 括号粘贴 | 有 vt:2518,6283，核对前后缀和普通粘贴差异 |
| 334 | ?2026 同步输出 | 有 vt:26,1824，检查批次结束才呈现 |
| 337 | ?2027 字素处理 | 有 vt:1871,1985，比较组合字符宽度 |
| 340、343 | ?2031 主题、?2033 可见性订阅 | 有 vt:7142,7166，核对初值、变化及退订 |
| 349 | ?2048 带内尺寸通知 | 有 hosted:464，检查行列及像素随调整更新 |
| 352 | ?8452 图像右侧定位 | 有 vt:97，比较图像后光标 |
| 355 | ?737769 输入法 | 有 vt:6257，核对保存、恢复及重置 |
| 369、372、376、380、384、388、391、394、397 | CSI t 的 11、13、13;2、14、14;2、15、16、18、19 | 有 vt:8725，检查窗口状态、两个零坐标、网格与窗口像素、屏幕像素、单元格及两种字符尺寸 |
| 400 | CSI 20t 图标标签 | 基线差异，foot csi.c:1289 明示未实现 |
| 403、406、409、412、415、418 | CSI 22/23 t 标题栈，默认、1、2 | 有 vt:6962，核对标题与嵌套。图标参数单独核对 foot csi.c:1405–1430 |
| 428 | DA 主设备属性 | 通过 vt:6125，Sixel 开关与四种 OSC 52 策略组合。session:630 核对 ConPTY 启动查询 |
| 433、437、441、445 | CUU、CUD、CUF、CUB | 通过 vt:6055,6063，四方向默认步长和越界截断 |
| 449、453、457 | TBC、HVP、CUP | 有 vt:5988,6017，核对清制表位与绝对定位 |
| 461、465 | ED、EL | 通过 vt:6069–6074,6105，前后、整行、整屏和清历史保留视口 |
| 470、475 | SM、RM 的 4 插入模式 | 有 vt:6298,6672，比较插入与覆盖 |
| 480 | DSR 状态及位置 | 有 vt:6017 / hosted:409，检查原点与边距 |
| 485、489、493、497、501 | IL、DL、DCH、ICH、ECH | 通过 vt:6075–6082，区域插删、宽字右移与擦除 |
| 505 | DA2 次设备属性 | 有 hosted:409–413，核对固件响应 |
| 510 | DECSTR 软复位 | 有 hosted:417–419，核对键盘、IME 及色表 |
| 514、520 | DECRQM 私有及 ANSI 模式 | 有 vt:6298，已知、未知、分段及顺序 |
| 525、530、535、540、545 | DECCARA、DECRARA、DECCRA、DECFRA、DECERA | 有 vt:6064,6103,6172,6226，核对矩形属性、反色、重叠复制、填充、擦除 |
| 550、554、558 | SD、SCOSC、SCORC | 通过 vt:6067–6068，局部下滚及光标保存恢复 |
| 562、566 | DECSCUSR、DA3 | 有 vt:7036 / hosted:409–413，检查光标样式及设备标识 |
| 571、575、579、583、587、591、595、600 | VPA、VPR、HPR、CNL、CPL、HPA、CHA、SU | 通过 vt:6056,6064–6066，绝对与相对定位、列截断及上滚 |
| 604、608 | CHT、CBT | 有 vt:5988，检查正反跳转末端 |
| 612 | REP 重复前一字符 | 通过 vt:6083，ASCII 与双列字符按指定或默认次数重复 |
| 616 | XTSMGRAPHICS | 有 vt:6，查询、重设及图像限制 |
| 620 | XTVERSION | 有 hosted:403–408，返回 Termole 版本 |
| 625、630、634 | modifyOtherKeys 设置、查询、复位 | 有 vt:2334,8623 / window:4208，比较等级及 Kitty 优先级 |
| 640、644、648、652 | Kitty 键盘查询、压栈、出栈、更新 | 有 vt:787,849,924，核对事件类型、备用键和关联文本 |
| 656、660、664 | 调色板压栈、出栈、报告 | 有 vt:5747,5780，检查槽位、越界和窗口隔离 |
| 669、676 | ?996n 主题、?998n 可见性 | 有 vt:7142,7166，查询不增加订阅 |
| 691、694、697 | OSC 0、1、2 图标与标题 | 适配 vt:6981，核对 0/2 更新标题，foot osc.c:1305 忽略 1 |
| 700 | OSC 4 索引色 | 有 vt:5833，核对 256 项批量查询 |
| 705 | OSC 7 工作目录 | 有 vt:7131 / window:7774，核对派生窗口 |
| 710 | OSC 8 超链接 | 部分 vt:5366,5396,5420，核对 id、目标和分段，参数与地址合计上限 2046 字节 |
| 715 | OSC 9 通知 | 有 vt:6345，核对分号和焦点规则 |
| 718、722、728、731、735 | OSC 10、11、12、17、19 | 有 vt:5701,5851，逐项验证前景、背景、光标及选区背景和前景 |
| 739 | OSC 22 指针形状 | 适配 vt:7104，核对系统光标及未知名称回退 |
| 743、749 | OSC 52 读写 | 有 vt:8068,8102,8129 / window:7246，检查多目标、焦点变化与拒绝，原生延迟渲染未验 |
| 754 | OSC 66 文本宽度 | 有 vt:6766,6833,6886，核对 w=0–7、选区与换行。foot osc.c:1142 也仅处理宽度 |
| 757 | OSC 99 通知 | 适配 vt:6405,6419,6482，分包、动作、查询、关闭与窗口隔离 |
| 761、766、769、772、775、778 | OSC 104、110、111、112、117、119 | 有 vt:5870,5905，分别核对索引、前景、背景、光标及选区色重置 |
| 781、784、787 | OSC 133 A、C、D | 有 vt:7605 / hosted:397–402，标记提示、输出起止、退出状态，另核对 B 输入起点 |
| 790 | OSC 176 应用标识 | 适配 vt:7082 / window:56，检查当前窗口作用域与清空 |
| 795 | OSC 555 闪屏 | 有 vt:7104，核对与 BEL 独立 |
| 798 | OSC 777 通知 | 有 vt:6345，标题与正文含分号 |
| 810 | DCS q Sixel | 有 vt:6–156 / hosted:272，真实窗口已查双色，尺寸与滚动另验 |
| 812 | DCS $q DECRQSS | 有 hosted:403–408，查滚动区、SGR、光标及无效请求 |
| 815 | DCS =1s、=2s 同步更新 | 有 vt:26,1824，分段与 DEC 2026 交互 |
| 819 | DCS +q XTGETTCAP | 有 vt:1058 / hosted:403–408，TN、Co 与未知项有探针，完整布尔、整数和字符串集未证实 |

### 源码补充与手册差异

| foot 位置 | 对照结论及复验 |
| --- | --- |
| vt.c:484–499,575，V823 | ESC n/o 锁定 G2/G3、ESC #8 屏幕校准交给 vt:1764。验证持续切换、满屏 E、复位以及裸 C1 字节不被当作有效控制符。 |
| csi.c:638–679 | ?80 的图像滚动与显示模式见 vt:97。?9、?67、?1001、?1005 在 foot 查询为永久关闭，不能据此要求实现相应旧协议。?2027 需连同字宽策略验证。 |
| csi.c 的 CSI r，dcs.c:458–502 | 滚动上下边距及其查询见 vt:6017、hosted:403–408。DCS 的四类分支已列入 V810–819。 |
| csi.c:1405–1430 | 标题栈限 128 层，仅参数 0、2 生效。vt:2396–2409,4936 同样处理，满栈和空栈待复验。 |
| osc.c:1301–1679 | 对照 V691–798。OSC 1、30、105 的空分支不计为可使用的图标、标签页或特殊颜色功能。OSC 133 的附加标记和事件顺序见 vt:7667、script:2920。 |

### 命令行、交互和运行环境

下表覆盖 F25–185 与 C23–102 的选项。共享选项在独立进程和 `--client PID` 下分别复验。F 与 C 的程序名、参数拼写及 Unix 退出码不直接成为 Termole 的接口承诺。

| 来源 | 行为 | 对照及验证入口 |
| --- | --- | --- |
| F7–24,176 / C6–22,99 | 默认 Shell、位置命令、`-e` 与参数转交 | 有 main:196–210，验证空参数、引号、Unicode 和退出码。 |
| main.c:238、client.c:177 | 帮助输出 | 有 main:174，检查 -h 与 --help 输出及退出状态。 |
| main.c:231、render.c:3684 | 未写入手册的 -P/--presentation-timings | 平台差异，依赖 Wayland 呈现反馈。I1886 的绘制计时无法证明实际呈现延迟，未定位等价开关。 |
| F27–40,466 / C76 | `-c` 选文件、`-C` 校验、`-o` 多次覆盖 | 部分 main:113–167、config:401。显式加载 TOML，未见自动查找用户配置的对应入口。测试错误文件和相对路径。 |
| F41–80 / C25–55 | `-f` 字体、`-w/-W` 像素与网格、`-t/-T` 终端名与标题、`-a/--class` 标识 | 有 main:98–109,138–145，核对别名、冲突和尺寸优先级。toplevel-tag 属 Wayland，见 I443。 |
| F81–91,151 / C 窗口选项 | `-m/-F` 最大化与全屏、`-L` 登录、`-H` 退出后保留 | 有 main:116–119,134–137,196。登录依赖 Shell 识别 argv[0] 前缀。Applet 禁止保留窗口。 |
| F92–98 | `--pty` 接入既有伪终端 | 无对应 CLI。Windows 使用新建 ConPTY，既有 Unix PTY 路径无直接映射，规格第 11 节排除会话重连。 |
| F99–102 / C 工作目录 | `-D` 和客户端相对路径 | 有 main:163–167、config:416–422,1604，核对路径缺失和每窗口目录。 |
| F103–150 / C 服务定位 | `-s` 启动服务、客户端选服务、路径或文件描述符 | 适配 server:36,183，使用 PID 和内部命名管道。无 Unix socket、文件描述符激活或默认 Wayland 端点搜索。 |
| F154–160 | `-p` 输出 PID | 部分 main:74–82、server:183。支持文件及标准流 1、2，未覆盖任意 Unix 文件描述符。检查监听就绪及文件清理。 |
| F161–175 / C 日志与版本 | `-d/-l` 日志等级与颜色、`-S` 关闭 syslog、`-v` 版本 | 适配 main:69,94,169、log、window:4174。仅 stderr，核对重定向、客户端独立设置及版本退出。 |
| C72–75 | `-N/--no-wait` 发起后返回 | 缺，main:208–210、server:36 为等待式请求。是否允许普通 Terminal 客户端提前退出需结合第 11 节决定，Applet 保持调用方退出即清理。 |
| C80–88 | `-E/--client-environment` 使用客户端环境 | 缺，main:163–167、server:36 传工作目录等信息，未见整套环境转交。逐项 environment 覆盖不等同于该能力。 |
| F186–386 | 普通、搜索、URL、鼠标及触屏默认操作 | 对应 I1270–1845、I1019。bindings:256,468,569、mouse_bindings:131、window:8938 有默认映射。需逐键比对默认组合和实际布局，尤其专用键与多击。 |
| F387–420 | 字体语法、URL 识别与选择 | 见 I50、I869–937。核对字体替换、自动识别、OSC 8 优先级、冻结视口及取消。 |
| F421–465 | Alt、退格、小键盘 | vt:457,942、window:4208。Meta 和 Num Lock 有测试。普通退格 DEL、Ctrl 退格 BS、Alt 前缀交由编码器，需逐字节核对。 |
| F481–544 | 继承工作目录、跳转提示、上一条输出 | 有 vt:7131,7605、window:7820。使用 OSC 7/133，检查无标记、连续标记和空输出。 |
| F545–623 / C117–149 | terminfo、foot-direct、能力查询 | 部分 vt:1058、hosted:403–408。可设置终端名，有 XTGETTCAP 样例，未见构建安装 foot 两套数据库。需区分远端数据库安装与本地查询能力。 |
| F624–630 / C103–116 | 应用退出状态及宿主失败 | 有 main:151–161,234–248、session:717。校验失败 230、用法错误 2、一般异常 1。footclient 220 等差异待第 13 节裁定。 |
| F631–699 / C150–199 | 环境继承、设置和清除 | 适配 session:79–104,655–668。检查 TERM、COLORTERM、PWD、TERM_PROGRAM 和版本变量。Unix SHELL、HOME、XDG、Wayland 和 XCursor 的平台查找规则不直接适用。 |
| F700–714 / C200–214 | SIGUSR1/2 切深浅主题 | 适配 window:7818、script:204，已有主题动作与配置入口。未核实等价的跨进程定向切换，Unix 信号本身不适用。 |

### SPEC 第 3–10 节逐条对照

| 条款 | 预期行为 | 实现与证据 | 结论及复验 |
| --- | --- | --- | --- |
| 3 独立与托管 | 默认单独运行，可由一个 Server 共享资源并管理多个窗口 | main:87,208、server:183、window:5400,5829、hosted:1289–1303 | 有，复验不同请求的日志、工作目录和退出状态。全部 CLI 组合的一致性待验。 |
| 3 窗口生命周期 | 每窗一个终端和会话，关窗结束对应任务 | window:9149、session:893、hosted:796–838 | 有，同一 Server 的另一窗口需持续接受输入。 |
| 3 对外入口 | 外部程序通过 CLI 调用，内部 IPC 不公开 | main:196–231、server:36–106 | 有，测试仅走公开命令和标准流。 |
| 4 Terminal | Shell、指定命令和外部 TUI 交互，覆盖 foot 可迁移能力 | session:717、window:4208、上文 I/F/C/V 各表 | 部分，入口已具备，仍有 URL、客户端及验证缺口。 |
| 5 可见内容 | pipe-visible 向外部程序 stdin 写当前视口 | window:7820–7825、hosted:1668 附近 | 有，滚离底部后对比可见行。 |
| 5 历史 | pipe-scrollback 写回滚历史 | window:3492,3497,7823 | 有，核对历史上限及可见内容边界。 |
| 5 选区 | pipe-selected 写当前选区 | window:3490,7822、hosted:1668 | 有，核对无选区、矩形、宽字符与换行。 |
| 5 命令输出 | pipe-command-output 写上一次输出 | window:3491,7825、vt:7605 | 有，核对 OSC 133 边界和历史淘汰。四项均需检查写入结束、外部进程失败与关窗取消。 |
| 6 通道 | 交互走 ConPTY，stdin、stdout 全双工原样传输，EOF 前可读 | main:211–231、session:766、hosted:602–680 | 有，检查全部字节值、并发持续读写与背压。 |
| 6 诊断 | 子程序 stderr 默认到终端，可转给调用方，宿主诊断只到 stderr | main:198,218–229、hosted:635,653,756 | 有，分别比较默认和 --stderr 的输出字节。 |
| 6 业务边界 | 不解释结果，不规定应用层格式 | session:54,766、main:226–231 | 有，使用任意二进制内容，核对零字节和非法 UTF-8。 |
| 6 EOF | 仅结束输入，后续仍可交互并输出 | hosted:547,602,828–838 | 有，关闭 stdin 后发送窗口字符并核对结果。 |
| 6 子进程退出 | 窗口自动关闭并返回子进程状态 | session:717,766、hosted:828–838 | 有，检查非零退出状态与输出尾部。 |
| 6 关窗 | 任务终止，调用方结束等待 | hosted:768,906、window:9149 | 有，覆盖阻塞写入、确认框及关闭后的句柄销毁。 |
| 6 调用方退出 | 清理其任务和窗口，保留 Server 及兄弟窗口 | session:868,893、hosted:796–838,908 | 有，已区分隐藏与销毁，仍需关注并发时序。 |
| 7 共享窗口 | Terminal 与 Applet 共用窗口和配置，形态可不同 | main:208–231、window:9404 | 有，对比默认值与同一组显式配置。 |
| 7 绘制 | Direct2D、DirectWrite、DXGI 和软件回退 | window:393,2045–2088,4728,4845 | 有，WARP 和内存像素有用例，硬件失败后桌面回退待验。 |
| 7 网格 | 系统字体、回退、DPI、网格对齐和按需重绘 | window:310–524,867,884 | 有，跨屏、部分重绘及空闲负载待验。 |
| 8 配置 | TOML 分区与动作，和 JS 共用默认值及校验 | config:401,1506,1547、script:2049 | 有，见 I 表。比较相同非法键值的拒绝结果。 |
| 8 优先级 | 默认、TOML、JS、CLI 依次覆盖，支持单用、混用和动态设置 | config:401–422,1506,1604、script:204 | 有，显式 -c 与 --script，核对回调修改及冲突回滚。 |
| 9 运行时 | 无脚本不创建，独立进程隔离，Server 共用运行时与插件状态 | script:97–181,1964、window:5400,5829 | 有，核对共享数据、窗口上下文销毁和相互隔离。 |
| 9 会话与交互 | 窗口模式、开关会话、输入、文本、普通与矩形选区、剪贴板 | script:208–227,2726、window:6505,6550 | 有，复验跨窗口目标退出和未聚焦行为。 |
| 9 扩展 | 事件、命令、快捷键、定时器和取消 | script:197–225,2573,2883,3053 | 有，复验监听归属、异常和重复取消。 |
| 9 任务 | Applet、外部进程和异步任务 | script:220–232、session:1333–1559 | 有，核对写入通知、EOF、取消、输出排空与重载后重新关联。 |
| 9 信任与模块 | 仅主动加载可信脚本，支持 ES Modules 和本地模块 | config:401–410、script:1941,3290,3317 | 有，核对未指定脚本时工作目录中的文件不执行，以及模块相对路径。插件管理由外部负责。 |
| 10 触发与保留 | 快捷键、CLI、JS 重载，窗口、会话、子程序和内容保持 | window:6043,6123,8892、script:2852、hosted:598,602 | 有，三种入口分别核对同一会话、内容与在途 Applet。 |
| 10 失败 | 保留上次有效配置、脚本及任务 | config:1547、script:2573,3267、hosted:653,1416 | 有，复验语法、执行和快捷键冲突后旧命令与请求继续。 |
| 10 成功 | 替换脚本，移除旧监听器和定时器，临时状态清空 | script:1964,2514,3029,3267 | 有，连续重载两次，区分显式共享数据与脚本局部变量。 |
| 10 生效范围 | 字体、配色、绑定即时生效，Shell 和目录仅用于新会话 | window:3958,6055、vt:5870、config:1604 | 有，现有窗口与新建窗口并排复验，外观需真实像素。 |

第 11 节排除其他平台、旧接口兼容、公开 SDK/DLL/IPC、内置标签页与分屏、会话分离保留和重连、业务选择器与插件管理器。上述项目不作为补齐功能的默认任务。

### 默认交互复核

| 来源 | Windows 对应操作 | 静态证据与差异 |
| --- | --- | --- |
| F192–235 | Shift+PageUp/PageDown 翻页，Ctrl+Shift+C/V 复制粘贴，Shift+Insert 主选区，Ctrl+Shift+R/N/O/U 搜索、新窗口、链接、码点，Ctrl+Shift+Z/X 跳提示，Ctrl 加减与 0 缩放 | bindings:253–274。专用复制粘贴走应用命令。另有全屏与重载组合，检查冲突。 |
| F236–325 | Ctrl+R/S 查找，Shift+方向扩选，Ctrl+W 与 Ctrl+Shift+W 按词或空白扩展，Ctrl+V/Y、Ctrl+Shift+V 和 Shift+Insert 粘贴，Esc、Ctrl+G/C 取消，Enter 提交 | bindings:505–535。核对空查询复用、上下扩行、Ctrl+Shift+左右扩词、Shift+翻页。 |
| F236–325、I1573 | Ctrl+B/F、Ctrl+左右、Alt+B/F、Home/End、Ctrl+A/E 移动，Alt 或 Ctrl+Backspace 向前删词，Ctrl+U/K 删至首尾 | F 写 Alt+Delete 向后删词，I1573 和 foot config.c 的 SEARCH_DELETE_NEXT_WORD 实际为 Alt+D、Ctrl+Delete。bindings:520 与源码一致。 |
| F326–333 | T 切换目标显示，Esc 或 Ctrl+G/C/D 退出 | bindings:570–573，核对标签与操作键冲突。 |
| F334–374 | 左键拖选，Ctrl 矩形，双击分词，Ctrl 双击按空白，三击引号，四击整行，中键粘贴，右键扩选，Ctrl 右键按字符，滚轮滚动，Ctrl 滚轮缩放 | mouse_bindings:18–32。Shift 覆盖应用捕获。主选区仅当前窗口可用，跨窗口不共享。 |
| F375–386 | 轻点、拖动滚动、长按拖选 | window:8938 及 I1019，缺真实触屏证据。 |

### 对照结果与依赖

- **来源覆盖。** 四份手册及相关源码已做静态清点。I 表列出 212 个分区内名称或范围，含四个滚轮方向，另列自由文本绑定。V 表的 195 个起始行逐一映射。数量用于核对遗漏，不能换算为通过率。
- **优先澄清行为边界。** I869 缺自定义 URL 启动模板。决定允许的目标与确认方式后，才能统一键盘、鼠标和持续打开行为。I894 限定 ASCII 字母数字，扩展字符集会影响输入布局、标签生成与绘制。I904、I937 使用 QuickJS Unicode 正则，带行尾锚点、边界或扩展语法的分支匹配以及区域设置与 POSIX ERE 存在差异，详见 README 的正则示例。
- **客户端与配置。** C80 缺整套客户端环境传递，需先确定与 Server、TOML 和脚本的优先级及窗口隔离。C72 的提前返回涉及普通终端生命周期，需先判定与非目标的边界。F466 的用户配置发现需与可信脚本显式加载分开判断。以上均未排期。
- **平台与协议。** 先区分平台专有参数和可移植行为，再判断是否需要 Windows 等价能力。完整 terminfo 查询、字体语法及特殊键仍需样例比对。桌面和设备证据缺口见上方验收记录与 I1019。
- **验证依赖。** 已有实现的未验项先补证据。剪贴板依赖可创建私有窗口站的环境。真实触屏、跨 DPI 和合成画面依赖对应设备与像素采集。性能、最终 CLI 与 JS 契约继续按规格第 13 节处理。

## 已完成：验证共享 VT 核心并修复已复现的差异

已确认范围为 V 表中原先交给 libghostty-vt 的 13 组、45 个表项。按 foot 1.28.0 源码确定预期，验证 Termole 的实际输出。

| 顺序 | 来源与数量 | 验证内容 | 判定依据 |
| --- | --- | --- | --- |
| 1 | V29–45、V76–90，共 10 项 | 回车、换行、制表、索引与反向索引 | 固定网格和滚动区，核对顶底行、制表位、滚动内容与最终光标。 |
| 2 | V48–51、V95–99、V111–124，共 8 项 | 指定 G0–G3，切换和单次调用字符集 | 在 DEC 图形与 ASCII 间切换，检查单次调用后的下一字符、连续输入和复位。 |
| 3 | V256–262、V433–445、V571–600，共 15 项 | 反色、原点、自动换行、定位和上滚 | 核对边距内外、默认参数、超界截断和行末待换行状态。反色的可见效果另取像素证据。 |
| 4 | V461–465、V485–501、V550–558、V612，共 11 项 | 擦除、插删、下滚、保存恢复光标、重复字符 | 用普通字符和宽字符检查受影响区域、邻格、历史与光标。 |
| 5 | V428，共 1 项 | 主设备属性 DA | 捕获实际响应并逐项核对所声明能力。记录设备标识差异，避免把产品标识不同当成功能缺失。 |

- [x] V29–45、V76–90 的 10 项和字符集 8 项通过。整段与逐字节输入得到相同文本和光标位置。
- [x] 定位、模式与上滚 15 项通过。修复 DEC 7 设置或恢复后保留行末待换行的问题。47 列真实 ConPTY 探针确认末列写入 A、重新启用自动换行再写 XY 后，光标位于第 2 行第 2 列。
- [x] DEC 5 的颜色覆盖修复已通过内存和桌面像素检查。显式配置的默认前景与背景随模式交换，单元格独立背景不变。真实窗口在 Sixel 外侧采到预期绿色，图像内红蓝采样仍正确。
- [x] 编辑、保存恢复与重复字符 11 项通过。ED 3 单独检查了清除历史后保留可见行和光标。
- [x] 主设备属性 1 项通过。修复了矩形编辑 28 和可写剪贴板 52 漏报。覆盖两种查询、两种 Sixel 状态及四种 OSC 52 策略，另核对真实 ConPTY 启动响应。

**本阶段验收通过。** 13 组 45 项均有对应的测试位置，见控制序列表。对照依据是 foot 1.28.0 源码，未运行 Linux 版。离线样例验证全部表项，真实 ConPTY 和桌面只覆盖上列场景。未将这些结果外推至其余控制序列。

最终检查包括 `zig fmt --check`、`zig build test-vt`（206/206）、`zig build test-render test-session`（28/28、29/29）和 `zig build test install`（70/70 步，窗口 168 项通过、1 项跳过）。独立剪贴板测试仍受私有窗口站权限限制，不属于本阶段 45 项。

## v0.2.1 单文件发行

- `zig build single test -Doptimize=ReleaseSafe -p dist` 通过 66/66 步，404 项通过，独立剪贴板测试未在本次常规套件中运行。Windows 11 x64 上通过 Shell 启动，默认 cmd.exe 可见，未新增 Windows Terminal，CLI 返回 42。运行库按需展开，系统 ConPTY 作为后备。
- 最低目标调整为 Windows 10 1809 x64，尚未在该版本与早期 Windows 11 实机验证。GUI 子系统下交互式 CMD 的同步调用请使用 `start "" /wait`。

## 已发布：Windows 11 x64 正式版 v0.2.0

- [x] 从 abb6a2c 的 Git 快照以 Zig 0.17.1 和 ReleaseSafe 构建，目标为 x86_64 Windows GNU 基线。包内含项目许可、第三方声明和四份依赖许可。后续仅调整 README 与计划记录。
  - 不依赖桌面截图的专项回归 42/42 步通过，实际运行 99/99 项通过，另有缓存命中。覆盖输入、内存渲染、脚本、托管及 Applet 重载。
  - 完整回归未全通过。ReleaseSafe 与 Debug 均为 401/404 项通过、1 项跳过、2 项失败。字体与 DXGI 的 PrintWindow 采样全黑，托管测试另有 Sixel 采样全白。串行重跑仍复现。测试会话存在 LogonUI，尚未在解锁桌面确认原因。
- [x] 便携 ZIP 共 11 个文件、4,384,152 字节。在中文带空格路径完整解压后，版本为 0.2.0，配置检查和回放通过。Applet 原样返回 hello 和退出码 37，终端返回子进程退出码 43。
- [x] [v0.2.0 正式版](https://github.com/Coh1e/termole/releases/tag/v0.2.0) 指向 d3e28a9，已设为 Latest。通过 GitHub 的 latest/download 匿名下载 ZIP 和校验文件，与本地 SHA-256 一致。解压后重复上述五项检查均通过。

本次发布保留上述功能差异，不代表 foot 和 SPEC 全部条目已通过。

## 后续工作建议

以下方向可独立选择。先解决会影响行为的待定问题，再确定开发顺序。

| 方向 | 前置决定或依赖 | 建议验收 |
| --- | --- | --- |
| URL 与正则，I869–937、V710 | 确定自定义启动命令允许的目标、确认方式、标签字符集和正则差异处理 | 通过 `test-input` 核对键盘、鼠标、连续打开、复制与取消。检查命令参数边界、过长目标、重载后标签和实际窗口像素。 |
| Client 与配置，C72、C80、F466 | 分别确认普通终端提前返回、环境优先级和用户配置查找规则。保持 Applet 调用方退出即清理，工作目录脚本不自动执行 | 以两个客户端指定同名变量和不同目录，验证窗口隔离、默认行为、失败退出码及显式参数覆盖。 |
| 协议与平台差异，V819、F545–623、I50、I469 | 区分可迁移行为与 Unix 或 Wayland 专有机制，先补样例再判断缺项 | 对比布尔、整数、字符串和未知能力查询。核对字体回退、特殊键、绘制线程和 Windows 下的呈现行为。 |
| 窗口、输入和剪贴板 | 可用的交互式桌面、私有窗口站、触屏及跨 DPI 环境 | 分开运行 `test-input`、`test-render`、`test-clipboard` 和桌面套件。记录 Ctrl+A 与协议偏差复现条件，区分内存位图、桌面像素与设备实测。 |
| 会话和热重载，规格第 3、5、6、8–10 节 | 复用上方逐条对照中的独立与托管场景 | 分别运行 `test-session`、`test-hosted`、`test-script`、`test-applet-reload`。从公开 CLI 检查四种 Pipe、双向字节流、诊断与退出隔离，复核重载失败保留环境及连续成功后清理旧回调。 |
| 交付与性能 | 明确纳入交付的文件、依赖版本和性能门槛 | 从干净检出复现构建与安装，核对许可证和安装清单。同机同负载比较冷启动、分发体积、内存和空闲 CPU，逐项列出未通过或未验证条件。 |

## 待确认

- 后续工作方向尚未排期，旧代码清理顺序及其他待定事项见 [SPEC.md](SPEC.md) 第 13 节。
