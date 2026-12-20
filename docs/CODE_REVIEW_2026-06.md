# CMIO Stack Code Review — June 2026

Full review of the CMIOExtension-based architecture: `PtpWebcamCameraExtension`
(extension core, USB/PTP transport, nine vendor classes), `PtpCameraAgent`
(menu-bar agent), and `PtpWebcamApp` (host app), plus cross-cutting
architecture. The DAL plugin was out of scope (kept as reference for older
macOS).

Severity: **CRIT** = crash or data-corruption class on a realistic path ·
**HIGH** = functional breakage users hit · **MED** = latent bug, robustness
gap, or DoS · **LOW** = edge case, hygiene, or doc rot.
Items marked ✓ were spot-verified against the code during the review, not
just reported by a reviewer.

Line numbers are as of commit `ae70834`.

---

## 1. Extension core (`PtpWebcamCameraExtensionProvider.swift`, `CameraStreamPublisher.swift`)

### 1.1 CRIT ✓ — CMIO stream callbacks race main-confined state
`main.swift:12` creates the provider source with `clientQueue: nil`, so CMIO
delivers `startStream`/`stopStream` on its internal queue. The
`onStreamingStarted`/`onStreamingStopped` closures (provider ~:1263) read and
mutate `usbCameras` and `pendingLiveViewStart`, which everywhere else are
mutated on `.main` (claim handling :778, open completion :1005–1018,
disconnect :1322–1326). Concurrent Swift `Dictionary`/`Set` mutation is UB;
the window is hit by the normal "user claims → CMIO starts stream"
choreography. Fix: marshal the streaming callbacks onto `.main`, or confine
all provider state to one serial queue/actor (see §7.1).

### 1.2 CRIT ✓ — Double-claim race leaks an exclusively-opened USB transport
`handleClaimCommand` (:766) guards on `usbCameras[cameraId] == nil`, but the
camera is only stored at the end of `openUsbCamera`'s main-queue completion
(:1012) — after a retry loop of up to ~3 s — and that store **overwrites
unconditionally**. A second claim in the window (agent restart + re-claim,
coalesced repost, or a malicious post) spawns a second concurrent open; the
loser's open exclusive IOUSBHost interface + live PTP session leak for the
process lifetime. The completion guards against disconnect-during-claim but
not duplicate claims. Fix: an in-flight-claims set (like
`pendingLiveViewStart`), and close any pre-existing entry on store.

### 1.3 HIGH — World-writable Darwin-notify control plane (security)
Darwin notify names/state slots have no access control. Any local process
can: force claim/release (`kDarwinClaimCameraSlot.<suffix>` — the suffix is
computable from world-readable published state, :578–602), inject
SET_PROP/TRIGGER_AF (`handlePropertyCommand` :727–760), spoof the agent's
NSAlert text via the `lvfail` chain, forge heartbeats/state, and NACK-DoS the
stream channel (the stamp is world-readable, `CameraStreamPublisher.swift:349`).
IOSurface frame injection does **not** apply (that path was removed; JPEG
decode is in-process). Impact ceiling is "local app messes with camera and
spoofs dialogs", not code execution — but it should be a documented
trade-off; minimum hardening: sanitize/length-limit alert text, consider a
shared-secret stamp on command slots.

### 1.4 MED — `_streamingCounter` / demo `_timer` touched from three queues
Read on the frame-delivery thread (:119), modified on the CMIO client queue
(:96–117), and `stopStreaming()` forced from `.main` on live-view failure
(:966–968) — unsynchronized read-modify-write. Torn counts mean missed
start/stop edges. The forced stop also desyncs the counter from CMIO's real
client count by design; later genuine `stopStream`s re-fire
`onStreamingStopped` redundantly.

### 1.5 MED — `performDump`/`generateInMemoryDump` read camera state off-queue
`dumpQueue` iterates `usbCameras.values` (:1159–1171, :1213–1215) while main
mutates the dictionary, and `generateInMemoryDump()` reads
`discoveredProperties`/`supportedOps` that the camera queue mutates during
discovery and post-SET refreshes. Same UB class as 1.1. Also: claimed-camera
match is vid/pid only — two identical bodies can return the wrong dump.

