# 默认交互复核

| 来源 | Windows 对应操作 | 静态证据与差异 |
| --- | --- | --- |
| F192–235 | Shift+PageUp/PageDown 翻页，Ctrl+Shift+C/V 复制粘贴，Shift+Insert 主选区，Ctrl+Shift+R/N/O/U 搜索、新窗口、链接、码点，Ctrl+Shift+Z/X 跳提示，Ctrl 加减与 0 缩放 | bindings:253–274。专用复制粘贴走应用命令。另有全屏与重载组合，检查冲突。 |
| F236–325 | Ctrl+R/S 查找，Shift+方向扩选，Ctrl+W 与 Ctrl+Shift+W 按词或空白扩展，Ctrl+V/Y、Ctrl+Shift+V 和 Shift+Insert 粘贴，Esc、Ctrl+G/C 取消，Enter 提交 | bindings:505–535。核对空查询复用、上下扩行、Ctrl+Shift+左右扩词、Shift+翻页。 |
| F236–325、I1573 | Ctrl+B/F、Ctrl+左右、Alt+B/F、Home/End、Ctrl+A/E 移动，Alt 或 Ctrl+Backspace 向前删词，Ctrl+U/K 删至首尾 | F 写 Alt+Delete 向后删词，I1573 和 foot config.c 的 SEARCH_DELETE_NEXT_WORD 实际为 Alt+D、Ctrl+Delete。bindings:520 与源码一致。 |
| F326–333 | T 切换目标显示，Esc 或 Ctrl+G/C/D 退出 | bindings:570–573，核对标签与操作键冲突。 |
| F334–374 | 左键拖选，Ctrl 矩形，双击分词，Ctrl 双击按空白，三击引号，四击整行，中键粘贴，右键扩选，Ctrl 右键按字符，滚轮滚动，Ctrl 滚轮缩放 | mouse_bindings:18–32。Shift 覆盖应用捕获。主选区仅当前窗口可用，跨窗口不共享。 |
| F375–386 | 轻点、拖动滚动、长按拖选 | window:8938 及 I1019，缺真实触屏证据。 |
