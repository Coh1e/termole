# main

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 36 `shell`、42 `login-shell`、46 `term` | 启动命令、登录语义和终端名 | config:853,1155 / session:94 | 适配，检查指定命令与默认 Shell 环境 |
| 50 `font`、`font-bold`、`font-italic`、`font-bold-italic` | 四种字形及回退列表 | config:1176 / window:393,450,477 | 适配，DirectWrite 字族、粗斜体及字号，支持重复 fontfeatures，DirectWrite 分字体应用，手册六例 × 四种字形配置检查 24/24，未承诺全部 fontconfig 语法 |
| 97 `font-size-adjustment` | 缩放步长 | config:1111 / window:352 | 有，点、像素、百分比 |
| 110 `include` | 文件包含顺序与失败回滚 | config:687 / script:2049 | 有，检查嵌套及覆盖顺序 |
| 124 `line-height`、141 `letter-spacing`、152 `horizontal-letter-offset`、`vertical-letter-offset`、162 `underline-offset`、177 `underline-thickness`、189 `strikeout-thickness` | 网格几何、偏移和装饰线 | config:1162–1174 / window.zig | 已验 Direct2D 离屏 96、144、192 DPI，比较字形边界、列宽与行高，逐像素核对下划线偏移及厚度和固定 1px 删除线。未实测跨屏拖动 |
| 201 `gamma-correct-blending` | 伽马混合 | src/window.zig，offscreen Direct2D linear blending | WARP 逐像素读回黑底白字及白底黑字，启用线性混合后两组抗锯齿边缘的平均亮度均提高 |
| 234 `uppercase-regex-insert` | 大写选择后插入匹配 | src/window.zig linkInput、tests/hosted.zig --hint-paste-probe | 按用户确认保留末键 Shift 规则。两类复制模式各验 5 组，含关闭选项、大写字符、数字、标点。用隔离剪贴板和 ConPTY 分别核对复制及粘贴 |
| 241 `box-drawings-uses-font-glyphs` | 框线字形来源 | config:871,1855 / window:1255 | 有，比较字体与自绘 |
| 268 `dpi-aware` | 缩放感知 | config:1108 / window:500 | 适配，Windows DPI 与原始像素 |
| 297 `pad` | 内边距 | config:308,1160 / window:331 | 有，检查非对称边距 |
| 334 `resize-delay-ms`、357 `resize-by-cells`、372 `resize-keep-grid` | 调整延迟、按格吸附、保持网格 | window.zig exerciseFloatingResize / tests/desktop.zig | 默认 100ms、开启吸附、保持网格。窗口消息覆盖延迟、零延迟与两种网格策略。系统鼠标拖动确认按格吸附和 ConPTY 尺寸，跨屏待验 |
| 384 `initial-color-theme` | 初始主题 | src/window.zig exerciseThemeColors | WARP 读回默认深色、显式浅色和切回深色后的已有单元格，索引色跟随主题，未提亮的真彩色保持原值 |
| 397 `initial-window-size-pixels`、410 `initial-window-size-chars`、426 `initial-window-mode` | 初始像素、行列与窗口状态 | config:1126–1130 / main:134–145 | 独立与托管子进程读回 Terminal 80×24、Applet 80×16，指定 `-W 55x12` 后四种组合均为 55×12。`checkLaunchGeometry` 验证 TOML 像素尺寸、CLI 覆盖、最大化与全屏末项优先及恢复后的客户区尺寸，见[验证记录](../../foot-evidence.md) |
| 430 `title`、433 `locked-title` | 标题与锁定 | config:1140,1152 / vt:6962 | 有，应用改标题时检查锁定 |
| 437 `app-id` | 应用标识 | config:1137 / window:56 | 适配，Windows 任务栏标识 |
| 443 `toplevel-tag` | 合成器顶层标签 | main:93–169 | 平台项，Wayland 窗口分类标签无直接映射 |
| 448 `bold-text-in-bright` | 粗体提亮 | src/window.zig exerciseThemeColors | WARP 读回默认关闭、调色板匹配和向白色混合。覆盖索引色、匹配及不匹配的真彩色和普通字重对照 |
| 460 `word-delimiters` | 分词边界 | config:1144 / vt:8189 | 默认、自定义和空分隔符均通过双击与双向搜索扩展对照，含 U+2003 空白 |
| 465 `selection-target` | 选区写入目标 | config:1142 / window:6842 | Win32 正反向拖选核对 primary、clipboard、both、none，松键前不改内容，松键后检查主选区与隔离剪贴板 |
| 469 `workers` | 绘制线程数 | config:workers、render_rows:run | Windows 适配，限制位图缩放及色深回退的 CPU 工作，GPU 调度由系统管理 |
| 479 `utmp-helper` | 登录记账 | session:79–104 | 平台项，Windows 无 Unix utmp |