### 1.6 MED — Single-slot command channels lose commands to coalescing
Agent writes a packed command to one slot and posts; back-to-back SET_PROPs
(e.g. the sticky-property restore loop, agent `AppDelegate.swift:1020`)
overwrite each other before the extension's handler runs, and the kernel may
coalesce to a single delivery. The publish direction has anti-coalescing
machinery (`publishPostDelay`); the command direction has no sequence number,
ACK, or spacing. Claim+release back-to-back coalescing to release is mostly
self-correcting; SET_PROP loss is silent.

### 1.7 MED ✓ — ~4,700 notify registrations; 2,048 of them dead
`propSlotTokens` (:329, :399) registers 2,048 tokens for the removed
pre-`CameraStreamPublisher` protocol and is never read. The code's own
comment warns of a ~1,024-per-process token limit. `CameraStreamPublisher.init`
also ignores every `register_check` status (:138–152) and, being `lazy`, its
~259 registrations are allocated last — first to fail silently if a limit is
real. Delete `propSlotTokens`; route publisher registrations through the
logging wrapper.

### 1.8 MED — Claim failure (non-exclusive-access) publishes nothing
If all 10 transport open attempts fail for any reason other than
`kIOReturnExclusiveAccess`, `openUsbCamera` (:908–931) just returns: agent
still shows claimed, `pendingLiveViewStart` persists, CMIO clients get a
frozen stream. Needs a "claim failed" publication analogous to
`publishUsbBlocked`.

### 1.9 MED — Legacy paged slot-chain channels still torn-page-prone
`publishBytesViaSlotChain` (:687–723) — used by `lvfail`, `usbblock`,
`dumpdev`, `dumptext` — has the one-name-per-page coalescing/torn-read design
the stream protocol replaced, a weak order-insensitive additive checksum, and
no NACK. Multi-page dump texts are the most exposed. Nits: dump publishes
from `dumpQueue` not `publishQueue` (contradicts the serialization comment);
absolute `Data` indices in the checksum loop are only correct for zero-based
`Data`.

### 1.10 LOW — Misc
- Synchronous `camera.close()` (PTP CloseSession + USB teardown) on `.main`
  (:778, :1009, :1323) can stall the whole control plane on a hung camera.
- Advertised format is fixed 1920×1080 BGRA @30 but delivered frames are
  whatever the JPEG decodes to, with a fresh format description per frame and
  no discontinuity flags (:64–67, :118–136).
- `sendDemoFrame` never assigns `CVPixelBufferCreate`'s result to `err`
  (:150–157) — the `err == 0` guard is vacuous.
- Claim-slot comment (protocol file :108–111) documents a bit-packing the
  code doesn't use (it's the claim-*announce* layout); `handlePropertyCommand`
  masks propId to 16 bits while the agent packs 32.
- Heartbeat uses wall clock (:471) — clock steps cause false health verdicts.
- `kPtpCameraStatePath`, `kDarwinStateSlotCount`, `kDarwinCameraStateChanged`
  are legacy constants; the only live use is the agent deleting the /tmp file.

---

## 2. USB/PTP transport (`UsbPtpTransport.swift`, `UsbPtpBridge.m`, `UsbPtpCameraBase.swift`)

### 2.1 HIGH ✓ — `readBulkIn` rejects legal short/ZLP continuation packets
The 12-byte minimum (:287) is correct only for the first packet of a phase,
but the data-phase continuation loop (:231–240) uses the same function, so a
>4 MiB container whose final chunk is 1–11 bytes gets `shortRead` → a healthy
transaction cancelled; an exact-4 MiB-multiple transfer terminated by ZLP
breaks the following response read. `if more.isEmpty { break }` (:234) is
dead code (readBulkIn throws first). Latent for live view (<4 MB frames);
real for any full-image `GetObject`. Fix: separate first-packet validation
from continuation reads (no minimum; 0 bytes = terminator).

