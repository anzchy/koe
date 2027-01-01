# koe Mac App

正式的 Mac App。KoeProbe 是独立的验证工具，两者共用 `apps/apple/project.yml`。

| 位置 | 内容 |
|---|---|
| `App/` | 应用入口和资源 |
| `Sources/KoeAppCore` | 页面状态、录音库的打开与读取、启动方式、文案，不依赖 SwiftUI |
| `Sources/KoeAppUI` | 窗口、页面和样式 |
| `Tests/` | `KoeAppTests` |

App 沙盒保持关闭。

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
退出或出错关库前，先结束下载队列，再关闭录音库；队列收不了尾时显示“上次下载还没有收尾”，不说成被别的程序占用。

## 播放

`PlayerModel` 是整个 App 唯一的播放器，始终对应列表中选中的录音。规则都在这里，
实际播放由 `AudioFileEngine` 调用系统的 `AVAudioPlayer` 完成，并在单独的队列上运行。

- 选中另一条时暂停原录音并记住位置，不自动播放。位置只保留到退出为止。
- 用户指定的位置，在引擎真正移到那里之前，不会被引擎返回的旧位置覆盖。
- 是否放完由 `PlaybackTracker` 判断。系统声称在播放、位置却 2 秒不动（刚开始播放、定位或改倍速后放宽到 10 秒），
  靠近结尾算放完，否则算中途停止。
- 文件位置由 `LibraryAccess` 提供，文件只读打开。“文件缺失”和“待重验”的录音不打开。
- 空格播放或暂停。焦点在输入框或按钮上时，空格仍归它们使用。
- 首次播放后才接管媒体键。控制中心只显示“koe 录音”、时长、位置和倍速，不显示标题、文件名和录制时间。

## 演示模式

只在 Debug 构建中存在，全部是模拟数据，窗口副标题会注明。启动参数：
`--demo=empty`、`--demo=library`、`--demo=connect`、`--demo=settings`。
演示模式不打开也不创建真实录音库。查看其他状态：

- `--demo=many`：1000 条录音，用来检查滚动。
- `--demo=loading`：一直停在读取中。
- `--demo=missing`、`incomplete`、`replaced`、`damaged`、`in-use`、`no-access`、`newer-app`、`unknown-place`、`unfinished`、`download-open`：各种修复页。
- `--demo=playing`、`paused`、`file-missing`、`undecodable`：播放中、暂停、文件缺失、不能解码。没有声音。

文件缺失和待重验的录音在 `--demo=library` 中。

录音卡页的各种状态用 `--demo=connect --card=名称` 查看。名称有 `import`、`idle`、`scanning`、`found`、`key`、
`connecting`、`connected`、`notsaved`，以及 `CardProblem` 的每个取值，如 `bluetoothOff`、`wrongKey`。
已连接后的清单用 `--demo=connect --card=connected --list=名称` 查看：`mixed`（默认，各种下载状态）、`many`（1000 条）、
`empty`、`incomplete`、`timeout`、`changed`、`large`（超过上限）、`clock`（时间异常）、`unavailable`（录音库不可用）、`loading`。
下载的各种状态用 `--demo=connect --download=名称` 查看；换成 `--demo=library` 看录音库页底部的同一状态：
- 进行中：`recovering`（等待本机检查）、`preparing`、`checking`、`receiving`、`no-time`（剩余时间未知）、`saving`、`confirming`、`cancelling`、`stopping`。
- 已暂停：`check-failed`、`not-answered`、`failed`、`bad-content`、`list-changed`、`other-card`、`no-space`、`not-writable`、`storage`、
  `not-published`、`not-registered`（已保存待登记）、`cleanup-unfinished`（已入库，本机收尾没完成）、`cannot-retry`、`original-absent`、`original-anomalous`、`original-unknown`。
- Wi-Fi 快传：`wifi-approving`、`wifi-switching`、`wifi-requesting`、`wifi-receiving`、`wifi-closing`、`wifi-confirming`、`wifi-not-used`、
  `wifi-stopped`、`wifi-expired`、`hotspot-lost`、`not-the-card`、`hotspot-open`、`wifi-unpublished`、`use-bluetooth`（改用蓝牙前的确认）。
- 已结束：`completed`、`partial`、`cancelled`、`not-started`、`start-check-failed`、`library-changed`、`library-unavailable`。
- 上次运行留下的：`interrupted`（中断）、`recovered`（已补登记）。

