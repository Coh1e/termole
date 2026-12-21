# search-bindings

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1520 `cancel`、1525 `commit`、1531 `find-prev`、1535 `find-next` | 结束、提交及查找方向 | window:exerciseSearchMatches | 取消、空查询召回、大小写、双向回绕及提交原文已验 |
| 1539 `cursor-left`、1543 `cursor-left-word`、1547 `cursor-right`、1551 `cursor-right-word`、1555 `cursor-home`、1559 `cursor-end` | 字符、词和首尾移动 | window:exerciseSearchBindings | 按键逐步核对中文、组合字素、非 BMP 字符及词边界的 UTF-8 光标位置 |
| 1563 `delete-prev`、1566 `delete-prev-word`、1570 `delete-next`、1573 `delete-next-word`、1577 `delete-to-start`、1580 `delete-to-end` | 双向按字、词及行段删除 | window:exerciseSearchBindings | 按键核对双向删除、行段清除、首尾与空查询 |
| 1583 `extend-char`、1587 `extend-to-word-boundary`、1591 `extend-to-next-whitespace`、1595 `extend-line-down`、1598 `extend-backward-char`、1602 `extend-backward-to-word-boundary`、1606 `extend-backward-to-next-whitespace`、1610 `extend-line-up` | 双向扩展命中范围 | window:exerciseSearchMatches | 已验双向字符、词、空白边界与跨行扩选，反向到空白重绑 F7 |
| 1613 `clipboard-paste`、1617 `primary-paste`、1621 `unicode-input` | 搜索中粘贴与码点输入 | window:exerciseSearchMatches | 隔离剪贴板换行转空格、主选区和 F8 输入 U+1F980 均在查询光标处插入 |
| 1625 `scrollback-up-page`、1629 `scrollback-up-half-page`、1632 `scrollback-up-line`、1635 `scrollback-down-page`、1639 `scrollback-down-half-page`、1642 `scrollback-down-line`、1645 `scrollback-home`、1648 `scrollback-end` | 搜索中滚动 | window:exerciseSearchBindings | 主屏幕八种滚动实测，保留查询及光标。备用屏幕搜索仍消费八种绑定 |
