# key-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1324 `noop` | 空动作 | bindings:33 / window:7818 | 有，核对按键消费 |
| 1328 `scrollback-up-page`、1332 `scrollback-up-half-page`、1335 `scrollback-up-line`、1338 `scrollback-down-page`、1342 `scrollback-down-half-page`、1345 `scrollback-down-line`、1348 `scrollback-home`、1351 `scrollback-end` | 历史逐页、半页、逐行和首尾 | bindings:22 / window:7818 | 有，检查边界和方向 |
| 1354 `clipboard-copy`、1358 `clipboard-paste`、1361 `primary-paste` | 剪贴板与主选区 | bindings:4 / window:7818 | 适配，验证复制及两种粘贴 |
| 1365 `search-start` | 开启搜索 | bindings:4 / window:6406 | 有，核对进入和取消 |
| 1368 `font-increase`、1372 `font-decrease`、1376 `font-reset` | 放大、缩小和复位 | window:352,7818 | 有，按步长往返 |
| 1379 `spawn-terminal`、1384 `minimize`、1387 `maximize`、1390 `fullscreen` | 新终端与窗口状态 | window:7774,7818 | 适配，核对工作目录、托管关系及还原 |
| 1393 `pipe-visible`、`pipe-scrollback`、`pipe-selected`、`pipe-command-output` | 四种 Pipe 文本来源 | bindings:38–41 / window:7818 | 有，见规格第 5 节对照 |
| 1417 `show-urls-launch`、1422 `show-urls-persistent`、1426 `show-urls-copy` | 打开、连续打开及复制链接 | window:6673,7418,7436 | 部分，打开受协议限制，复制与持续模式分开验证 |
| 1432 `regex-launch`、1452 `regex-copy` | 正则动作 | bindings:309 / window:7422 | 有，检查命名规则和多目标 |
| 1458 `prompt-prev`、1462 `prompt-next` | 前后提示符 | vt:7605 / window:7818 | 有，核对历史边界 |
| 1466 `unicode-input` | Unicode 输入 | window:5614,8095 | 有，检查有效码点、取消和非法输入 |
| 1492 `color-theme-switch-dark`、`color-theme-switch-light`、`color-theme-toggle` | 主题切换 | config:784 / window:7818 | 有，核对强制与切换 |
| 1511 `quit` | 退出 | bindings:4 / window:7818 | 有，核对只关闭目标窗口 |
