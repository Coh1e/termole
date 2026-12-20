# main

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
