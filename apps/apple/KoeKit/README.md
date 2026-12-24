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
usage errors return 2. The 36 download and eight Ogg cases belong to ticket 04 and
are explicitly reported as deferred, not passed. No media playback is performed.

Local verification environment: Apple Swift 6.4.4, Xcode 27.3 (27C47), running on
macOS 27.0.1 (26A434). The executable's Mach-O minimum OS is 26.0; tests executed on
27.0.1, not macOS 26. The shared package compiled for the iOS 26.0 Simulator target
using the installed 27.3 Simulator SDK. No simulator was booted; no iOS runtime or
26.x SDK test was performed. CI, Python vector rebuilding and credential scanning
are owned by the other implementation worktree and are not claimed here.
