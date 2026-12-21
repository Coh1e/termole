# url

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 869 `launch` | URL 启动命令 | config:1069–1089 / window:6673 | 已实现独立参数 `${url}`，仅限 HTTP(S)。见 tests/hosted.zig 的 checkUrlLaunch |
| 873 `osc8-underline`、886 `style` | OSC 8 下划线时机和样式 | src/config.zig、src/window.zig exerciseUrlStyles | 默认 `url-mode` 和 `dotted`。两种时机与六种样式在普通、进入标签、退出标签后均经 WARP 像素验证 |
| 894 `label-letters` | 标签字符集 | config:labelUnit / window:linkInput | 已按 Windows 方案实现，2–36 个不重复的可见 BMP 单字符，ASCII 字母忽略大小写 |
| 904 `regex` | URL 首捕获组 | config.zig / regex.zig / window.zig | 已验左端最长、首尾锚点、单码点排序元素、等价类、反向引用及连续捕获坐标。内置路径与显式正则均通过上游 URL 样例 26/26。按确认保留 Unicode 码点排序，未覆盖全部 POSIX ERE |