### 2.2 HIGH — No transaction-ID or container-type validation on receive
`sendPtpCommand` (:217–261) never checks the container's txnID against the
one sent, the response type field, or that the Canon "surplus" tail (:246–248)
is a whole container. After any desync (e.g. timeout mid-data-phase), stale
containers are accepted as the current transaction's result, and a split
surplus leaves half the real response in the pipe to poison the next
transaction. PTP desync is sticky; this is the single biggest robustness gap
in the transport. Fix: validate type/txnID/length on every phase boundary;
drain-and-retry-once on mismatch.

### 2.3 MED — `cancelTransaction` skips the drain when the cancel itself fails
(:267–278) returns before `drainBulkIn` if the CancelRequest control transfer
throws — the wedged-device case where the drain matters most. The
`unexpectedContainer` arm (:259–260) does no recovery at all. The PTP-USB
spec's Get-Device-Status poll + stall clears after cancel are also missing.

### 2.4 MED — Camera-controlled lengths drive unbounded allocation
`declaredLen` straight off the wire bounds the read loop with no cap (each
4 MB read resets the timeout, so it never self-terminates); `readU16Array`
(`UsbCameraProtocol.swift:122–126`) does `reserveCapacity` on an unvalidated
wire `UInt32` (~8 GB attempt). Clamp to `remaining`/fixed maxima. An OOM
kill here takes the camera away from every app.

### 2.5 MED — Missing ZLP on exact-multiple bulk-OUT writes
The data-out phase (:191–206) never appends a zero-length packet when
`12 + count` lands on a `wMaxPacketSize` boundary; cameras waiting for the
terminator stall into our 5 s timeout + cancel. Blocked on plumbing:
`GetPipeProperties` reads `maxPacket` and discards it (`UsbPtpBridge.m:367`).

### 2.6 MED — Dangling raw interface pointer after `close()`
`PtpUsbPipe` keeps its own copy of the `_iface` pointer
(`UsbPtpBridge.m:57`), not nulled by `PtpUsbInterface.close()` (:430–437),
and the Swift transport holds pipes strongly with no `closed` guard. Any
post-close call is a clean use-after-free — currently dormant only because
the serial camera queue makes close the last act. Cheap fix: null each
pipe's `_iface` on close + a `closed` flag in the Swift transport.

### 2.7 ~~MED~~ RESOLVED — `PTPWEBCAM_USB_OPEN_MODE` documentation
The review flagged that the default build compiles PLAIN while the bridge
comment called PLAIN "for testing" and KILL "the production path", with the
entitlements file saying the opposite. **Resolution (2026-06-10): PLAIN is
the intended production mode.** KILL is incompatible with the App Store
(cross-UID `kill()` requires an unsandboxed agent); SEIZE does not work
(ptpcamerad never voluntarily releases the device, and
`com.apple.vm.device-access` is not obtainable without an Apple grant).
Comments in `UsbPtpBridge.m` updated to match; KILL/SEIZE retained as
reference paths.

### 2.8 MED — Live-view state machine: no retry after failed startup
`performStartupTransition` failure leaves `desired=.on`/`actual=.off` with
nothing re-driving the state machine (`UsbPtpCameraBase.swift:188–197,
730–733, 755–767`), and `setDesiredLiveView` only kicks on a *change*, so a
second `startLiveView()` is a no-op. Recovery requires a full CMIO
stop/start. Fix: kick `driveLiveViewState` at the end of
`runOpenSessionPhase` and/or reset desired on startup failure.

### 2.9 MED — Dead-camera wedge: error budget is count-based, not time-based
`maxConsecutiveLiveViewTransportErrors = 90` × ~6 s per timeout ≈ 9 minutes
of black, wedged camera queue before force-stop (:867 with :826–860), and
the cycle repeats because `desired` stays `.on`. Budget by wall time
(10–15 s of consecutive timeouts).

### 2.10 LOW — Misc
- Pending-ops: re-queue-at-head fix is **correct**; but no drain kick when
  the session opens (the comment claims otherwise), `setProperty` has no
  `closing` guard (unbounded growth after teardown), and the mid-drain
  `sessionOpen` re-check is dead code (:545–569, :981–999).
- `closing` is an unsynchronized cross-thread `Bool` (:113, :330) — TSan
  bait; put it under an existing lock or make it atomic.
