# 7. 窗口与渲染

Terminal 和 Applet 共享 Win32 窗口系统及配置能力，通过不同的默认配置和启动参数呈现不同窗口形态。

使用 Direct2D、DirectWrite 和 DXGI 渲染，支持软件渲染回退。支持系统字体发现、字体回退、高 DPI、精确的字符网格对齐和按需重绘。

字体项支持重复的 `fontfeatures=标签` 和 `fontfeatures=标签=值`。DirectWrite 按所选字体应用 OpenType 特性，主字体、回退字体和字形变体可分别设置。特性变更参与重载时的字体比较，终端网格仍按字符单元定位。
