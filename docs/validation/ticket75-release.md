# Ticket 75 · 0.0.1 安装包：验证摘要（离线部分）

## 结论

打包脚本、内容检查和安装说明已写好。代码已合入 #74 的候选版本，App 有了 Wi-Fi 快传，安装说明已写入用法；**Wi-Fi 快传从未用真卡验证。** 检查规则随后又改过一轮，这一版的真实打包待填。已有的试做包来自 `48de19f`，没有 Wi-Fi 快传，只用来验证脚本，不会发布。#75 的真卡验收没有开始，本票不能关闭。

| 检查 | 结果 |
|---|---|
| 安装包规则与脚本测试（合成 App，替身工具） | 52 个通过 |
| 失败对照 | 70 项全部按预期失败；另有 2 项实验程序的对照在上一轮按预期失败，代码未再改动 |
| 全部 Python 测试 | 待填（上一轮 733 个通过） |
| `tools/package_release.sh` 实跑，以及已有同版本的包时再次运行 | 本轮待填。上一轮（`48de19f`）通过；再次运行按预期以 73 退出。在 umask 077 下打包，包内权限仍是 755/644，许可声明与仓库中的文件一致 |
| 试做包的大小、来源提交 | 待填。上一轮为 7,535,248 字节，来源 `48de19f`；发布用的包合入全部票后另做，届时记录 SHA-256 |
| Wi-Fi 切换实验（#79）的 Swift 测试 | 47 个通过（上一轮，代码未再改动） |
| 目标 macOS 26 CI | 尚未运行；以 PR 上的结果为准 |

## 在真实产物上的发现

用一份较早的 Release 产物试跑了检查规则，没有重新签名，也没有启动：

- **编译产物含本机路径。** 调试符号里有 1134 处主目录路径。`strip -S` 之后为 0，所以脚本先去符号再签名。
- **SQLite 没有随包分发。** App 链接系统的 `libsqlite3`。随包的第三方代码只有 GRDB，其中一部分来自 Ruby on Rails 和 Swift。
- **Intel 部分原本没有签名。** 链接器只给 Apple 芯片的部分做了临时签名，而 `codesign` 默认只显示一个架构。检查因此直接读取每个架构的签名。

## 验收对应

| 要求 | 依据 |
|---|---|
| 版本号来自工程，App、包名一致 | `test_version_identity_system_and_descriptions_follow_the_project`、`test_the_package_carries_the_version_and_its_digest` |
| 只用临时签名，发现证书或团队编号就拒绝 | `test_any_certificate_team_or_missing_signature_is_refused`、`test_every_architecture_is_checked_for_a_signature` |
| 没有密钥、传输层配置、热点信息、`.env`、签名文件 | `test_sensitive_files_are_refused`、`test_keys_configuration_and_hotspot_values_are_refused`、`test_keys_after_0x_are_refused`；不误报 SHA-256：`test_a_digest_after_0x_is_not_a_key` |
| 没有演示内容和钥匙串实测入口 | `test_demo_and_keychain_check_are_refused`，标记取自已有的 `check.py` |
| 没有构建机路径和用户名 | `test_paths_and_names_of_the_build_machine_are_refused`、`test_every_file_is_searched_not_only_the_program`、`test_a_name_is_found_between_other_text` |
| 打包前，源码中没有已知的热点值 | `test_the_hotspot_value_is_refused_in_all_source_of_the_app`、`test_source_with_the_hotspot_value_is_refused_before_the_build` |
| 取不到用来比对的热点值就失败 | `test_without_a_hotspot_value_to_compare_there_is_no_package`、`test_without_a_hotspot_value_source_and_app_are_refused` |
| 附有第三方许可声明，缺失、为空或不全就拒绝 | `test_license_notices_must_be_complete`、`test_the_license_and_every_copyright_of_the_source_are_needed`、`test_every_way_to_write_a_copyright_is_found`、`test_every_kind_of_source_file_is_searched`、`test_missing_or_empty_license_notices_leave_no_package` |
| 不同 umask 下文件权限一致 | `test_permissions_do_not_depend_on_this_mac`、`test_every_file_and_folder_has_the_same_permissions_on_every_mac`、`test_permissions_in_the_archive_are_checked` |
| 只含预期文件，系统版本和架构正确 | `test_only_the_expected_files_are_accepted`、`test_architectures_and_minimum_system_of_the_program` |
| 失败时不留下包 | `test_any_failure_leaves_no_package` |
| 不改动已有的包，打包期间才出现的也一样 | `test_an_existing_package_is_never_replaced`、`test_a_folder_that_appears_during_the_build_is_left_alone` |
| 输出不含命中的内容 | `test_output_names_the_rule_and_never_the_content` |

