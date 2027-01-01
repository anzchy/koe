# 界面验收中的 Faber 检查

适用于改到 `apps/apple/KoeApp` 界面、设计值或图标的票。它是原有验收的补充，不替代实际截图、测试和双审。
本规则按 Faber 0.5.19 编写；先用 `faber --version` 核对，版本不同时先确认命令和误报是否仍然适用。

## 静态检查

```sh
faber audit <工作树>/apps/apple/KoeApp --static --platform macos --json
```

- 逐条读源码核实，再决定是否返工。退出码非零不等于有真问题。
- 已知误报：规则 `macos.layout.tokens` 指向 `KoeTokens.swift` 的 `Spacing`。该文件由
  `tools/ci/design_tokens.py` 生成，Faber 只认 `Generated/DS.swift`。其他文件出现同一规则仍要照查。
- 不为消除误报改文件名或加豁免。

## 截图对比

- 按现有方式取得演示版截图。没有截图条件时列为待验，不绕过权限。
- 改动前后对比：`faber diff 前.png 后.png --heatmap 热图.png --json`。差异是否合理由 delegator 看图判断。
- 多张截图用 `faber contact-sheet` 拼成一张给用户看。

## 结论与证据

- 静态结果为 `STATIC_ONLY_PARTIAL` 时，只写“静态检查通过，运行时未测”，不写成 Faber 全部通过。
  有误报时写明规则、位置和判断理由。
- 原始 JSON 和图片放在该工作树的 `.koe-evidence/` 下，不提交。

## 未经用户同意不做

- `faber target provision` 或安装虚拟机
- 授予屏幕录制权限
- `faber mcp`（有未修复的超时问题）
- `--critique` 等 AI 评审
- `faber skill install`
- 在仓库写入 `faber.yaml`
