# colors-dark, colors-light

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1044 `cursor`、1053 `foreground`、1057 `background` | 光标、前景与背景 | config:1208–1217,1349 | 有，检查深浅主题及反色 |
| 1061 `regular0…regular7`、1067 `bright0…bright7`、1073 `dim0…dim7`、1104 `0…255`、1110 `sixel0…sixel15` | 调色板及 Sixel 初值 | config:645,937,1202,1884 / vt:67 | 有，覆盖索引范围、别名和重置 |
| 1116 `alpha`、1120 `alpha-mode`、1135 `blur` | 透明度、作用区域和模糊 | window.zig expectOverlayColors / tests/desktop.zig | 三种透明模式有窗口像素证据，默认模式另验 DWM 最终合成、Acrylic、系统透明效果关闭时的回退和不透明对照 |
| 1143 `dim-blend-towards` | 暗色混合目标 | config:933,1871 | 有，核对显式与派生暗色 |
| 1151 `selection-foreground`、`selection-background`、1155 `jump-labels`、1160 `scrollback-indicator`、1165 `search-box-no-match`、1170 `search-box-match`、1175 `urls`、1179 `flash`、1182 `flash-alpha` | 选区、标签、历史、搜索、链接和闪屏色 | config:1191–1222,1349 | window.zig 的离屏像素覆盖选区、历史指示器与链接下划线，窗口像素覆盖跳转标签、搜索命中与未命中、全强度闪屏。未穷举透明度组合 |
