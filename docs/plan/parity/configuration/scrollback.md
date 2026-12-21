# scrollback

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 841 `lines`、846 `multiplier`、850 `indicator-position`、858 `indicator-format` | 历史容量、滚动倍率与指示器 | vt:history limits / window:exerciseWheelScroll、exerciseIndicator | 核对 0、1000、5000 行配置与按页裁剪、滚轮累积和 1.5 倍率。WARP 实测相对及固定位置、隐藏和底部消失，核对百分比、行号及自定义标签数据 |
