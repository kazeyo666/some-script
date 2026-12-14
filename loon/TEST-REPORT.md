# v0.6.0 验证报告

**范围为 Node.js v22.22.1 的 VM 模拟和静态检查。没有接入真实 Loon、真实密钥或模型服务。**

## 0.6.0 状态核验与手动撤销

基线 59 项通过，新增 11 项 Mock 测试。覆盖回读与接口返回不一致、模式变化、撤销时原节点缺失、重复调用、有效期、无变更、逆序恢复、撤销记录写入失败及回滚异常。两处旧测试的只读固定状态改为能反映模拟写入的状态；仍保留独立的读回不一致用例。

真机未验收。请使用可恢复的测试配置，记录原节点后先单独切换节点，再使用 undo 恢复，分别核对 Loon 界面。另测运行模式和混合方案。需确认不同 build 的同步写入可见性、撤销记录跨执行读取及实际失败恢复。脚本仅核验公开 API 返回的值。

## 0.5.0 配置分析与规则生成

基线 46 项通过。新增 13 项测试，覆盖七种配置段示例、重复条件与冲突、逐字匹配和歧义拒绝、插入 FINAL 前、换行与注释、敏感片段过滤、模型输出越界、参数隔离、无原文新增及现有历史兼容。以 [Loon 规则说明](https://nsloon.app/docs/Rule/) 和 [配置示例](https://nsloon.app/docs/Loon/config-example/) 作为格式参考。

真机待验证：多行粘贴与保存、模型按约定返回逐行修改、较长差异的显示和通知复制完整性。测试不验证 Loon 的实际解析或分流结果。基础格式检查不能替代 Loon 导入验证。

## 0.4.0 聊天与复制

新增 7 项模拟测试。核对弹窗和复制内容、通知正文隐私、片段与全文分离、无网络的历史回顾与清理、只读提问与现有方案隔离、通知异常、长回复预览和纯文本降级。三条 Generic 入口引用同一脚本版本。

真机待验收：保存后重新检查插件消息栏、中文选项和三个入口。验证最近对话跨入口读取历史，普通回复的即时通知与点击复制，含配置回复的两条通知是否均可见，以及长消息的实际粘贴长度。操作系统可能折叠通知。

## 0.3.4 对象型子策略

用户的 v0.3.3 真机报告中，两个选择来源编号一致，11 个候选均为对象。旧逻辑将字符串与对象直接比较，导致位置误报，且字符串筛选丢失所有对象。报告未提供对象内部字段。

新增 Mock 用合成数据验证 11 个对象、多个候选字段布局、敏感属性不外发、未知与歧义字段、确认前目标消失或重名。未取得真实字段结构，需在设备上核对 inspect 返回的 object 字段、名称字段和当前选项位置。未在设备上切换节点。

## 0.3.3 策略对比

根据用户提供的实际报告构建模拟数据，使用合成名称模拟 12 个内置节点、1 个组、11 个选项和 3 个映射。已选项不在候选列表是设备观测。测试中设置的映射冲突和已选项属于内置节点是模拟条件，实际原因仍待验证。

覆盖编号与名称遮蔽、仅映射键、非字符串与空白差异、敏感标签过滤、异步超时和重复回调、模型指定无效目标、确认前选择或映射变化。设备上请重新运行 inspect，对照 getSelectedPolicy、policy_select 和 getSubPolicies 三行，再用只读对话验证候选列表。真实节点切换与回滚仅在可恢复环境中人工确认后验证。

## 通知复制

v0.3.5 Mock 验证通知不再传延迟参数，弹窗不再提示等待，clipboard 与脱敏报告一致。未在 iOS 上验证前台横幅与复制行为。

## 0.3.0 inspect 验证

在 0.2.0 基线上原有 25 项通过，新增 3 项失败。接入 inspect 后 28 项全部通过。Mock 验证了不发送 HTTP、不改变配置和持久化内容、不展示原始值、区分空对象与失败、异常分组隔离、超时后忽略迟到回调。计时器由测试手动触发，未实测设备耗时。

真机待验收：选择 inspect 后运行「AI 工具」，核对字段类型、策略组数量和已选位置。检查 5 秒超时、结果展示长度及不同 Loon build 的返回格式。报告依据 [Loon Script API](https://nsloon.app/docs/Script/script_api/) 的 getConfig、getSelectedPolicy、getSubPolicies、setTimeout 和 Generic 返回对象约定。

## 0.2.0 对照实验

仓库基线 72e1604 仅有 .plugin 和 JS，未提供另一个双入口 LPX。基线首批 15 项中 5 项通过，10 项失败，其中包含新需求和缺失的发行文件。基线和修复版均以 mock 作为模型名。在 $httpClient.post 的 options.body 边界捕获字符串，分别使用空消息、hello、带中文及分隔符的消息和 7000 字符消息。两个版本的四次调用均逐字节等于下列内容，无尾随换行。

```json
{"model":"mock","messages":[{"role":"user","content":"Reply with exactly the word pong."}],"stream":false}
```

SHA-256 为 `020732b9fb70992a48dee8cf651a96828c64970c92287b3e0128b8e96e886600`。此结果只覆盖脚本提交给模拟客户端的 Body。未捕获 iOS 网络流量。

已定位到基线插件将 message 绑定给所有操作，未知 action 回落到 chat。无法据此判定 Loon 解析异常或网络超时原因。新版按入口绑定参数，通过抛错 getter 验证 Test 不读 Message。仅模拟声明的对象传参，不模拟 Loon 内部解析器。

## API 核查

| 核查项 | 采用方式与边界 |
| --- | --- |
| Generic、插件对象、$argument | 两条手动 Generic，沿用官方兼容语法 argument={...}，缺失或混用选择器拒绝执行。 |
| $environment | params 可缺省。SELECTED 读取 node、nodeInfo 或 policyGroup。nodeInfo 字段形式待实机核对。 |
| $httpClient | get/post，毫秒 timeout，alpn 使用 h1/h2，关闭自动跳转、Cookie 和不可信证书。读取 response.status，回调去重。 |
| $persistentStore | read 与 write，单键删除使用 write(undefined, key)。未调用全局清空。 |
| $notification | post 的 clipboard 附件，仅在有手动配置片段时使用。 |
| $config | getConfig、getSelectedPolicy、异步 getSubPolicies、setSelectPolicy、setRunningModel。只取有限摘要，未调用主配置文件读写接口。 |
| $done | Generic 返回 title 和 content。验证同步和延迟回调只完成一次。 |

依据 [Script API](https://nsloon.app/docs/Script/script_api/)、[Generic Script](https://nsloon.app/docs/Script/script_v2/)、[插件](https://nsloon.app/docs/Plugin/)和[官方配置摘要示例](https://github.com/Loon0x00/LoonExampleConfig/blob/master/Script/script_API.md)。

## 设备验收清单（未执行）

1. 记录 Loon build、系统版本、插件名和运行版本。确认两个入口都显示。点击「AI 工具」应记录 entry=ops、action=test、messageBound=false。
2. 用同一测试模型和路由，Message 为空和非空分别运行 test，比较状态码、耗时及 pong。若未出现入口日志，检查脚本下载和参数解析。若已有请求日志，分别对照服务商请求记录、策略、协议、超时，禁止分享密钥或原始请求头。
3. 对照 h1/h2、AUTO/SELECTED、完整路径、附加头及不同认证。核对 diagnose 与 test 的独立响应，区分不支持 /models 和实际对话失败。
4. 验证多轮历史跨运行保存、clear_history、通知复制和 discard。在可恢复的测试配置中人工核对后再试 apply、失效及失败回滚。验证完成后恢复原配置。

## 最终模拟结果

运行 `node tests/p0.test.js`，70 项通过，0 项失败。以下为测试程序输出摘录。

```text
ok 1 - Test body identical for empty, nonempty, delimiter and long Message
ok 2 - two object-argument entries with disjoint selectors and one local history entry
ok 3 - ops never accesses Message, logs only safe diagnostics
ok 4 - ambiguous and unknown actions fail closed
ok 5 - diagnose GET, selected node, explicit endpoint and timeouts
ok 6 - HTTP settings, custom auth, custom headers and no auth
ok 7 - reject malformed URLs, header injection and conflicting auth
ok 8 - network failures, HTTP classifications, no retry or duplicate done
ok 9 - malformed JSON and truncated completions never create plans
ok 10 - secrets excluded from prompt, history, output, clipboard and logs
ok 11 - multi-turn history bounded and clearable
ok 12 - explicit apply only, no replay, discard and expiry
ok 13 - untrusted action or stale plan cannot execute
ok 14 - rollback on false and exception
ok 15 - distribution mirrors match
ok 16 - sensitive summary, pasted config and provider errors do not leak
ok 17 - invalid plans and mode coercion rejected, no injected config sections
ok 18 - clipboard suggestions do not mutate configuration
ok 19 - storage failure cannot falsely confirm deletion or allow replay
ok 20 - route without selected node and malformed diagnostic JSON
ok 21 - short header values do not corrupt model JSON fields
ok 22 - endpoint forms and request defaults, no authentication over plaintext
ok 23 - disabled chat and missing target perform no operations
ok 24 - all operations isolated at manifest boundary and script URL pinned
ok 25 - async callbacks complete exactly once
ok 26 - inspect reports structure and group counts locally, with no credentials or names
ok 27 - inspect distinguishes API failure, empty object, and per-group failure
ok 28 - inspect handles missing and late callbacks without double completion
ok 29 - inspect keeps the report visible if notification posting fails
ok 30 - one group, eleven options, selected outside list, three mappings
ok 31 - near matches are diagnostic only and mixed option types are not serialized
ok 32 - chat waits for group callbacks and sends only one request after timeout
ok 33 - reject conflicting mapping, unknown target and changed selection after confirmation preview
ok 34 - only an exact validated target can be applied, even if mapping changes
ok 35 - selection stays exact when model supplies a padded name
ok 36 - chat excludes private links, SSID aliases, raw proxy definitions and credential labels
ok 37 - 11 object policies use the field matching both selection sources, with no object payloads
ok 38 - unknown or ambiguous policy fields are reported without guessing or exposing values
ok 39 - object target disappearing or duplicated before apply blocks mutation
ok 40 - chat popup copies the whole sanitized answer immediately without exposing text on lock screen
ok 41 - config and complete reply have separate clipboard actions, confirmation stays manual
ok 42 - recent conversation opens locally, newest first, copying only latest reply
ok 43 - quick questions ignore Message and cannot stage edits or overwrite pending actions
ok 44 - chat notification failure keeps popup and never resends a request
ok 45 - history labels old actions as historical and retains a readable long-answer preview
ok 46 - plain reply is copyable and cannot be mistaken for an executable plan
ok 47 - local config analysis needs no credentials, detects duplicates, conflicts and format errors
ok 48 - diff is derived from exact original lines, copied result preserves order and FINAL
ok 49 - only unique exact original lines can be replaced or deleted
ok 50 - unsafe or conflicting generated changes fail closed without partial copy or actions
ok 51 - generation ignores execution requests, preserves pending plan and excludes private source
ok 52 - generation without source labels new fragment and never claims an existing baseline
ok 53 - ordinary chat, test and shortcuts never read the separate config source
ok 54 - manual preview supports all seven sections and groups defined by user
ok 55 - reject unknown policy and rule types, script loaders, and untrusted raw lines
ok 56 - non-rule replacement yields copyable segment only and preserves whitespace
ok 57 - recent chat still displays previously generated config snippets
ok 58 - lowercase rule section and local comments remain intact without sending comments to AI
ok 59 - local policy check identifies unknown targets and respects pasted groups
ok 60 - verified changes show before/after and undo once in reverse, without HTTP
ok 61 - true from setter with stale state is not success and reverts earlier changes
ok 62 - refuse mode drift before apply and before undo, no partial writes
ok 63 - undo refuses a missing original option, a manual selection or an expired record
ok 64 - only latest actual change can be undone and no-op does not erase it
ok 65 - failed undo restores pre-undo state and reports rollback verification failures
ok 66 - undo avoids double execution on repeated callbacks, preserves an independent pending plan
ok 67 - undo supports object options when live selection matches, requires original only once
ok 68 - never overwrite third-party values during rollback and invalidate obsolete undo
ok 69 - undo record write error is reported and never presented as undoable
ok 70 - a failed setter that changed state is also rolled back and verified
# tests 70
# pass 70
# fail 0
```
