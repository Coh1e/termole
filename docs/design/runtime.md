# 3. 运行模型

默认独立运行。用户可选择 Client/Server 模式，由 Server 托管多个窗口、共享资源并统一管理会话。两种模式提供一致的 CLI 行为。

一个窗口对应一个终端和一个会话。关闭窗口即结束对应会话。

普通 Terminal 客户端默认等到会话结束。`--client PID -N`（`--no-wait`）仅在 Server 成功启动程序并建立窗口后返回成功，之后由 Server 持有会话。启动失败仍返回错误。`--pipe` 不接受此选项，生命周期遵循第 6 节。

托管窗口默认以 Server 的环境启动子进程。`--client PID -E`（`--client-environment`）改用本次客户端的环境快照作为基础。TOML 和脚本显式设置优先，保持 Server 和其他窗口的环境不变。

CLI 是唯一公开的外部程序调用接口。任何能够启动子进程并读写标准流的程序均可通过 `--pipe` 启动程序。Client/Server 的 IPC 协议属于内部实现。
