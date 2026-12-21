# 已确认范围

- 正式版只分发 termole.exe，双击直接打开终端，保留 CLI 和 Applet。系统 ConPTY 在本机拦截 OSC 52 查询与部分模式报告，内嵌可验证的微软运行库作为默认实现。Windows 10 1809 实机待验。

- 以 foot 1.28.0 为正式验收基线，逐项对照可迁移能力，见规格第 4 节。
- 按规格第 3–6 节交付 Terminal、Pipe、Applet 和可选的 Client/Server 模式。CLI 是外部程序的公开入口。
- 按第 7–10 节交付共享窗口与渲染、TOML 配置、QuickJS 扩展和保留会话的手动热重载。
- 自研代码使用 Zig，通过 仓库根目录的 `build.zig` 集成依赖。Terminal 与 Applet 共用 libghostty-vt。平台差异按 Windows 原生机制处理，范围边界见第 11 节。