## 取舍

- **用 zip，不用 dmg。** 不用挂载就能核对包里的每个文件，用户连按即可解压。代价是没有“拖到应用程序”的引导画面。
- **解压后再查一遍。** 用户拿到的是解压后的 App，所以对它重新核对签名和内容。
- **不覆盖同版本的包。** 脚本不删除任何文件，旧包由人移走。

## 检查的边界

- 密钥按格式查找：32 位十六进制文字和 PEM 私钥，含 UTF-16 形式。两个 32 位值首尾相连时会放过，因为它和 SHA-256 无法区分。以原始字节、拆开或编码后的形式写入的值查不出来，由打包前的两项源码凭据检查补充。
- 前面带下划线的 32 位十六进制文字会放过，因为编译器给内部名称用的就是这种形式。
- 前面紧挨字母或数字时，只查 `0x` 和 `0X`。其他写法（例如 `key` 后面直接跟 32 位）和带连字符的写法查不出来。
- 编译器会把 15 字节以内的文字编进指令，在 App 里可能查不到。所以热点值在打包前先查源码：`KoeApp/App`、`KoeApp/Sources` 和 `KoeKit/Sources`。拆开或换一种写法的值查不出来。
- 热点信息只能核对仓库里已知的那一个值；取不到它时，打包在构建前就失败（`HOTSPOT_VALUE_UNKNOWN`）。本机 `.env` 和钥匙串里的值不读取，所以没有比对。
- 构建机信息核对主目录、仓库位置、用户名和账户全名，不核对电脑名称。
- 许可声明核对 GRDB 的 `LICENSE` 全文，以及 `GRDB` 和 `Sources` 两个源码文件夹里每一行提到版权的文字，不限写法和文件类型。宁可多查：声明里没有这一行就失败，需要人看过再改。依赖多出、换名或源码移动时也会失败。
- **升级依赖时仍须人工核对许可。** 图片等二进制文件、没有提到版权的许可要求，以及源码只用链接指向的许可全文（例如 Apache 2.0）查不出来；这些正文在声明文件里被删减时，检查也不会发现。

## #79 实验程序

- 退出码 1 和 130 在动过网络并已恢复时，都会提醒等约 1 分钟再到 Wi-Fi 菜单核对。
- “第 N 秒”原来是循环次数。每次端口检查最多 3 秒没有计入，端口一直连不上时，标“第 60 秒”实际约在第 96 秒。现在按系统的单调时钟计算，保持时长也随之准确。

## 待验

需要用户在场并单独授权：

- 从全新状态配对、列清单、蓝牙下载、回听、退出重开。
- Wi-Fi 下载，以及同一条录音用两种方式取回后比对。代码已有入口，离线检查见 `ticket74-wifi-transfer.md`。
- 一条 30 分钟以上的录音经 Wi-Fi 下载的总耗时，含切网和恢复。
- 断开、切网失败和取消后的恢复；下载前后卡上原件仍在。

需要实机，不涉及录音卡：

- 本地网络权限的提示、拒绝和允许后重试；安装说明中 Wi-Fi 快传一节的步骤与实际画面是否一致。
- 从浏览器下载后，按安装说明首次打开；核对提示文字和按钮。
- 更新后钥匙串、蓝牙和本地网络是否再次询问。
- Intel Mac 和 macOS 26 上能否打开。
- 发布 GitHub Release，并从发布页重新下载核对 SHA-256。
