# cursor

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 952 `style`、957 `unfocused-style`、966 `blink`、970 `blink-rate`、975 `beam-thickness`、981 `underline-thickness` | 光标形状、失焦、闪烁与粗细 | window:exerciseWindowTimers / Direct2D cursor thickness / expectOverlayColors | 焦点、闪烁与恢复沿用 Win32 实测。I981 默认采用主字体下划线粗细，按偏移和光标厚度定位。WARP 逐像素验证文字与光标独立、粗线贴底和光束宽度 |
