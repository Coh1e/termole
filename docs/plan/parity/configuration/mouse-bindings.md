# mouse-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1723 `BTN_WHEEL_BACK`、`BTN_WHEEL_FORWARD`、1728 `BTN_WHEEL_LEFT`、`BTN_WHEEL_RIGHT` | 水平与垂直滚轮 | src/window.zig exerciseWheelScroll | 真实 HWND 消息验证 39+1 触发一行、反向 40 返回，水平重绑后两轴各自累积 60+60，检查可见首行 |
| 1736 `selection-override-modifiers` | 覆盖应用鼠标捕获 | src/window.zig exerciseWheelScroll | 启用 SGR 鼠标跟踪后，默认 Shift 可本地滚动。设为 none 并显式绑定 Shift 滚轮后，跟踪关闭才触发本地滚动 |
| 1750 `scrollback-up-mouse`、1758 `scrollback-down-mouse` | 本地滚动 | src/window.zig exerciseWheelScroll | 1.5 倍率上下各两格，逐步回读首行 i→h→f→g→i |
| 1766 `select-begin`、1771 `select-begin-block`、1776 `select-word`、1783 `select-word-whitespace`、1790 `select-quote`、1817 `select-row`、1822 `select-extend`、1828 `select-extend-character-wise` | 拖选、矩形、分词、引号、整行及扩选 | src/window.zig exerciseMouseSelection、exerciseMouseExtension | 正反拖选、矩形、双击分词、三击引号及未闭合回退、四击整行、右键按原单位扩选与 Ctrl 右键改为逐字符均通过。矩形忽略 Ctrl 右键 |
| 1834 `primary-paste`、1837 `font-increase`、1841 `font-decrease` | 中键粘贴与滚轮缩放 | src/window.zig exerciseMouseActions | 核对搜索框中键粘贴主选区、Ctrl 滚轮缩放往返、中键重复绑定报错和重新绑定后的行为 |
