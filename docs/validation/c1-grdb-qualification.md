# C1 GRDB 依赖资格证据

本记录只说明 C1 检查点 A 的依赖能力，不表示 KoeStore 产品、原生 App、最终平台组合或 C7 恢复已验收。

- 固定源码：`4555d485181c5f704d964a8bc58b87120bf6a046`（原 `task/36-grdb-probe`）。该探针组件已本地汇入 `ba400bbe2d8b52ad4fd3e8058dfb81c65f211e66`；此事实不更新 PR44 远端 head，也不是默认分支合并。
- 公开运行：[52102340524](https://github.com/anzchy/koe/actions/runs/52102340524)。root 已核对原始日志与哈希；本记录未重新联网或运行探针。
- 固定依赖：GRDB `7.12.1`，完整 revision `ba709ef3c4976c5bde0eea7e997d6a7e31ac1c8d`。
- 实际目标环境：macOS `26.7.3`、Xcode `26.6`、Swift `6.3.3`、SDK `26.5`；同一探针库的 iOS26 Simulator 编译通过。
- 实际结果：host 15 项测试、3 个套件和 6 个真实独立子进程阶段通过，包含保存/独立读回、迁移及重复幂等、备份/独立读取备份。

备份调用位于 [CapabilityProbe.swift](../../tools/c1-dependency-probe/Sources/C1GRDBProbe/CapabilityProbe.swift) 的 `CapabilityProbe.backup`：实际执行 `source.backup(to: destination)`，关闭后独立读取验证，不是裸拷 SQLite 文件。对应 [CapabilityProbeTests.swift](../../tools/c1-dependency-probe/Tests/C1GRDBProbeTests/CapabilityProbeTests.swift) 的 `actualBackupRetainsSnapshotWhenSourceChanges`，以及真实子进程 backup/readbackup 阶段。

原失败运行 `52099657710` 保留为历史；后续成功证据没有把失败轮覆盖或改写为成功。探针源码、测试和独立 workflow 保持原样，本轮没有增加生产 KoeStore backup API 或提前实现 C7。

PR44 现有产品目标运行 `52124345482` 在原 head `12fbd78f9e4d6a03faef36c48ff2a5bd613ce07e` 的共享 233 项测试通过后，被“两段汇总”假设误拒；其 iOS26.5 共享包和 Store 编译通过。该局部结果不等于完整产品门禁通过。F1–F4/注册协议覆盖、后续固定候选的本地/目标组合测试与双审仍待完成。

H1/H2、真实设备、私人录音、播放、断电与 C7 生产恢复均不在此证据范围。
