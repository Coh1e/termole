# url

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 869 `launch` | URL 启动命令 | config:1069–1089 / window:6673 | 缺，未提供自定义 URL 启动模板。内置入口确认后仅打开 HTTP(S) |
| 873 `osc8-underline`、886 `style` | OSC 8 下划线时机和样式 | config:1085–1088,1714 | 有，核对普通及标签模式 |
| 894 `label-letters` | 标签字符集 | config:1075 / window:5348,7458,8442 | 部分，限 2–36 个不重复 ASCII 字母数字，忽略大小写 |
| 904 `regex` | URL 首捕获组 | config:1070 / regex:172,205 | 有，POSIX ERE 全语法兼容性待验 |
