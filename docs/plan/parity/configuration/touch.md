# touch

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1019 `long-press-delay` | 长按后拖选 | config.zig / window.zig Touch | 已验 400 ms 边界、触点回放与 Windows 合成触摸的选区文本、鼠标捕获丢失后新触点接续及旧触点隔离。实体触屏未验 |
