# mouse-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1723 `BTN_WHEEL_BACK`、`BTN_WHEEL_FORWARD`、1728 `BTN_WHEEL_LEFT`、`BTN_WHEEL_RIGHT` | 水平与垂直滚轮 | mouse_bindings:6 / window:9224 | 有，核对高精度滚动及换向 |
| 1736 `selection-override-modifiers` | 覆盖应用鼠标捕获 | mouse_bindings:75 / window:7576 | 有，核对修饰键精确匹配 |
| 1750 `scrollback-up-mouse`、1758 `scrollback-down-mouse` | 本地滚动 | window:7696 | 有，核对倍率与小数累积 |
| 1766 `select-begin`、1771 `select-begin-block`、1776 `select-word`、1783 `select-word-whitespace`、1790 `select-quote`、1817 `select-row`、1822 `select-extend`、1828 `select-extend-character-wise` | 拖选、矩形、分词、引号、整行及扩选 | window:7696 / vt:8189,8254 | 有，核对反向拖动及多击 |
| 1834 `primary-paste`、1837 `font-increase`、1841 `font-decrease` | 中键粘贴与滚轮缩放 | mouse_bindings:131 / window:7696,7814 | 有，核对重绑和冲突 |
