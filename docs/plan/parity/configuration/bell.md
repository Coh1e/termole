# bell

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 540 `system`、547 `urgent`、560 `notify`、569 `visual`、573 `command`、577 `command-focused` | 响铃、请求关注、通知、闪屏及命令焦点规则 | config:1031–1044,1683 / vt:7104 / window:exerciseBell | 隔离桌面验证焦点切换、命令启动、闪屏状态、200 ms 响铃与 1 s 命令和通知限频。未验实际听感与任务栏提示 |
