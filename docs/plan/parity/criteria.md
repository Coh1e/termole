# 对照口径

本地 `.local/foot-research/meson.build` 第 2 行声明版本 1.28.0。下文 F、C、I、V 分别指该源码树 doc 下的 foot.1.scd、footclient.1.scd、foot.ini.5.scd、foot-ctlseqs.7.scd，数字为行号。Zig 位置省略 `src/` 和 `.zig`，hosted 指 `tests/hosted.zig`，build 指根目录构建文件。静态对照的行号对应建立清单时的工作区，本阶段实测行号对应修复后的工作区。

“有”表示已定位对应实现或针对性测试，“适配”表示有 Windows 对应路径，“部分”和“缺”分别表示已有明确差异和未找到对应入口。“通过”仅指列出的场景已验证。其余条目除[实测记录](../gaps.md)外均为静态对照，末栏给出复验方法或差异。相同来源、实现和验证方法的项并列，每个键和动作分别核对。平台项保留原因。
