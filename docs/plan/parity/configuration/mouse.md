# mouse

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 995 `hide-when-typing`、999 `alternate-scroll-mode` | 输入隐藏指针与备用屏滚动 | desktop:checkTypingPointer / hosted:--keypad-probe / vt:alternate scroll | 真机 GetCursorInfo 观察输入隐藏、移动及滚轮恢复。ConPTY 核对普通方向键、关闭 1007、应用方向键及应用接管；配置和硬复位由 VT 用例覆盖 |
