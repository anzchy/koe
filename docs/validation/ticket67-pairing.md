# Ticket 67 · 连接录音卡与保存密钥：验证摘要

## 结论

离线验收已通过本机测试。执行源码 `671b0db`，叠在待合入的 #72、#78、#66 上。此后的提交只修改本文。

- App 70 个测试方法全部通过，其中新增的连接测试使用模拟录音卡和内存存储，不碰真实蓝牙或钥匙串。
- Koe Release、Koe Debug、KoeProbe 构建通过；Release 包中没有演示内容，也没有钥匙串实测入口。
- Python 689 项、设计值检查和 Swift 凭据检查通过。
- Faber 静态检查有 1 条提示，逐条核实后判定为误报，运行时未测。这条 `macos.layout.tokens` 指向自动生成的 `KoeTokens.swift`，是已知误报。
- 环境是 macOS 27.0.1、Swift 6.4.4，不代替目标 macOS 26 CI。

## 失败对照

逐个改坏实现后运行连接测试，29 项全部按预期失败：

| 改坏的规则 | 失败的测试 |
|---|---|
| 认证被拒也保存密钥 | `rejectedKeyIsNotSavedAndCanBeCorrected` 等 5 个 |
| 不核对录音卡编号 | `savedKeyIsNotAcceptedForAnotherSerial` |
| 不检查密钥格式 | `wrongFormatSendsNothing` 等 4 个 |
| 写入失败不提示 | `authenticatedKeyThatCannotBeSavedStaysConnectedAndCanBeRetried` 等 2 个 |
| 取消后仍改状态 | `cancellingAConnectionReturnsToTheCardsAndSavesNothing` |
| 忽略意外断开 | `unexpectedDisconnectIsReportedAndCanBeReconnected` 等 3 个 |
| 认证超时说成密钥错误 | `otherFailuresAreNotCalledAWrongKey` 等 3 个 |
| 镜像泄露内容 | `secretsNeverPrintThemselves` |
| 密钥类型不脱敏 | `secretsNeverPrintThemselves` 等 2 个 |
| 部分演示参数使用真卡 | `demoNeverUsesTheRealCard` |
| 断开后连接另一张卡时不重新扫描 | `anotherCardCanBeConnectedAfterAnUnexpectedDisconnect` |
| 重连同一张卡也重新扫描 | `unexpectedDisconnectIsReportedAndCanBeReconnected` |
| 处理已结束连接的迟到事件 | `lateLossOfAnEndedConnectionIsIgnored` 等 2 个 |
| 重新扫描后仍用旧结果中的卡，或找不到时保留旧列表（2 项） | `cardThatHasLeftIsNotFoundInTheNewScan` |
| 扫描中断给出没有作用的按钮 | `interruptedScanCanBeStartedAgain` 等 |
| 卡自身信息矛盾说成“与保存的不一致” | `onlyAComparedSerialIsCalledDifferentFromTheSavedOne` 等 |
| 断开后保留未保存的密钥（2 项） | `unsavedKeyIsForgottenWithItsConnection` |
| “重试保存”跟随提示而不是密钥 | `anotherNoticeDoesNotHideTheUnsavedKey` |
| 取消后导入或读取仍改状态（2 项） | `importThatEndsAfterDisconnectingDoesNotReplaceTheNotice`、`readThatEndsAfterCancellingDoesNotChangeThePhase` |
| 读完已保存的内容前就接受导入 | `transportIsNotImportedBeforeTheSavedValuesWereRead` |
| 钥匙串恢复后回到起始页 | `keychainThatFailsWhileConnectingCanBeReadAgain` |
| 断开时等钥匙串写完才关连接（改动前的做法） | `disconnectingClosesTheLinkWhileTheKeychainStillWaits`、`stepAfterDisconnectingWaitsAndUsesANewConnection` |
| 断开后不重新扫描就连接，或下一步不等上一步结束（2 项） | `stepAfterDisconnectingWaitsAndUsesANewConnection` 等 |
| 蓝牙关闭或权限被收回说成普通断开，或“重新扫描”没有开始扫描（2 项） | `losingBluetoothWhileConnectedIsReportedAndCanBeScannedAgain` 等 |

## 已知限制

- 密钥写入默认钥匙串，查询走搜索列表，多数电脑上都是登录钥匙串。没有描述文件时不能设置“仅解锁时可读”，锁屏后钥匙串不一定上锁。
- 更换密钥会先断开当前连接；若钥匙串还在等待用户回应，要等它结束才断开。失败或取消后保持断开，旧密钥不变。
- 固件未验证时不能继续连接，因为 KoeKit 会拒绝；设计规范 §9 已按此修改。

## 未验证

- 真实钥匙串，以及重新编译后能否直接读取。
- 用真实签名身份构建。
- 真实录音卡和蓝牙权限提示。
- 浅色、深色、两种窗口尺寸、键盘和 VoiceOver 的人工查看。