演示用模拟卡和内存存储，不碰蓝牙和钥匙串。示例密钥和传输层配置都是 32 个 0。

切换网络的各种状态用 `--demo=connect --network=名称` 查看，速度约为实际的 10 倍，不读取也不改变本机网络：

- 过程：`login`（先录入热点名称和密码）、`looking`、`confirm`、`notes`、`similar-confirm`、`import`、`unreadable`、`preparing`、`joining`、`wifi-off`、`no-address`、
  `similar`、`cannot-tell`、`checking`、`refused`、`timed-out`、`no-wifi-route`、`denied`、`unreachable`、`connected`（可能已连上）、
  `card-confirmed`（已确认是录音卡）、`closing`、`restoring`。
- 没有开始：`no-adapter`、`several`、`unsettled`、`not-recorded`。
- 结果：`likely`、`confirmed`、`different`、`on-card`、`not-connected`、`no-ipv4`、`wifi-still-off`、`wifi-still-on`、`unknown`、`offline`、
  `cancelled`、`not-opened`、`not-joined`、`expired`（核对已过期）、`hotspot-lost`（热点提前关闭）、`hotspot-open`、`hotspot-unknown`、`unfinished`（上次没有结束）、`not-cleared`（点“完成”后标记清不掉）。

Release 构建不含演示代码、演示数据和钥匙串实测入口，CI 会检查。

## 连接与密钥

- 打开 App 不扫描也不连接。扫描、连接都由用户点按开始，只用 KoeKit 的普通公开接口。
- 传输层配置由用户首次使用时导入，只检查格式，随后存入钥匙串。
- 录音卡密钥在认证成功后才按设备编号（SN）保存。广播标识只用来找到对应的密钥，连接后仍核对设备编号。
- 会话只认第一张验证过的卡。连接另一张卡时会自动重新扫描，换用新的会话；重连同一张卡不用扫描。
- 认证成功但钥匙串写入失败时，保持连接，提示没有保存，并可重试；断开后不再保留这把密钥。更换密钥时，旧密钥留在钥匙串里。
- 更换密钥会先断开当前连接。失败或取消后保持断开，旧密钥不变。
- 新增一类凭证时，在 `CredentialKind` 加一项，并在 `KeychainCredentialStore` 写明它的显示名称。

钥匙串用文件钥匙串，不用数据保护钥匙串。后者按授权（entitlement）划分访问组，而本机安装版没有描述文件。
没有指定具体的钥匙串：新增的条目写入默认钥匙串，读取和更新按搜索列表查找。多数电脑上两者都是登录钥匙串，但用户可以更改。
条目不同步到 iCloud。登录钥匙串解锁时可以读取；它通常在登录时解锁，锁屏时不一定上锁。

## 卡上录音

- 连接后，录音卡页第一次显示时读取清单，以后按 ⌘R 刷新。读取由 `CardListModel` 持有，切换页面不会中断它。
- 清单是否完整由 KoeKit 判断。只有清单完整、录音库也答复之后才能选择；断开或换卡时，列表和选择立即清空。
- 刷新后，文件名、录制时间和大小都相同的录音保留选择。读取失败时选择暂时不可用，下一份完整清单再核对。
- 下载状态来自 `LibraryAccess`：逐条查索引，文件只统一看一次名称和大小，不读音频内容。录音库读不出时显示“下载状态未知”。
- 录制时间比本机时间晚 5 分钟以上，或早于 2020 年时提示。koe 不设置录音卡的时钟，也不改录制时间。
- 卡在读取清单时不再回应，KoeKit 会断开连接，页面显示“读取清单超时”。

## 下载

`DownloadModel` 是整个 App 唯一的下载，两页读同一份状态。校验、登记和候选判断都由 KoeKit 完成。

