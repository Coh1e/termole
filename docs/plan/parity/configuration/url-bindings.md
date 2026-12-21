# url-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1659 `cancel`、1663 `toggle-url-visible` | 取消和显示实际目标 | window:exerciseUrlKeys / linkInput | 验证默认四种取消键、T 切换目标、动作优先及重绑后恢复标签输入。核对标签数据与复制内容，未作屏幕像素断言 |
