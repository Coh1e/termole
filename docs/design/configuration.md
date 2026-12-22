# 8. 配置系统

配置文件采用 TOML，沿用 foot 的分区、命名和动作绑定设计，允许增加 Termole 专属配置。TOML 和 JavaScript 共享配置定义、默认值与校验规则。

显式 `-c` 只加载指定入口。默认配置从宿主的 `$XDG_CONFIG_HOME/termole/termole.toml` 读取，默认根为 `~/.config`。仅在文件不存在时兼容读取旧的 `%APPDATA%\Termole\termole.toml`，均缺失则使用内置默认值。读取、解析或校验失败须报错。不得自动搜索工作目录或执行 JavaScript。缓存优先使用 `$XDG_CACHE_HOME/termole`，默认位于 `~/.cache/termole`。主目录优先使用 `HOME`，其次 `USERPROFILE`，忽略空值和相对路径。

启动配置按以下顺序应用，后者覆盖前者对同一项的设置。

1. 内置默认值
2. `termole.toml`
3. `init.js`
4. CLI 参数

支持仅使用 TOML、仅使用 JavaScript 或混合配置。启动后，JavaScript 可通过核心 API 动态修改配置。