- 每条录音用一个独立的 `DownloadQueue`。上一条入库、并在完整清单中确认原件仍在卡上之后，才为下一条建立队列。
- 下载结果和卡上原件分开记录、分开显示。这一批里任何一条原件不见、异常或未知，都会停止后续；最后一条也一样，不显示“下载完成”。已入库的保留。
- 已登记但本机收尾没做完时，保留原来的队列，只在本机重做收尾，不再请求文件；完成后才核对原件。
- 下载前后各读一遍完整清单，这段时间显示“正在核对”，不显示传输进度。
- 剩余时间只在收到至少 64 KB、持续至少 3 秒、且最近 3 秒内仍有进展时显示。
- 重试总是新建队列并从头下载。清单变化后不能直接重试：要结束下载，重新连接并选择。
- 整批结束或取消时断开录音卡。开始传输后 KoeKit 会自行重建连接，所以原会话结束不算意外断开。
- 打开录音库后只做本机检查：补登记已保存的文件，并列出上次中断的录音。不连接录音卡，也不自动下载。
- 下载期间不做整文件校验。本机检查没做完时，下载先等它完成，可以取消；下载中（含暂停）要求检查，会推迟到整批结束后。
  以后新增整文件校验的入口（例如手动重新核对），也要遵守这条规则。
- 下载时只阻止空闲休眠。等待用户处理、结束或取消时立即放开；合盖仍会休眠，下载显示为中断。
- 下载期间关闭窗口不退出 App。点 Dock 图标或用“前往”菜单可以重新打开窗口。

## Wi-Fi 快传

和蓝牙下载共用 `DownloadModel`：登记、重试、休眠、收尾和关库都是同一套，只有文件来源和核对清单的时机不同。
热点与传输在 `WiFiTransfer.swift`，切换网络仍归 `NetworkSwitchModel`。

顺序：先存好热点名称和密码（只有首次需要输入）→ 蓝牙核对整批清单 → 用户确认 → 打开热点 → 加入 → 检查端口 → 逐条传输 → 关闭热点 → 蓝牙核对整批原件。

- **核对只做两次。** 热点占用卡的唯一一条蓝牙连接，传输中读不到清单。关闭热点并核对之前，原件一律显示“待核对”，留存记录也只记“已保存”。
- **“可能已连上”不等于“已确认是录音卡”。** 端口能连上只是可能；收到第一条录音的有效回复才算确认。
- **先录入，再核对。** 钥匙串里没有热点名称和密码时，先请用户输入，这时还没有开始下载，也不向录音卡请求任何内容。取消录入，选择和连接都不变。
- **核对会过期。** 从核对到打开热点默认限 2 分钟，用户停在确认页也计时，录入的时间不算。过期显示“核对已过期”，不说成中断；重新核对后可以直接再试。
- **不会自己改用蓝牙。** 用户点“改用蓝牙下载…”并再次确认后才开始。取消后不保留这个意图。已入库的不重传。
- **检查网络恢复期间不能开始蓝牙下载。** 蓝牙本身不依赖 Mac 的网络，但卡的连接要等热点关闭才空出来，这时用户也可能要处理网络。有了结果就可以开始，网络没恢复也行。
- **热点没有确认关闭时** 停下，保留连接。连接还在时，在切换结果里“重新检查”会再请卡关闭一次；也可以放弃这条连接，直接核对原件。
  放弃、结束下载或蓝牙断开之后，koe 不能再请卡关闭，只提示热点可能还开着，请用户自己确认。
- **收完但没有入库的文件** 显示“已收完、待核对”，保留在本机，不自动发布。已入库、没登记的只在本机补登记。
- **每一步都有时限。** 蓝牙写入一直不返回时，5 秒后按“可能已发送”处理，不说成没发送；热点没有确认关闭就如实说明。
- **取消和退出** 先停止传输，再关热点，再结束队列，最后关库。这期间不主动断开蓝牙，因为只有它能关热点。

## 切换到卡热点

按 #79 的结论，采用手动引导加自动检测。koe 不加入、不断开网络，也不开关 Wi-Fi；不读网络名称，所以不需要定位权限。
规则在 `NetworkSwitchModel`，判断在 `NetworkReading.swift`，只有 `SystemNetworkReader` 向系统读取状态。

顺序：用户确认 → 记录原状态并写标记 → 打开热点 → 用户加入 → 检查端口 → 传输 → 关闭热点 → 检查是否恢复。
开始之后，无论成功、失败还是取消，都会走最后两步。

- **地址只决定何时去检查端口。** 端口能连上只说“可能已连上”，收到有效回复才算确认是录音卡。
  koe 只在原来连着其他网段时自动检查。原网络和卡同网段，或者原来 Wi-Fi 关闭、未加入时，新地址可能就是用户自己的网络，
  所以一律等用户点“我已加入”。
