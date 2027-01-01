# koe Mac App

正式的 Mac App。KoeProbe 是独立的验证工具，两者共用 `apps/apple/project.yml`。

| 位置 | 内容 |
|---|---|
| `App/` | 应用入口和资源 |
| `Sources/KoeAppCore` | 页面状态、录音库的打开与读取、启动方式、文案，不依赖 SwiftUI |
| `Sources/KoeAppUI` | 窗口、页面和样式 |
| `Tests/` | `KoeAppTests` |

App 沙盒保持关闭：后续切换网络需要在沙盒之外进行。

## 设计值

颜色、字号、间距只在 `contracts/design-tokens.json` 中修改，然后运行：

```sh
python3 tools/ci/design_tokens.py write   # 生成 KoeTokens.swift 和强调色资源
python3 tools/ci/design_tokens.py check   # 检查生成结果，并扫描页面中的硬编码
```

## 录音库

默认位置是 `~/Library/Application Support/koe/library`。位置和 `libraryID` 记在旁边的
`library-location.json`，以后只按这份记录打开原库。

| 记录 | 录音库文件夹 | 启动时 |
|---|---|---|
| 没有 | 没有 | 首次启动：先写记录，再建库，最后确认 |
| 没有 | 已存在 | 不新建，提示“无法确定原来的录音库” |
| 读不出来 | 任意 | 同上，不当成首次启动 |
| 未确认 | 没有 | 建库前中断：用记录里的编号继续新建 |
| 未确认 | 完整 | 建库成功但记录没写成：打开这个库并补上确认 |
| 未确认 | 不完整，或是别的录音库 | 提示“录音库可能没有建完”，不删除任何文件 |
| 已确认 | 任意 | 只打开原库；缺失、缺少文件、被替换或损坏时进入修复页 |

`LibraryAccess` 是整个 App 唯一打开录音库的对象，下载和播放也从它取用。
打开后出错时，它先关闭录音库再查明原因；这期间的其他调用会等待，然后重新打开。
退出时先结束下载队列，再关闭录音库。

## 播放

`PlayerModel` 是整个 App 唯一的播放器，始终对应列表中选中的录音。规则都在这里，
实际播放由 `AudioFileEngine` 调用系统的 `AVAudioPlayer` 完成，并在单独的队列上运行。

- 选中另一条时暂停原录音并记住位置，不自动播放。位置只保留到退出为止。
- 用户指定的位置，在引擎真正移到那里之前，不会被引擎返回的旧位置覆盖。
- 是否放完由 `PlaybackTracker` 判断。系统声称在播放、位置却 2 秒不动（刚开始播放、定位或改倍速后放宽到 10 秒），
  靠近结尾算放完，否则算中途停止。
- 文件位置由 `LibraryAccess` 提供，文件只读打开。“文件缺失”和“待核对”的录音不打开。
- 空格播放或暂停。焦点在输入框或按钮上时，空格仍归它们使用。
- 首次播放后才接管媒体键。控制中心只显示“koe 录音”、时长、位置和倍速，不显示标题、文件名和录制时间。

## 演示模式

只在 Debug 构建中存在，全部是模拟数据，窗口副标题会注明。启动参数：
`--demo=empty`、`--demo=library`、`--demo=connect`、`--demo=settings`。
演示模式不打开也不创建真实录音库。查看其他状态：

- `--demo=many`：1000 条录音，用来检查滚动。
- `--demo=loading`：一直停在读取中。
- `--demo=missing`、`incomplete`、`replaced`、`damaged`、`in-use`、`no-access`、`newer-app`、`unknown-place`、`unfinished`：各种修复页。
- `--demo=playing`、`paused`、`file-missing`、`undecodable`：播放中、暂停、文件缺失、不能解码。没有声音。

文件缺失和待核对的录音在 `--demo=library` 中。
Release 构建不含演示代码和数据，CI 会检查。
