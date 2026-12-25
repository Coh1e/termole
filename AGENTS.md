# Termole 开发指南

## 工作入口

先读 [设计索引](docs/design/README.md) 中与任务相关的章节。由 Termole 自行定义功能和验收标准。优先复用项目历史中的 C 实现，可适度使用现代 C++。历史接口不构成兼容承诺。

- [README.md](README.md) 面向使用者，维护产品介绍、使用示例和可复现的构建步骤。区分已交付功能和设计目标。
- [设计索引](docs/design/README.md) 维护术语、架构、行为契约、非目标和验收标准。改变已确认的需求或接口前先取得用户确认。第 13 节的待定项不能当作既定要求。
- 协作与验证详见下方索引。保留 [LICENSE](LICENSE)、[第三方声明](THIRD_PARTY_NOTICES.md) 和必要的依赖来源记录。

## 文档与计划

从[文档索引](docs/README.md)按需查阅。设计按领域维护，协作细节放在 `docs/agents/`。整理长期文档先提案，获批后写入并检查索引和引用。

阶段目标、任务、验收依据由用户确认，再按需建立 `docs/plan/README.md`。用标题和复选框跟踪任务，无需永久编号。复杂任务单独链接。增删任务或改变排期须确认。已认可但未排期的工作放在 `docs/plan/backlog.md`。

执行中原位更新阻碍和证据，完成项保留至阶段结束。验收通过后由 `$to-docs` 处理「待沉淀」。切换阶段时保留 Backlog 和未处理条目，历史查 Git。

## 按任务查阅

- [工程约束](docs/agents/engineering.md)
- [任务与缺陷](docs/agents/issues.md)
- [工作范围](docs/agents/scope.md)
- [本地验证](docs/agents/testing.md)
