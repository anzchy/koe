# koe P0 receive contract v1

`receive.json` 是可公开的合成容器/传输样本，不含真实设备、录音、认证材料或音乐。`schema=koe-p0-v1`。本轮不生成或测试认证向量，也不更改认证算法。

- 36 个下载正反例；9 个列表正反例；8 个 Ogg 容器正反例。
- `notifications` 为按顺序注入接收回调的 hex 数组；数组边界即通知边界。
- `accept` 是独立指定的期望；下载正例须等于顶层 `expected_hex` 及 `expected_sha256`。列表 `count` 为独立清点的总数，null 表示未能核实。
- Ogg `hex` 是容器字节。其载荷是任意测试文本字节，**不是可播放 Opus**，不能用于播放或中文准确率验收。
- 生成器独立构造帧（zlib CRC-32）与 Ogg 页（多项式长除法参考 CRC）；不导入被测接收器。接收器 Ogg CRC 用逐位更新实现。
- 传输帧包含 magic、u16 LE 命令、u16 LE 正文长、正文、u32 LE zlib CRC。CRC 覆盖头和正文。
- 下载数据块偏移为结束位置；完成帧暂严格要求 u32 LE 总大小。此完成格式、8192 B 帧正文上限、128 MiB 文件上限及单流 Ogg BOS/EOS/连续序号限制均为保守对照契约，须用目标固件确认；不以合成数据宣称真卡兼容。
- 列表未知分页/结束规则；工具收集完整响应窗口、合并多响应和一致重复，要求独立总数。计数不符、无总数或超时均失败。不会猜测分页请求参数。

在本工作树根目录运行：

```sh
python3 tools/p0/build_vectors.py --check
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -v
```

`build_vectors.py`（不带 `--check`）可确定性重建样本。变更语义契约时应建立新版本目录；不要用生产数据替换本目录。当前文件 SHA-256：`b98b118ab2fe0c448df9497b21588940fce7ce1138f750aa568ccdd292325651`。
