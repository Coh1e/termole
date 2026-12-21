# desktop-notifications

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 583 `command`、763 `command-action-argument`、815 `close`、833 `inhibit-when-focused` | 通知命令、动作、关闭和焦点抑制 | config:1051–1068 / script:2991 | 适配，Windows 托盘与外部命令，本机实测横幅显示、焦点抑制、点击恢复并置前、撤回，见[验证记录](../../foot-evidence.md) |
