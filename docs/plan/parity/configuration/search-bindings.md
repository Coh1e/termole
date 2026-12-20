# search-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1520 `cancel`、1525 `commit`、1531 `find-prev`、1535 `find-next` | 结束、提交及查找方向 | bindings:468 / window:6406 / vt:7339 | 有，检查空查询、大小写与回绕 |
| 1539 `cursor-left`、1543 `cursor-left-word`、1547 `cursor-right`、1551 `cursor-right-word`、1555 `cursor-home`、1559 `cursor-end` | 字符、词和首尾移动 | bindings:468 / window:6406 | 有，宽字符与组合字符待逐键验 |
| 1563 `delete-prev`、1566 `delete-prev-word`、1570 `delete-next`、1573 `delete-next-word`、1577 `delete-to-start`、1580 `delete-to-end` | 双向按字、词及行段删除 | bindings:468 / window:6406 | 有，检查空行及端点 |
| 1583 `extend-char`、1587 `extend-to-word-boundary`、1591 `extend-to-next-whitespace`、1595 `extend-line-down`、1598 `extend-backward-char`、1602 `extend-backward-to-word-boundary`、1606 `extend-backward-to-next-whitespace`、1610 `extend-line-up` | 双向扩展命中范围 | window:6406 / vt:7374 | 有，核对换行、词、空白和整行 |
| 1613 `clipboard-paste`、1617 `primary-paste`、1621 `unicode-input` | 搜索中粘贴与码点输入 | bindings:468 / window:6406 | 有，检查输入仅改变查询 |
| 1625 `scrollback-up-page`、1629 `scrollback-up-half-page`、1632 `scrollback-up-line`、1635 `scrollback-down-page`、1639 `scrollback-down-half-page`、1642 `scrollback-down-line`、1645 `scrollback-home`、1648 `scrollback-end` | 搜索中滚动 | bindings:468 / window:6406 | 有，检查滚动后保留查询 |
