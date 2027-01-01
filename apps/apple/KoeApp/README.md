# koe Mac App

正式的 Mac App。KoeProbe 是独立的验证工具，两者共用 `apps/apple/project.yml`。

| 位置 | 内容 |
|---|---|
| `App/` | 应用入口和资源 |
| `Sources/KoeAppCore` | 页面状态、启动方式、文案，不依赖 SwiftUI |
| `Sources/KoeAppUI` | 窗口、页面和样式 |
| `Tests/` | `KoeAppTests` |

App 沙盒保持关闭，因为后续切换网络需要它。

## 设计值

颜色、字号、间距只在 `contracts/design-tokens.json` 中修改，然后运行：

```sh
python3 tools/ci/design_tokens.py write   # 生成 KoeTokens.swift 和强调色资源
python3 tools/ci/design_tokens.py check   # 检查生成结果，并扫描页面中的硬编码
```

## 演示模式

只在 Debug 构建中存在，全部是模拟数据，窗口副标题会注明。启动参数：
`--demo=empty`、`--demo=library`、`--demo=connect`、`--demo=settings`。
Release 构建不含演示代码和数据，CI 会检查。