- `txnCounter += 1` on `UInt32` traps on overflow (years away at LV rates,
  but a guaranteed-eventual crash in a long-lived extension); use `&+=` and
  skip 0.
- `cancelTransactionID` sends `wIndex = 0` claiming IOUSBLib fills it in
  (`UsbPtpBridge.m:412`) — works only because PTP cameras use interface 0;
  composite devices would silently misroute the cancel.
- `resetDevice` proceeds past `kIOReturnExclusiveAccess` on an unopened
  handle, so it silently fails exactly when needed (`UsbPtpBridge.m:601–617`).
- `findService` leaks the prior `io_service_t` match on duplicates (:75–90).

---

## 3. Vendor camera classes

No remaining unguarded `Data.load`/`loadUnaligned` reads were found — every
call site has a length guard. Protocol claims below were cross-checked
against libgphoto2 (`camlibs/ptp2/`).

### 3.1 HIGH — Sony: incremental SET overshoots when moving from/to the enum head
`UsbSonyCamera.swift:731–784` with the sentinel filter at :519–524. The
filtered signed enum puts the canonical 0 EV at index 0; step *count* comes
from index distance but *direction* from value comparison, so 0 → +0.3 EV
walks ~14 notches and clamps at +5 EV (symmetrically for negative). Moving
from 0 EV is the common case. The post-set verification loop only observes.
Fix: derive count from value-sorted order, or step one notch at a time
re-reading until target.

### 3.2 HIGH — Sigma: SetCamDataGroup payload omits required count + checksum
`UsbSigmaCamera.swift:305–316` hardcodes header and parity to 0; libgphoto2
(`config.c::_put_SigmaFP_Aperture`) sets byte 0 to the payload byte count and
computes a real checksum over the payload — validated firmware fields. Every
Sigma property write is likely rejected. Also 3.7.

### 3.3 HIGH — Sony: GetAllPropData parser truncates table at first non-scalar
`UsbSonyCamera.swift:438–445`: `readNum` returns nil for string (0xFFFF) and
array data types, which real bodies expose; the `guard … else break` then
silently drops every later property, and discovery's settle loop happily
converges on the partial table. Skip non-scalar types with correct widths.

### 3.4 HIGH — Pentax: silent stub streams nothing
`UsbPentaxCamera.swift` overrides nothing; base defaults make
`startLiveViewSession()` return true and `fetchOneFrame()` return nil, so LV
"starts", `runFrameLoop` spins at 30 fps fetching nil, and the user gets a
black preview with no error — the exact failure `onLiveViewStartFailed`
exists to prevent. Minimum fix: override to set `liveViewStartError` and
return false.

### 3.5 MED — Nikon: mirror-settle poll skipped for PID ≥ 0x0440
`UsbNikonCamera.swift:357–359` assumes ≥ 0x0440 means mirrorless; 0x0440 =
D7500, 0x0441 = D850, 0x0445 = D3500, 0x0446 = D780 — all mirrored. Shutdown
can race the physical mirror return. Use `usesLvEx` (0x9428 presence) as the
discriminator.

### 3.6 MED — Canon/Fuji/Olympus reuse transaction IDs in retry loops
txnID is assigned at *build* time; these vendors build once and re-send the
identical bytes in retry loops (Canon `fetchOneFrame` :450/:469–484 up to
~12×; Fuji :128–146/:151–168/:223–227 up to 60×; Olympus :445–452 up to 3×).
PTP requires monotonic IDs; Nikon/Sony/Panasonic/Leica/Sigma correctly
rebuild per attempt. One-line fixes: build inside the loop.

### 3.7 MED — Sigma never sends ConfigApi (0x9035)
The constant is declared and unused; libgphoto2 sends it before any
DataGroup traffic when advertised. Discovery/LV may fail or return stale
data on gated firmware.

### 3.8 MED — Other vendor items
- **Fuji** `stopLiveViewSession` clears `fujiInLiveView` *before* the send
  (:100–121), so the base class's 3-attempt retry short-circuits to success
  after a transient error, leaving the camera in open-capture mode. Clear on
  success only.
