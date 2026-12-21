# 已发布：Windows 11 x64 正式版 v0.2.0

- [x] 从 abb6a2c 的 Git 快照以 Zig 0.17.1 和 ReleaseSafe 构建，目标为 x86_64 Windows GNU 基线。包内含项目许可、第三方声明和四份依赖许可。后续仅调整 README 与计划记录。
  - 不依赖桌面截图的专项回归 42/42 步通过，实际运行 99/99 项通过，另有缓存命中。覆盖输入、内存渲染、脚本、托管及 Applet 重载。
  - 发布时完整回归未全通过。ReleaseSafe 与 Debug 均为 401/404 项通过、1 项跳过、2 项失败。字体与 DXGI 的 PrintWindow 采样全黑，托管测试另有 Sixel 采样全白。串行重跑仍复现。测试会话存在 LogonUI，解锁后复测见[当前阶段](README.md)。
- [x] 便携 ZIP 共 11 个文件、4,384,152 字节。在中文带空格路径完整解压后，版本为 0.2.0，配置检查和回放通过。Applet 原样返回 hello 和退出码 37，终端返回子进程退出码 43。
- [x] [v0.2.0 正式版](https://github.com/Coh1e/termole/releases/tag/v0.2.0) 指向 d3e28a9，已设为 Latest。通过 GitHub 的 latest/download 匿名下载 ZIP 和校验文件，与本地 SHA-256 一致。解压后重复上述五项检查均通过。

本次发布保留上述功能差异，不代表 foot 和 SPEC 全部条目已通过。
