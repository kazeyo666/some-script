# Loon AI Assistant v0.3.2

在 Loon 中手动调用用户指定的 OpenAI 兼容 Chat Completions 服务。无需自建后端。当前为 本机配置检查验证版，通过了 Node.js 模拟测试，尚待 Loon 真机验收。

## 安装与升级

1. 在 Loon 插件中添加 [LPX 订阅](https://raw.githubusercontent.com/kazeyo666/some-script/main/loon/Loon-AI-Assistant.lpx)。也可以解压交付 ZIP 后导入 `Loon-AI-Assistant.lpx`。如已订阅同仓库 main 的 [旧 .plugin 地址](https://raw.githubusercontent.com/kazeyo666/some-script/main/loon/loon-ai-assistant.plugin)，更新即可。两者内容一致，只启用一个。固定旧提交的订阅需要换成 main。
2. 确认名称为 **Loon AI Assistant v0.3.2**。两个入口都按提交号下载同一份 JS，首次加载需要能访问 jsDelivr。ZIP 内含脚本源码，`loon-ai-assistant.txt` 与 JS 相同，不能当插件安装。不要把整个 ZIP 当作 LPX。
3. 确认 API 地址属于你信任的服务商，再填密钥、模型并保存。升级后重新检查参数，旧 action 不再参与调度。先用测试配置操作，避免与旧插件同时使用共享历史和待确认方案。
4. 在仪表的所有节点中长按节点，查找「AI 工具」和「AI 对话」。入口位置、显示和重复 URL 加载行为需真机核对。保存参数本身不会发请求。

## 本机配置检查 inspect

在插件参数中把「工具操作」设为 inspect，保存后到「仪表 → 所有节点」长按一个节点，选择「AI 工具」。不需要模型或密钥，不调用 AI，不读写历史和待确认方案。

- 看到「已请求 5 秒后通知」时立即回到主屏幕，约 5 秒后点「点击复制完整检查报告」这条 Loon 通知，再到目标应用粘贴。若没看到横幅，请查看通知中心，并核对 Loon 内部通知设置和 iOS 横幅设置。调用成功不保证系统显示通知。通知不可用时仍可查看弹窗。
- 报告列出 getConfig 返回的顶层字段。array(8) 表示 8 个数组元素，object(3) 表示 3 个直接子字段。只显示类型、数量和可识别的运行模式，不展开原始内容。
- 按 all_policy_groups 的顺序检查前 80 组。组号与选项从 1 开始，不显示组名或节点名。5 秒后未返回的组标为超时。读取失败与成功返回空列表分开显示。
- 字段缺失只说明这次调用没有返回该字段。不能据此断言配置里没有对应规则。此版没有扩充发送给 AI 的配置摘要。分享截图前请先检查字段名称。

## 两个入口

| 入口 | 使用方法 |
| --- | --- |
| AI 工具 | 选择工具操作后保存，再手动触发。diagnose 只请求模型列表，test 发送固定的 pong 测试提示，可能消耗额度。二者都不传 Message。 |
| AI 对话 | 对话开关选 chat，填写消息并保存，再手动触发。off 停止发送。工具操作不影响对话。 |

先用 diagnose 检查模型列表。部分兼容服务不支持该接口，可继续用 test。看到连接成功后还要核对回复是否为 pong。脚本将有文本的有效响应视为连接成功。

对话示例为「请解释当前运行模式和策略组选择，先不要生成改动」。对话会发送消息、最多 16 条近期历史、运行模式、部分节点名和策略组选择。请先清除机密信息，尤其是订阅地址、账号、私人节点名称与未标注的密码。自动脱敏无法识别任意自由文本中的全部秘密。更换服务商前用 clear_history 清理共享历史，用 discard 清除旧方案。密钥和附加请求头保存在用户插件配置中，请勿分享配置或截图。

## 请求参数

| 参数 | 填写方式 |
| --- | --- |
| API Base URL | 可填 HTTPS 域名、带版本的根路径或完整 /chat/completions。仅域名自动追加 /v1。禁止账号、查询串和片段。仅无密钥且无附加头时允许 HTTP，明文有泄露风险。 |
| 认证方式 | 默认 Bearer，可填 none 关闭默认认证，或填写请求头名如 api-key，值取 API Key。其他方式可选 none 并在附加头填写完整 Authorization。 |
| 附加请求头 | 例如 `{"X-Project":"demo"}`。只接受字符串值，避免重复头，不允许覆盖 Host、Cookie、Content-Length 等保留字段。 |
| HTTP 协议 | h1 为 HTTP/1.1，h2 为 HTTP/2。显示的是请求设置，协商结果需通过设备验证。 |
| AI 请求策略 | 留空或 AUTO 使用当前路由，SELECTED 尝试解析手动触发的节点，也可指定完整节点或策略组名。 |
| 请求超时 | 15–240 秒，未填或越界时按 diagnose 30、test 90、chat 180 秒执行。POST 不自动重试。 |

## 确认与恢复

仅支持手动确认后切换策略组选择或运行模式。检查完整方案后选择 apply，保存并运行「AI 工具」。执行后立即把工具操作改回 diagnose，避免下次意外确认。discard 丢弃方案。新对话会在请求前清除已有待确认方案，方案有效期为 24 小时。执行前消耗方案，失败后检查实际状态并重新生成。已成功的操作尝试逆序回滚，无法保证事务性。不要并发触发。

脚本不执行模型生成的 JavaScript，不读取或覆写完整主配置。文本建议仅可通过通知复制，逐行审查后自行粘贴。通知需要系统授权。

## 开发与验证

在此目录使用 Node.js 22 执行 `node tests/p0.test.js`，无需安装依赖。详见 [测试报告](TEST-REPORT.md) 和 [变更记录](CHANGELOG.md)。以 JS 的 VERSION 为版本来源，编辑 .plugin 维护入口。推到 main 后现有工作流同步名称、固定脚本引用、LPX 和 TXT，运行测试后提交变化。发布 ZIP 为本次交付快照。

参考 [Loon 插件参数](https://nsloon.app/docs/Plugin/)、[Generic Script 与旧语法兼容](https://nsloon.app/docs/Script/script_v2/)、[Script API](https://nsloon.app/docs/Script/script_api/)。
