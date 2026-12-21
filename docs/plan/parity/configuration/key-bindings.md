# key-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1324 `noop` | 空动作 | hosted:--modified-key-probe | F10 绑定 noop，在主屏幕及备用屏幕按下、松开均无额外字节 |
| 1328 `scrollback-up-page`、1332 `scrollback-up-half-page`、1335 `scrollback-up-line`、1338 `scrollback-down-page`、1342 `scrollback-down-half-page`、1345 `scrollback-down-line`、1348 `scrollback-home`、1351 `scrollback-end` | 历史逐页、半页、逐行和首尾 | window:dispatchChord / exerciseSearchBindings / hosted:--modified-key-probe | 主屏幕方向及边界已验。普通输入在备用屏幕放行八种动作，ConPTY 实收默认翻页键 |
| 1354 `clipboard-copy`、1358 `clipboard-paste`、1361 `primary-paste` | 剪贴板与主选区 | window:checkClipboardKeys / hosted:--hint-paste-probe | 隔离剪贴板验证无选区不覆盖、复制不改主选区、默认及重绑粘贴，ConPTY 逐字节核对括号粘贴开关 |
| 1365 `search-start` | 开启搜索 | window:exerciseSearchMatches / hosted:checkKeyQueue | 默认 Control+Shift+r 和重绑 F5 均已验，Escape 后原窗口恢复原标题 |
| 1368 `font-increase`、1372 `font-decrease`、1376 `font-reset` | 放大、缩小和复位 | window:exerciseZoomKeys | 主键区等号、加号、减号、0 以及数字键盘加减和复位按步长验过 |
| 1379 `spawn-terminal`、1384 `minimize`、1387 `maximize`、1390 `fullscreen` | 新终端与窗口状态 | hosted:checkSpawnKeys / checkWindowKeys | 独立新进程与同一 Server、启动目录及 OSC 7 已验。四种窗口组合实测最小化、最大化、全屏及还原位置与尺寸 |
| 1393 `pipe-visible`、`pipe-scrollback`、`pipe-selected`、`pipe-command-output` | 四种 Pipe 文本来源 | hosted:--pipe-source / --modified-key-probe | 独立和托管逐字节核对四种来源及目录。备用屏幕普通输入转交 pipe-scrollback 快捷键 |
| 1417 `show-urls-launch`、1422 `show-urls-persistent`、1426 `show-urls-copy` | 打开、连续打开及复制链接 | window:6673,7418,7436 | 已核对键盘与鼠标、连续打开和复制，按规格限制 HTTP(S) |
| 1432 `regex-launch`、1452 `regex-copy` | 正则动作 | window:exerciseRegexKeys / hosted:checkUrlLaunch | 两个规则、同一动作多组按键、首捕获组、拒绝与确认启动均已验，含空格的捕获保持单个参数 |
| 1458 `prompt-prev`、1462 `prompt-next` | 前后提示符 | window:exercisePromptKeys / hosted:--modified-key-probe | 主屏幕跳过续行，首尾钳制。备用屏幕普通输入转交默认键及重绑键，切回后恢复跳转 |
| 1466 `unicode-input` | Unicode 输入 | window:UnicodeInput / hosted:--modified-key-probe | 默认快捷键、六位限制、退格、空值、非法码点、取消和两种提交键已验 |
| 1492 `color-theme-switch-dark`、`color-theme-switch-light`、`color-theme-toggle` | 主题切换 | window:exerciseThemeColors | WARP 像素核对重复指定深浅主题与双向切换 |
| 1511 `quit` | 退出 | hosted:checkSpawnKeys / checkLaunchGeometry | F8 退出子窗口后原窗口仍在，独立与托管模式均已验。Terminal、Applet 均验证关闭 |
