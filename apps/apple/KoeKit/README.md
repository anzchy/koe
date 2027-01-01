# KoeKit · P1 ticket 01 / #11

Offline Swift 6 package. Deployment targets: macOS 26 and iOS 26. No third-party
packages, CoreBluetooth objects, SwiftUI, Python runtime, credentials or device I/O.
The independent `../KoeCLI` executable package depends on this package locally.

## Modules and agreed seams

- `KoeProtocol`: bounded incremental framing, IEEE transport CRC-32, strict list
  parsing and independent-count validation. A complete response window is required;
  a timeout is never an empty card. This does not discover pagination parameters.
- `KoeTransport`: `ByteTransport` adapter seam and `SafeCommandChannel` send boundary.
  Only storage/status reads and bounded list requests are allowed in ticket 01.
  List command `0x0043` encodes two little-endian UInt32 values as **inclusive
  start/end**, with `1 <= start <= end <= 1000` and `end - start + 1 <= 5`.
  Ordering and bounds are checked before widened arithmetic. This is send-boundary
  validation, not an implementation of pagination or session authorization.
  All other opcodes and malformed request bodies are rejected before writing bytes.
  Known-sent operation tokens cannot replay. Unknown or throwing writes seal the
  channel; no automatic resend occurs. An explicitly not-sent write is not retried
  unless the caller explicitly invokes send again. Creating a new channel must not
  be used to retry an unresolved write; later session implementations must revalidate
  device, list and operation state first. Response adapters must support cancellation
  and return the complete window, including any late error.
- `KoeSession`: identity evidence, firmware evidence, session generation, list
  snapshots/coverage and pre-download candidate contracts. Weak synthetic 0.1.8
  identity is manufacturer-prefix-plus-name evidence, never a verified SN.
- `KoeDownload`: selected-input, effective-byte event stream, content/storage
  disposition and clock contracts. Download result and retention observations are
  separate. This ticket does not implement downloads, cleanup or queue recovery.
- `KoeTestSupport`: independent session, list and download stubs, synthetic storage
  faults/manual clock, transport stub and P0 JSON replay. Production module targets
  do not depend on this module. Tests and the offline CLI deliberately do.

The three independent stub tests demonstrate that tickets 02, 03 and 04 can start
without waiting on each other's implementations. Paths and digest labels used by
the stubs are synthetic descriptors; no recording files are opened.

## Wi-Fi transfer (#72)

- `HotspotController` switches the card hotspot over one reserved, authenticated
  Bluetooth connection. `HotspotCommandPolicy` allows only on, off and status; the
  close result is `closed`, `stillOpen`, `unknown` or `notOpened`, never assumed.
  `HotspotTiming` limits every step, also a write that never returns: that command counts
  as possibly sent (`sendUnconfirmed`), and its late result is dropped.
