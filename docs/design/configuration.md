# 8. 配置系统

配置文件采用 TOML，沿用 foot 的分区、命名和动作绑定设计，允许增加 Termole 专属配置。TOML 和 JavaScript 共享配置定义、默认值与校验规则。

未指定 `-c` 时，窗口和配置检查从宿主的 `%APPDATA%\Termole\termole.toml` 读取用户配置。未设置 APPDATA 或默认文件不存在时使用内置默认值。指定路径时仅加载该入口。读取、解析或校验失败须报错。不得自动搜索工作目录或执行 JavaScript，脚本入口由用户显式指定。

启动配置按以下顺序应用，后者覆盖前者对同一项的设置。

1. 内置默认值
2. `termole.toml`
3. `init.js`
4. CLI 参数

支持仅使用 TOML、仅使用 JavaScript 或混合配置。启动后，JavaScript 可通过核心 API 动态修改配置。
