# security

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 513 `osc52` | 剪贴板访问策略 | config:1010 / window:7246,8652 | 有，独立延迟渲染经 UAC 验证，见 test-clipboard |