- **Nikon** NOTLIVEVIEW budget is cumulative per session (:299, :410–421),
  never reset on a good frame — a long healthy stream eventually latches LV
  off. Reset on success like the base transport-error counter.
- **Leica** skips the LEOpenSession (0x9005) handshake libgphoto2 performs;
  bodies gating streaming/AF on it will refuse.
- **Nikon** GetVendorCodes loop iterates `0..<count` without breaking on
  read failure — hostile count = up to 4 G no-op iterations on the camera
  queue.

### 3.9 LOW — Vendor misc
- Canon: redundant filter `propId >= 0x9000 || propId >= 0xD000` (:270);
  dead `canonStdCount`; GetViewfinderData sends 1 param where libgphoto2
  sends 3.
- Olympus: `omdLiveViewActive` is write-only; its comment describes gating
  behavior that doesn't exist.
- Sony: AF button 0xD2C1 sent as 1 byte vs descriptor's UINT16 (works on
  tested bodies); GetSet byte 0x84 ("variable") misclassified as incremental.
- Panasonic: 4-then-2 value-size guessing can mis-parse and the result feeds
  live SETs, not just dumps.
- Shared `extractJpegFromLiveViewData` picks the *last* SOI — an embedded
  EXIF thumbnail would be returned instead of the frame; also rescans the
  full buffer at 30 fps for all nine vendors.

### 3.10 Vendor maturity
| Vendor | State |
|---|---|
| Nikon | Production-ready (second-order bugs: 3.5, 3.8) |
| Canon | Production-ready (3.6, dead code) |
| Sony | Production with sharp edges (3.1, 3.3) |
| Fuji | Near-production (3.6, 3.8) |
| Panasonic | Solid beta (value-size guessing) |
| Olympus | Beta (modern path plausible; E-series discovery-only by design) |
| Leica | Experimental (3.8 handshake gap) |
| Sigma | Experimental; **writes likely broken** (3.2, 3.7) |
| Pentax | Scaffold only (3.4) |

---

## 4. Agent (`PtpCameraAgent`)

Verified sound: notify-token hygiene (no leaks, transient registrations all
cancelled), no retain cycles, menu threading/reentrancy, the
`CameraStreamReceiver` protocol (start/end/retransmit on dedicated names,
stamped NACKs, serial-queue discipline), sticky-property replay.

### 4.1 CRIT — Trapping integer conversions on cross-process JSON
`CameraModel.swift:1030–1042`: `UInt16($0)`/`UInt32($0)` on values from the
extension trap on out-of-range — and under `KeepAlive=true` launchd relaunches
the agent into the same payload: a crash loop. CRC protects transit, not
version skew. Use `UInt16(exactly:)` etc. and bail to `.invalid`.

### 4.2 MED — Ghost cameras: no reconciliation after extension restart
`.disconnected` is the only removal path for `extCameras`/`stickyApplied`
(`AppDelegate.swift:124, 923–931`). An extension crash (or a lost notify —
the code itself documents tokens going quiet after sleep/wake) leaves stale
menu entries forever; camera IDs are per-attach so the set grows unboundedly.
The heartbeat the agent already subscribes to could drive an
"extension restarted → flush" purge.

### 4.3 MED — `kDarwinUsbAccessReady` posted into the void; kill-path liabilities
`handleNeedUsbAccess` (:571–585) posts the ready signal unconditionally
0.3 s after the kill attempt regardless of outcome, and **no process
registers for it** — dead signaling (the extension just sleep-retries).
The KILL path is dormant in PLAIN builds (see 2.7) but if ever re-enabled,
the sandboxed agent's `kill()` fails with EPERM logged only at `.info`.
`killProcessByName` itself is appropriately minimal (exact-name match,
no shell).

### 4.4 MED — Legacy paged channels in the agent (receiver side of 1.9)
`lvfail`/`usbblock` handlers (:657–706, :750–811): same-name per-page posts
coalesce under main-thread load (page 0 lost → message silently dropped),
additive checksum, and `totalLength` from the slot header sizes a `Data`
allocation unvalidated (up to 4 GiB on main).

### 4.5 LOW — Misc
- CRC-24 channel-suffix collisions across same-model bodies (2⁻²⁴/pair)
  route commands to the wrong camera — acknowledge in a comment.
