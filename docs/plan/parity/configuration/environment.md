# environment

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 506 `name` | 自定义子进程变量 | config:environment preserves / hosted:checkClientOptions | 已验非法名称拒绝、Windows 同名不同大小写覆盖、空值、含等号的中文值、脚本优先和客户端环境隔离 |
