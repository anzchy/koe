# Ticket 67 · 连接录音卡与保存密钥：验证摘要

## 结论

离线验收已通过本机测试。功能源码 `f86d23b`，测试修正后的执行源码见提交记录，叠在待合入的 #66、#78 上。

- App 50 个测试方法全部通过，其中新增的连接测试使用模拟录音卡和内存存储，不碰真实蓝牙或钥匙串。
- Koe Release、Koe Debug、KoeProbe 构建通过；Release 包中没有演示内容。
- Python 688 项、设计值检查和 Swift 凭据检查通过。
- Faber 静态检查通过，运行时未测。唯一一条 `macos.layout.tokens` 指向自动生成的 `KoeTokens.swift`，是已知误报。
- 环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

## 失败对照

逐个改坏实现后运行连接测试，10 项全部按预期失败：

| 改坏的规则 | 失败的测试 |
|---|---|
| 认证被拒也保存密钥 | `rejectedKeyIsNotSavedAndCanBeCorrected` 等 5 个 |
| 不核对录音卡编号 | `savedKeyIsNotAcceptedForAnotherSerial` |
| 不检查密钥格式 | `wrongFormatSendsNothing` 等 4 个 |
| 写入失败不提示 | `authenticatedKeyThatCannotBeSavedStaysConnectedAndCanBeRetried` 等 2 个 |
| 取消后仍改状态 | `cancellingAConnectionReturnsToTheCardsAndSavesNothing` 等 3 个 |
| 忽略意外断开 | `unexpectedDisconnectIsReportedAndCanBeReconnected` |
| 认证超时说成密钥错误 | `otherFailuresAreNotCalledAWrongKey` 等 3 个 |
| 镜像泄露内容 | `secretsNeverPrintThemselves` |
| 密钥类型不脱敏 | `secretsNeverPrintThemselves` 等 2 个 |
| 部分演示参数使用真卡 | `demoNeverUsesTheRealCard` |

## 已知限制

- 密钥写入默认钥匙串，查询走搜索列表，多数电脑上都是登录钥匙串。没有描述文件时不能设置“仅解锁时可读”，锁屏后钥匙串不一定上锁。
- 更换密钥会先断开当前连接。失败或取消后保持断开，旧密钥不变。
- 固件未验证时不能继续连接，因为 KoeKit 会拒绝；设计规范 §9 已按此修改。

## 未验证

- 真实钥匙串，以及重新编译后能否直接读取。
- 用真实签名身份构建。
- 真实录音卡和蓝牙权限提示。
- 浅色、深色、两种窗口尺寸、键盘和 VoiceOver 的人工查看。