- `WbTuneGridView` divides by `gridSize` instead of `gridSize − 1` (:55–56),
  so the menu grid and HUD grid (designed to match bit-exactly) render
  different gradients and the neutral cell is off-center.
- Camera menu order is dictionary-iteration order — nondeterministic across
  rebuilds with ≥2 cameras (:1206). Sort by name/id.
- `checkStatusItemVisibility` retry chains have no dedup guard; a
  persistently `.undetermined` verdict grows one chain per 2 s poll tick
  (:310–313, :544–553).
- Stale comments: claim-announce "ignores own posts" check doesn't exist
  (:1044); "re-register each dispatch" doesn't match the code (:386);
  `handlePropertyStateChange` registration it references doesn't exist.
- ~250–300 lines verified-dead legacy IPC: `propSlotTokens`,
  `propPageReassembler` + `CameraPropertyStatePageReassembler` (zero
  callers), `publishCameraState` (always-empty list), the XPC listener +
  protocol stubs (also accepts any peer — harmless only because it's no-ops),
  `/tmp` plist removal, unused `import ImageIO`/`IOSurface`,
  `NSCameraUsageDescription` in an agent that never touches the camera.

---

## 5. Host app (`PtpWebcamApp`)

Verified sound: OSSystemExtensionRequest delegate handling (better than
most shipping apps), heartbeat-staleness health model, StoreKit 2 structure
(entitlements cached offline, no soft-lock possible — tip jar only).

### 5.1 HIGH ✓ — Release is indistinguishable from republish; released cameras stay "ready" forever
The extension signals release by republishing the camera with empty props
(`handleClaimCommand` cmd==2 → `publishCameraConnected`), and
`CameraPropertyStore.swift:122–138` deliberately merges empty-props publishes
into the existing property dict (added to fix republish wiping the HUD). So
after release: the main-window chip stays "ready", File → Preview keeps
listing the camera, and the HUD keeps rendering *interactive* chips that
post SETs to an unclaimed camera. Fix: explicit message-type/claimed flag in
the wire JSON.

### 5.2 CRIT — HUD value wheel crashes on writable property with empty enum list
`PreviewHud.swift:738–761, 856–860`: `prop.enumValues ?? [prop.value]` yields
`[]` for a non-nil empty enum (legitimately produced by mode-locked
properties; the parser passes `"e": []` through), then `widths[currentIdx]`
indexes an empty array → app crash during preview. One
`guard !allValues.isEmpty` fixes it.

### 5.3 HIGH — Agent killed and restarted on every host-app launch
`AppDelegate.swift:257–291`: `.enabled` → unconditional `unregister` (which
terminates the running agent) + re-register. Launching the host app via the
agent's own `ptpwebcam://preview` handoff kills the menu the user just
clicked. Only restart when the agent bundle version actually changed.

### 5.4 MED — Dump flow defects
- "Stop Live View & Dump" neither stops live view nor dumps — it re-posts
  after 0.5 s and loops the same BUSY alert (:686–719).
- `pendingDumpForIssue` not reset on cancel (:715–718) — the next normal
  dump gets hijacked into the GitHub-issue browser flow.
- Issue-URL budget is 32 KB against the code's own ~8 KB safety analysis
  (:885–919), and the inline path doesn't copy to clipboard, so an
  8–32 KB dump opens a GitHub error page and the text is lost.

### 5.5 MED — Preview window lifecycle
- `assign(to:on:)` retain cycle leaks one `PreviewHudViewModel` per
  window open, each forever copying the camera dict on every publish
  (`CameraPreviewWindowController.swift:115–123`). Use `sink { [weak self] }`.
- NotificationCenter block observer never removed (:437–448); pending rebind
  work item and subscription not cancelled in `windowWillClose` (:643–646).
- `startRunning()`/`stopRunning()` on the main thread (:618–621, :643–645) —
  blocking calls, worst exactly during extension restarts. Move to a session
  queue. Minor: `aspectSet` raced between sample-buffer queue and main.
- Camera permission denied/restricted → blank window, no message (:349–350);
  `AVCaptureDeviceInput` failure has no retry and discards the error
  (:573–576).

### 5.6 LOW — Misc
- Slot-chain out-of-order log always prints the dump-*text* counter even for
  the device-list channel (:750).
- Dead Mach service plumbing: plist `MachServices` entry + agent XPC
  listener have no client anywhere; comment references a constant
  (`kPtpSurfaceSharingMachServiceName`) that doesn't exist.
- `applicationDidFinishLaunching` checks the user-notification launch key
  (as a raw string) to detect URL launches — always true for them; rescued
  only by the window-visibility clause.
- `actionForReplacingExtension` returns `.replace` unconditionally, including
  downgrades. Fine for dev; guard for release.
- `postDumpCommand` registers a fresh notify token per call and never
  cancels (slow leak).
- SubscriptionStore: purchase errors/`.pending` invisible to the user;
  product-load failure has no retry button.

### 5.7 MED — `scripts/reinstall-extension.sh` footguns
- Auto-runs `sudo -n systemextensionsctl reset` when >4 terminated entries
  exist — **wipes the machine-wide system-extension DB** (every vendor's
  extensions need re-approval), with no confirmation, whenever sudo
  credentials happen to be cached. Add an interactive confirm.
- Builds without an install/copy step, then validates and launches
  `/Applications/PTP Webcam.app` — on a fresh clone that's a stale (or
  missing) bundle while the script reports the new version number.