- **检查失败各有提示。** 拒绝、超时、不是经 Wi-Fi、原因不明都算没有回应，合计 3 次后不再自动检查，改为等用户点；换了地址也不重新计数。
  没有本地网络权限时不自动重试，等用户允许后点“我已加入”。网络可能变了才会丢弃上次的结果；只是网关晚到，不会再检查一次。
- **点一次“我已加入”只检查一次，只对当时连着的网络有效。** 已加入但还没有地址时，先保留这次请求；
  点的时候没有连上网络，或之后断开、换了地址，请求就作废，需要重新点。
- **读不到不等于没有。** 网卡列表、网卡或地址读不出来时按“读不到”处理：不开始切换，结束时写“无法判断”，不清除标记。
  系统说 Wi-Fi 关闭或未加入、网卡却还有地址时，也按读不到处理。缺少网关时，不断定换了网络。
- **四项结果分开报告：** 卡热点、是否离开、原网络、互联网。没有网络名称，所以连着网络时最多说“很可能已恢复”。
- **互联网只看系统的判断**（`NWPathMonitor`）。koe 不访问网站，也不发送内容。还连着或可能连着卡热点时，写“无法判断”。
- **没有恢复时** 显示手动步骤和“重新检查”。重新检查只读状态；热点没有确认关闭、和卡的热点连接也还在时，会再请录音卡关闭一次。
- **标记** 在 `~/Library/Application Support/koe/network-switch.json`，只记原来 Wi-Fi 是关闭、未加入还是已加入。写不下来就不开始，读不出来按未结束处理。
  确认网络恢复、并且确认卡热点已关闭，或用户点“完成”“已处理好，结束”后才清除；“很可能已恢复”不算确认，重启后也不知道热点是否关闭。
- **没有结束时退出** 会先询问。提示按当时的状态说明会做什么：正在进行的步骤会停止并请录音卡关闭热点；
  热点没有确认关闭、连接也还在时再请求一次；连接已经放弃或断开，或者是上次遗留的切换，都请用户自己确认。标记都会保留。此时关闭窗口不会退出 App。
- **热点名称和密码** 由用户输入一次，按录音卡存入钥匙串。名称直接显示，因为要在 Wi-Fi 菜单里找它；密码默认遮住。
- **拷贝的密码** 1 分钟后、连上录音卡后、切换结束或正常退出时从剪贴板清除；用户又拷贝了别的内容就不动。剪贴板对所有 App 可见，所以不长期保留。
  它不会传到用户的其他设备，并带有剪贴板工具约定的“保密”标记。强制退出时来不及清除。

## 本机签名版

```sh
KOE_SIGN_IDENTITY='<身份名称或 SHA-1>' bash tools/build_signed_app.sh          # Release
KOE_SIGN_IDENTITY='<身份名称或 SHA-1>' bash tools/build_signed_app.sh Debug
```

也可以把身份写在 `apps/apple/KoeApp/.signing.local` 的第一行，git 会忽略它。两者都没有时，脚本直接报错。
脚本不显示身份，但本机的构建日志可能含有它，不要外传。CI 仍用不签名的构建，不经过这个脚本。

这个版本带有你的证书信息，只在自己的 Mac 上使用，不要发布。

### 钥匙串实测

只在 Debug 构建中存在，不带参数就不会运行。它只读写合成值，并使用单独的服务名。

```sh
koe.app/Contents/MacOS/koe --keychain-check=write   # 还有 update、read、delete
```

## 公开安装包

```sh
bash tools/package_release.sh
```

结果在 `apps/apple/KoeApp/.build/release/koe-版本号/`：一个 zip 和它的 SHA-256。全部检查通过后，这个文件夹才会出现；已有同版本的包时不覆盖。

- 只用临时签名。签名中有证书或团队编号就失败，两个架构都查。
- 编译产物的调试符号含有本机路径，所以先去掉它，再签名。
- 检查规则在 `tools/ci/release_check.py`。它只输出固定代码，不显示命中的内容。App 里多出或缺少文件都会失败；确实要增加文件时，改其中的 `EXPECTED`。
- 第三方许可声明在 `App/ThirdPartyLicenses.txt`，随 App 分发。升级或增加依赖后，声明不全会失败：从依赖的源码中补上原文；新依赖还要加进 `THIRD_PARTY`。
- `unfinished.*` 文件夹里有日志和调试符号，含本机路径，不要外传。不需要时手动删除。

给用户的说明见 [`docs/install-0.0.1.md`](../../../docs/install-0.0.1.md)。
