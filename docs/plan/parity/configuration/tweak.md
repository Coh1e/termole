# tweak

| I 行号与名称 | 预期行为 | 实现或测试 | 结论与复验 |
| --- | --- | --- | --- |
| 1860 `scaling-filter` | 位图缩小滤镜 | config:898,1800 | bitmap_filter.zig 逐滤镜验证预乘透明度及采样，另有 Calibri 字形缩小对比 |
| 1868 `overflowing-glyphs` | 允许宽字形溢出邻格 | config:915 / window:581 | 有，核对相邻空格与非空格 |
| 1886 `render-timer` | 绘制耗时输出 | config:906,1792 | 有，核对输出位置 |
| 1892 `box-drawing-base-thickness`、1899 `box-drawing-solid-shades` | 线宽及阴影块 | config:920,1855 / window:1255 | Box.stroke 已验 1×2 单元、96/192 DPI 及极端线宽上限。阴影块外观未人工比对 |
| 1909 `delayed-render-lower`、`delayed-render-upper` | 合并绘制上下限 | config:891,1756 / window:867 | RenderBatch 和一次性定时器验证上下限与停用后的立即刷新 |
| 1975 `damage-whole-window` | 全窗口重绘 | config:877 | 离屏渲染比较局部更新与整窗重绘像素 |
| 1990 `grapheme-shaping`、2010 `grapheme-width-method` | 字素整形及宽度 | config:882,915 / vt:6655 | VT 已验模式 2027 的宽度策略与保存的整形设置，搜索按完整字素移动及删除 |
| 2028 `font-monospace-warn` | 非等宽字体警告 | config:886 / build.zig | 已验，缺失字体回退至 Arial 时 stderr 警告，关闭警告或使用 Consolas 时静默，Applet stdout 保持原样 |
| 2039 `max-shm-pool-size-mb`、2083 `min-stride-alignment` | 共享内存池及行步长 | window:91 | 平台项，Wayland SHM 分配策略不适用 DXGI |
| 2109 `sixel` | Sixel 开关 | config:910 / vt:26 | VT 已验关闭捕获、跨读和取消 DCS 后的解析 |
| 2113 `dim-amount`、2116 `bold-text-in-bright-amount` | 暗化和提亮强度 | config:926,1871 | 有，核对上下限和主题切换 |
| 2121 `surface-bit-depth` | 表面色深 | config:902,1813 | Direct2D 已验 10 位像素及行填充、热重载色深切换和 DXGI 调整失败后的软件回退 |
| 2145 `pre-apply-damage` | 预应用脏区 | window:91 | 平台项，Wayland 缓冲提交机制不适用 DXGI |