---

## 6. Cross-cutting

- **Protocol file duplication** ✓: `PtpCameraAgentProtocol.swift` and
  `DarwinNotify.swift` exist in agent (compiled by agent + host app) and
  extension copies. Currently code-identical (comment-only divergence,
  verified by diff) but unguarded — a build-phase diff check or shared
  framework would close it.
- **Test coverage**: ~330 test lines, all property formatters. The stream
  protocol (paging/CRC/NACK), PTP container parsing, and vendor binary
  parsers — the field-failure surface — have zero tests despite being pure
  functions over `Data`, i.e. the most testable code in the project.
- **Stale docs**: `AGENTS.md` still describes the pre-IOKit architecture
  (agent owns ICDeviceBrowser; extension reads state) and the removed
  IOSurface frame path. `PORTING_STATUS.md` predates the IOKit migration.

---

## 7. Architecture themes

1. **One ownership domain for extension state.** CMIO callbacks, `.main`,
   `dumpQueue`, `publishQueue`, `.global()` claim workers, and camera frame
   threads all touch provider state. A single serial queue (or actor) erases
   findings 1.1, 1.2, 1.4, 1.5 as a class.
2. **Three IPC generations coexist.** Dead XPC, fragile legacy paged
   channels (live for lvfail/usbblock/dump), and the new stream protocol.
   Port or annotate the legacy channels; delete the dead generation. The
   message semantics also need an explicit type field (5.1's
   release-vs-republish ambiguity is the same disease as 4.4's flag drift).
3. **Harden the transport receive path generally**, not quirk-by-quirk:
   validate container type/txnID/length on every phase boundary, drain
   unconditionally on cancel, cap wire-supplied lengths, plumb
   `maxPacketSize` for ZLP semantics (2.1–2.5).
4. **Treat every cross-process byte as hostile** — including from your own
   peer, because version skew eventually makes it one. CRC-then-trapping-
   parse (4.1) and unvalidated header lengths (4.4) break this.
5. **Cross-target invariants live only in comments** (open-mode ↔
   entitlement coupling, duplicated protocol files). Encode them in build
   settings/checks.

## 8. Suggested priority

1. Crash class: 1.1, 1.2, 4.1, 5.2 (+ 1.4).
2. Transport hardening pass: 2.1, 2.2, 2.3, 2.4.
3. Protocol semantics: 5.1 (release flag), 1.6 (command sequencing),
   1.8 (claim-failure publication), 4.2 (ghost purge).
4. Vendor: 3.1, 3.4, 3.5, 3.6; 3.2/3.7 when Sigma hardware is available.
5. Cleanup: 1.7 dead tokens, agent dead code (4.5), dead Mach plumbing,
   stale docs, 5.3 agent-restart-on-launch, script footguns (5.7).