- `BluetoothCardAccess.makeHotspot(_:)` gives the App that controller under a download
  authorization (#74). It connects only when the controller opens, and holds the card's
  only connection until `end()`. `isGone` says at once whether that connection was given up
  or lost, after which nothing can switch the hotspot off. `approve` refuses it unless the selection comes from the
  same session; connecting to the same card again is another session.
  Like every other wait for a closing connection, `end()` and `disconnect()` have a limit:
  see `LimitedClosingRadio`. Past it the card stays busy until the connection is closed.
  Share one such radio among several `BluetoothCardAccess` values.
- `WiFiDownloadSource` is a `DownloadSource`, so selection, size, Ogg, digest,
  publication, registration and cancellation stay in the existing queue. Call
  `approve` before opening the hotspot; each file then uses its own TCP connection.
- The card's list cannot be read while the hotspot is open. Pass `approvedBatch` from
  that successful check to `DownloadRegistrationPolicy(library:selections:approvedBatch:)`.
  Each file is then held to the approved selection, the same card and an open hotspot.
  A newer check, a late opening or a lost or closed hotspot refuses before any file
  request. The Bluetooth initializers still read the live list for each file.
- The Wi-Fi frames have no checksum. A same-size, structurally valid but wrong file
  cannot be detected from this channel alone.
- KoeKit never joins a network and contains no hotspot name, secret or address; the
  protocol port is a constant. The caller supplies a literal local `WiFiEndpoint`; its value is redacted when printed.

Connection checks and reasons (#95):

- `LocalNetworkConnector()` requires a Wi-Fi interface and refuses a connection whose
  actual path is not on Wi-Fi. A VPN that enforces its own routes can still override
  an app's choice of interface; that case is not tested.
- `WiFiDownloadSource.checkPort()` connects, sends nothing, and returns after closing.
  It needs the same approval and open hotspot as a download, and uses neither an
  attempt nor the approval. While it runs, `begin` is refused as `busy`, and the other
  way round. Wait for its result before starting the queue.
- `reachable` means only that something accepted the connection. `localNetworkDenied`,
  `wifiUnavailable` and `timedOut` are reported when the connect time is up, because
  the system reports a denial while its prompt is still open. `unknown` means that the
  system gave no usable reason.
- `onCardConfirmed` runs when the first real reply to a file request is well formed
  and has the exact size. Until then the peer is not known to be the card.
- A reply outside the card's protocol is `DownloadIssue.unexpectedReply` in the queue's
  `failureHistory(for:)` and `issue` event. Task history keeps `invalidTransfer`, since
  existing libraries accept a closed set of codes; the reason is lost on restart.

## What the App uses

- A complete list may contain recordings larger than `ReceiveLimits.maximumFileBytes`. They cannot be
  selected (`ListingFailure.exceedsFileLimit`), authorized or queued; the other recordings can.
- `KoeLibrary.recordings()` lists registered recordings. Title, time and size are
  database facts; `fileState` is a separate metadata-only check (`present`, `missing`,
  `pendingReview`). `present` does not mean that the content was verified.
- `TaskJournalStore.batches(unfinishedOnly:)` lists stored batches with item counts;
  `history(for:)` has the details. Neither claims the task runtime or writes.
- `BluetoothCardAccess` (KoeDownload) connects, lists the card and makes a
  `DownloadSource` for a `CardDownloadAuthorization`. KoeProbe uses the same code.
  One value serves one card: create a new one to use another card.

To download and register several recordings over Bluetooth after one confirmation:

1. `refresh()`, then `listing.prepareSelections(_:)` for the chosen recordings. It reads the
   list once more for all of them; `prepareSelection(_:)` does so for each one.
2. Make one `CardDownloadAuthorization` for all of them, then `makeDownloadSource(_:)`.
3. `let review = try await access.makeDownloadReview(authorization)`, and pass it to
   `DownloadRegistrationPolicy(library:selections:sessions:lists:)` as both `sessions`
   and `lists`. `access.sessions` and `access.listing` work for the first file only.
4. Run the `DownloadQueue`, then call `disconnect()`. When the user cancels the batch,
   call `disconnect()` at the same time: `cancelRemaining()` alone waits for the running check.

Before every file the policy reads the whole list once, directly before the download
request, over new, authenticated connections to the same card. Only the last count waits for
late replies; what a contradiction after the other, complete replies can cause is listed in
`docs/validation/ticket90-list-speed.md`. One list of `n` recordings
takes `1 + 2 * ceil(n / 5)` connections, and the file takes one more: 42 for each file with
100 recordings on the card. Another card, firmware or list ends the authorization, also
when a check sees only a different count or contradictory values in one reply; restoring
the old one does not revive it. An unreadable list pauses the queue, and an explicit retry
checks everything again.

An authorization or session that has already ended is refused before the registration
intent is written. A changed list is found later, after that intent was written. Nothing is
requested then; the attempt ends with an intent that has no receipt, and the recording can
be chosen again from a new list.

`@_spi(CardAccess)` marks what KoeProbe needs for timing and tests. It is not part of
the App interface; App code must not import it.

## Verification from the repository root

```sh
swift test --package-path apps/apple/KoeKit
swift test --package-path apps/apple/KoeKit --filter CommandSafety
swift run --package-path apps/apple/KoeCLI KoeCLI contracts/p0/v1/receive.json
swift build --package-path apps/apple/KoeKit \
  --scratch-path apps/apple/KoeKit/.build/ios26 \
  --triple arm64-apple-ios26.0-simulator \
  --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)"
```

In environments where SwiftPM's nested `sandbox-exec` is denied, add
`--disable-sandbox` after `test`, `run` or `build`. This does not grant device access.
`CommandSafety` is a separately filterable Swift Testing suite; it exhaustively
checks the UInt16 opcode space and tests invalid bodies and unknown-send replay.

`receive.json` is loaded directly from the repository, not copied into either
package. CLI success means all nine **list** vectors match independent expectations
(three accepts, six rejects). Each vector prints PASS/FAIL, acceptance, record count
or a sanitized failure code. A mismatch or invalid/unreadable contract returns 1;
usage errors return 2. Transport and other unexpected execution errors are separate
failures (`reason=transportFailure` or `reason=unexpectedFailure`), never
`invalidList` and never a passing expected rejection. PASS/FAIL line formatting is
shared by the CLI and replay tests. The 36 download and eight Ogg cases belong to ticket 04 and
are explicitly reported as deferred, not passed. No media playback is performed.

Local verification environment: Apple Swift 6.4.4, Xcode 27.3 (27C47), running on
macOS 27.0.1 (26A434). The executable's Mach-O minimum OS is 26.0; tests executed on
27.0.1, not macOS 26. The shared package compiled for the iOS 26.0 Simulator target
using the installed 27.3 Simulator SDK. No simulator was booted; no iOS runtime or
26.x SDK test was performed.

## Integrated CI

The integrated `.github/workflows/koe-p1.yml` has five independent gates:
`python-contracts`, `swift-macos`, `swift-ios`, `command-safety` and
`credential-safety`. Python rebuilds and compares the shared contract; Swift loads
that same file. The macOS gate builds/tests the packages, runs KoeCLI, and reruns
the built executable without Python in PATH. Command safety executes this package's
`CommandSafety` suite and validates the nonempty test report, rather than accepting
an empty or unrelated test run. Credential checks include the Swift syntax scanner.

From the repository root in a matching Apple environment:

```sh
bash tools/ci/apple_ci.sh macos
bash tools/ci/apple_ci.sh ios
python3 -B tools/ci/run_command_safety.py --package apps/apple/KoeKit
python3 -B tools/ci/swift_credential_guard.py
```

The platform gates verify actual macOS 26 and the iOS 26 Simulator SDK; unsuitable
versions report nonzero `BLOCKED`. A deployment target of 26 compiled/run with the
local 27.x environment is not evidence that these exact-platform gates passed.
See `tools/ci/README.md` for all gates and evidence requirements. These integrated
commands are documented here; local targeted Swift tests do not claim a complete
CI or platform acceptance run.
