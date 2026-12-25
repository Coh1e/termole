# 1. 产品目标

Termole 是面向 Windows、Linux 和 macOS 的轻量、高性能、可编程原生终端。首要目标是完整支持日常 Shell 与 TUI 交互。外部工作流可用 `--pipe` 将交互程序接入标准管道并取得结果。

Termole 自行定义终端定制能力，借鉴 Neovim 中 Lua 的定位提供 JavaScript 扩展。性能目标包括快速冷启动、小分发体积、低内存占用和接近零的空闲 CPU 占用。
