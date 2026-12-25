# Reticle on iOS

Reticle's iOS support inspects and drives a **running** iOS app on the
**Simulator** and on a **real device** via a linked framework. On a device the
app's own UI is driven from inside the app (the host HID path over a CoreDevice
tunnel is used only by the `system` channel, for UI the app does not own):
touches are synthesized into UIKit's own event path, text goes through
`UIKeyInput`, and controls can also be activated directly. It speaks the same `reticle-protocol` wire contract as Android
(`platform="ios"`), so the host commands and the panel are reused; only the
device seams differ. Select it with `--target ios`.

```
reticle --target ios devices
reticle --target ios launch  --package <bundle-id>      # linked app
reticle --target ios app inject --package <bundle-id>   # DYLD inject (simulator)
reticle --target ios status  --package <bundle-id>
reticle --target ios ui report --package <bundle-id> --output out/
reticle --target ios ui compact out/snapshot.json
reticle --target ios ui screenshot --package <bundle-id> --output shot.png
reticle --target ios mutate  --package <bundle-id> --test-id <id> --property alpha --value 0.3
reticle --target ios ui regions out/snapshot.json
reticle --target ios act activate --package <bundle-id> --test-id <id>
reticle --target ios act tap --package <bundle-id> --test-id <id> --region "Privacy"
```

## How it works (vs Android)

| Seam | Android | iOS |
| --- | --- | --- |
| Device control / transport | `adb` + `adb forward` | `xcrun simctl` (`devicectl` for real device); **no forward** — the simulator shares the host loopback, so the host hits `127.0.0.1:<derivedPort>` directly |
| Getting the agent into the process | linked AAR / JDWP dex inject | linked `ReticleKit` / **DYLD** inject (`DYLD_INSERT_LIBRARIES` via `SIMCTL_CHILD_*`, a C constructor calls `ReticleInjectorStart`) |
| Capture | `WindowManagerGlobal` + View reflection + Compose semantics | `UIApplication.connectedScenes` → windows → `UIView` tree + SwiftUI **accessibility** (`axElement`) |
| Input | `adb input` | private CoreSimulator HID (behind `IosInputBackend`) |
| Port | `PortMap.derivePort(applicationId)` | `PortMap.derivePort(bundleId)` — same FNV-1a, computed in Swift |

The in-process agent is `reticle-agent/ios` (SwiftPM: `ReticleKit` +
`ReticleInjection` + `CReticleBootstrap`). The host logic is native in
`reticle-host` (`IosHelperClient`), no Kotlin helper. Both share the Swift
`ReticleProtocol` (`reticle-swift`).

## Multi-region controls (iOS channels)

The same collapse Android suffers exists on iOS — UILabel has no native link
handling, so real agreement rows ship as YYText-style self-drawn labels or
`UITextView` attributed text, and both report as ONE node. `RegionProbe`
(in `ReticleKit`) decomposes them through the same protocol channels:

- **`span`** — real `.link` attribute runs, with per-line rects (a `UITextView`
  lends its own TextKit stack — exact; a `UILabel` gets an equivalent stack
  rebuilt from its attributed text and `textRect(forBounds:)`).
- **`a11yVirtual`** — the sub-elements a view exposes as an accessibility
  container (the YYText pattern, self-drawn charts/seat maps). Read from BOTH
  legal conventions: the `accessibilityElements` array and the container methods
  (`accessibilityElementCount()` + `accessibilityElement(at:)`, elements built on
  demand). The view's own whole-text proxy element is filtered out. There is no
  `touchDelegate` analogue: UIKit expands a hit area by overriding
  `point(inside:with:)` — app code with no introspectable rect.
- **`colorSpan`** — a minority-colored `.foregroundColor` run that is not a real
  link ("highlight = tappable"), surfaced with its actual color.
- **`textMarker`** — script-agnostic bracketed (`«…»`, `《…》`, …) / markdown
  links on a self-drawn label, one region per marker, fired only for a
  user-interaction-enabled label flagged `suspectedMultiRegion`.
- **char grid** — exact per-character boundary X per line fragment for any
  UILabel/UITextView text, so `act tap --region "User Agreement"` resolves a
  plain phrase with no markers at all.

`act tap --region` resolves a discovered region's rect first, then falls back to
locating the substring through the char grid — same semantics as Android.
`act activate` additionally resolves `axElement` nodes (SwiftUI content, e.g. a
`NavigationLink` row with an `.accessibilityIdentifier`) and fires the element's
own `accessibilityActivate()` — the navigation/tap path that also works on a
real device.

**Discovering a region is not the same as being able to drive it**, and on a real
device (`act` has no HID there) that distinction is the whole story. What `activate` can reach is
decided by who handles the touch: a `UIControl`'s target-action, or a view /
accessibility element that implements `accessibilityActivate()`. A view whose
behaviour lives in a `UIGestureRecognizer` or in `touchesBegan/Ended` has no
in-process entry point — measured on an iPhone 13 Pro Max / iOS 26 against the
sample's own agreement rows, which are exactly that shape. `a11yVirtual` regions
are in the same position: `UIAccessibilityElement.accessibilityActivate()` answers
false unless the app implements it, and a self-drawn control usually implements
touch handling instead (measured for BOTH container conventions in
`scenario.canvasControl`). The rows in [boundaries.md](boundaries.md) carry the
measurements; what the code does about it is the three-state answer below.

## WKWebView DOM

The read-only DOM bridge is ported: a WKWebView seen during the view walk stays
an opaque node on the main thread, then the server thread evaluates the shared
DOM script (`ReticleProtocol.WebViewDomScript`, one of the two embeddings of
`reticle-protocol/scripts/dom-traversal.js` — each asserted against that file, so
this is genuinely the same script the Android bridge runs rather than a copy kept in
step by hand) via `evaluateJavaScript` with a 750 ms timeout and folds
the visible DOM in as `domNode` children — same element payload, `data-testid`
as `testId`, `domCssSelector` + computed-style / image metadata, page-to-screen
coordinate folding (CSS points are UIKit points, so the scale is normally 1.0).
`ui node --css "#id"` and `act tap --css "#id"` resolve exactly like Android.
On any failure (JS timeout, detached view) the WebView remains an opaque view
node — the honest L0 fallback.

Borrowing Playwright's injected-script design (not its runtime — Playwright
cannot attach to a system WKWebView), the walk additionally pierces **open
shadow roots** and **same-origin iframes**: pierced elements carry a chained
selector (`#shadow-host >>> #shadow-button`) and iframe content coordinates are
folded into page space, scale included (a frame under `transform: scale(…)` folds
exactly; a rotated one marks its children `geometry:approx` rather than passing a
hull off as a box). A frame whose document is withheld stays opaque and says which
wall it is — `iframe:cross-origin`, `iframe:sandboxed`, `iframe:not-loaded` — while
still publishing what IS readable from outside it (`name`, `src`, nested frame
count) and, when it was read, its own document's scroll travel.

**And on iOS a sealed frame is not the end of the road.** `evaluateJavaScript`
runs in the main frame, but WebKit also takes a `WKFrameInfo`
(`evaluateJavaScript(_:in:contentWorld:)`) and runs in *that* frame's context,
cross-origin included — the seam Playwright gets from the browser protocol. What
WebKit has no API for is *enumerating* frames, so `WebFrameProbe` obtains the
handles the only way they are handed out: a `WKUserScript` with
`forMainFrameOnly: false` puts a probe in every frame (in an isolated content
world, invisible to the page and exempt from its CSP), the host asks the main
frame to `postMessage` an index-path id to each `window.frames[i]` — allowed
across origins — each probe passes ids down to its own children, and every probe
answers over a script-message handler whose message carries the `WKFrameInfo`.
The frame is then walked by the same traversal script, handed its enclosing
frame's fold, and spliced under the frame element: the resulting nodes are
ordinary DOM nodes with chained selectors, and `act activate` routes a chain into
the frame that owns it (`via=domDispatch:frame`) — which matters most on a real
device, where in-process activation is the only input path there is.

Its limits are markers, not silence: a user script only reaches documents loaded
**after** it is installed, so a frame already on screen at the first capture
answers nothing until it navigates (`iframe:probe-needs-reload`; Reticle does not
reload an app's page to widen its own reach), a frame with no `allow-scripts` can
run no probe ever, and a capture reads at most 6 frames, 4 deep
(`iframe:probe-budget` / `iframe:probe-depth-budget`). Pinned by
`WebFrameProbeTests` on the simulator — a sealed frame read, the same frame
unread when the probe arrived late, and activation routed into it. And `act activate
--css <chain>` performs an in-process DOM activation: the agent resolves the
chain in the live document, runs an actionability check (attached / visible /
enabled / receives pointer events — honest reasons on failure), then dispatches
the full `pointerdown → mousedown → pointerup → mouseup → click` sequence. This
needs no HID surface, so it is the web-content tap path for real devices (and
for any simulator where the private HID path can't initialize).

Web pages also emit **evidence**: on first observation the agent installs
passthrough hooks (console.*, uncaught errors / unhandled rejections, fetch /
XHR timing) into each WKWebView. Events buffer in an in-page ring and drain
into `/logs` on every observation as `web_console` / `web_error` /
`web_network` entries with structured metadata (url, method, status,
durationMs). Honest boundaries: collection starts at the first observation of
a page (earlier events are absent); a document-start `WKUserScript` covers
later navigations from their start; main-frame only for the immediate install.

## Action traces (evidence packages)

Every `act` (tap / swipe / drag / type / activate) can emit a per-action
**evidence package**, the same shape Android produces, so an iOS action feeds the
`reticle serve` timeline and web panel identically. Pass `--trace-output <dir>`
(or just have a daemon running — one-shot commands auto-write into the session's
trace dir), and Reticle captures a before snapshot + screenshot, dispatches the
action, then captures an after snapshot + screenshot and writes:

```
<dir>/<millis>-<gesture>/
  before.snapshot.json  after.snapshot.json
  before.screenshot.png after.screenshot.png
  trace.json            # manifest: gesture, selector, target, result, and a
                        # compact before/after diff (the observable change)
```

The `trace.json` diff is the honest proof an action *landed* — e.g. a Pay-button
tap records `checkout.status: "Cart: 3 items" → "Paid!"`. When `reticle serve` is
running the trace publishes as an `action.trace` event targeted `ios:<pkg>`; the
manifest carries `platform: "ios"` so the daemon labels it correctly. The diff is
platform-neutral and matches `reticle-core`'s `ActionTraceDiff` field-for-field.

## Network capture (proxy / MITM / mock)

`reticle serve --target ios` puts iOS on the same host-side capture proxy as
Android — `network.*` events, HTTPS MITM, and session mocks — within the same
no-hook boundary (Loom's ceiling: no pinning bypass, no in-app trust
injection). Two host-side actions replace Android's `adb`:

Routing is never auto-applied — an iOS target has no per-app proxy hook, so it
means either the macOS *system* proxy (simulator) or the phone's Wi-Fi proxy
(device), both host/device-wide settings whose blast radius (and the risk of
stranding on a dead port if the daemon dies) is the user's to accept. `serve
--proxy-device` prints the exact steps for the target; you run and revert them.

**Simulator** (`--proxy-bind` defaults to `127.0.0.1`; the sim shares the host
network):

```
reticle serve --target ios --serial <udid> \
  --proxy-mitm true --proxy-install-ca true --proxy-ssl-hosts example.com \
  --proxy-device true
```

- CA trust is automatic with `--proxy-install-ca` — the MITM root is trusted in
  the booted simulator via `xcrun simctl keychain <udid> add-root-cert`.
- The hint prints the `networksetup -setwebproxy / -setsecurewebproxy` set +
  off commands for the active network service.

**Real device** — the phone reaches the Mac over the LAN, so bind the proxy to
the LAN with `--proxy-bind 0.0.0.0` (an explicit opt-in — it exposes the MITM
proxy on the network for the run):

```
reticle serve --target ios --serial <ecid> --proxy-bind 0.0.0.0 \
  --proxy-mitm true --proxy-ssl-hosts example.com --proxy-device true
```

The hint then prints device-side steps: set the phone's Wi-Fi proxy to the Mac's
LAN IP + port, and install + trust the CA as a profile (`--proxy-install-ca` is
simulator-only — on a device get the `.cer` onto the phone, install it under
VPN & Device Management, then enable full trust under Certificate Trust
Settings). Verified on an iPhone 13 Pro Max / iOS 26: a Safari fetch of
`https://example.com` surfaced a decrypted `GET … 200` event targeted
`ios:<ecid>`.

**Getting the CA onto the phone without AirDrop: `--proxy-phone-onboard true`.**
Loom serves a provisioning page on the LAN carrying the CA (PEM + DER), its
SHA-256 fingerprint and the proxy address, and `serve` prints the URL, the
fingerprint and a QR encoding that URL (also written to
`~/.reticle/phone-onboard-qr.png`) — scan it on the phone and install from Safari
instead of shuttling a `.cer` around. Three properties worth knowing before you
reach for it: it **rebinds the proxy to `0.0.0.0` itself**, so `--proxy-bind` is
not needed alongside it; it fails with `no LAN IPv4 address` when the Mac is on
neither Wi-Fi nor Ethernet, since the phone has to route to it; and the
provisioning server plus the LAN-wide bind stay up for the daemon's whole life,
so it is a for-the-run exposure exactly like `--proxy-bind 0.0.0.0`. The phone's
Wi-Fi proxy is still yours to set (step 1 above) — the page provisions trust,
not routing. Read the printed fingerprint against what the phone shows before
trusting.

MITM decryption is allowlist-gated (`--proxy-ssl-hosts host,*.host`) on both;
hosts not listed pass through as opaque CONNECT tunnels. Captured traffic is
attributed to `ios:<udid|ecid>` in the timeline.

## Building & running

The agent's unit tests run under XCTest on a simulator rather than under
`swift test`: `ReticleKit` is UIKit-only, so SwiftPM's host-triple runner cannot
build it — and the simulator is what gives the capture code real views, a real
window and a real TextKit stack to measure. They cover the text geometry, the
region channels, the Lottie reflection and the HTTP framing; the whole-screen
walk needs a real scene and stays the device e2e's job. Both the build and the
tests are CI gates.

```
swift build --package-path reticle-host                 # the reticle host CLI
scripts/build-ios-agent.sh                              # the agent + injection dylib
scripts/test-ios-agent.sh                               # the agent's unit tests (XCTest on a simulator)
scripts/build-sample-ios.sh SampleApp dev.reticle.sampleios   # a demo .app
scripts/e2e-ios.sh                                      # full simulator round trip
scripts/e2e-ios-device.sh <team-id>                     # full REAL-DEVICE round trip (linked path)
scripts/inject-ios-device.sh <identity> <bundle> <app>  # inject into a dev-signed device debug build
```

### Linking `ReticleKit` (the recommended real-device path)

An app links the agent and calls `Reticle.start()` once at launch — the iOS
analogue of linking the Android AAR:

- **SwiftPM**: add the `reticle-agent/ios` package and depend on the `ReticleKit`
  product (this is how `sample-app-ios` does it).
- **CocoaPods** (e.g. a KMP iOS app): two local podspecs ship for this —
  `reticle-swift/ReticleProtocol.podspec` and `reticle-agent/ios/ReticleKit.podspec`.
  Add them Debug-only and gate the start call to your non-production config:

  ```ruby
  # Podfile (inside your app target)
  pod 'ReticleProtocol', :path => '<reticle>/reticle-swift',      :configurations => ['Debug']
  pod 'ReticleKit',      :path => '<reticle>/reticle-agent/ios',  :configurations => ['Debug']
  ```
  ```swift
  // AppDelegate.didFinishLaunching — note some projects define TEST (not DEBUG)
  // for their debug config; gate on whatever their non-production flag is.
  #if DEBUG || TEST
  import ReticleKit
  _ = Reticle.start()
  #endif
  ```

## Honest boundaries

The cross-platform table — every structurally unreachable case next to the
evidence Reticle emits instead — is [boundaries.md](boundaries.md). What follows is
the iOS **mechanism** detail behind the rows that are platform-specific: why the
limit exists, what was measured, and which route was tried and rejected.

- **Coordinate gestures on a real device are synthesized inside the app.** The
  host's CoreDevice HID path serves only the `system` channel (below), so `act tap`
  (selector, `--region` or `--point`), `act swipe`, `act drag` and `act scroll-to`
  are carried by the agent: a `UITouch` placed in the application's own `UITouchesEvent` and
  delivered through `-sendEvent:` — the call UIKit makes for a finger. Hit-testing,
  gesture recognizers, scroll views and momentum therefore behave exactly as they
  do under one, which is what activation could never do. Measured on an iPhone 13
  Pro Max / iOS 26: the self-drawn agreement rows (unreachable by activation), a
  `textMarker` and a char-grid phrase per-link, and `scroll-to` realizing a row a
  lazy SwiftUI `List` had not built. The host picks the surface once
  (`IosTouchSurface`: `hid` on a simulator, `agent` on a device) so every gesture's
  evidence — `source=region:textMarker`, `settled`, coverage, obstruction, trace —
  is identical on both.

  **A route tried and rejected, so it is not tried again:** the digitizer
  `IOHIDEvent` this repo builds for the simulator CAN be constructed in-process on a
  device — IOKit's constructors resolve and `UIApplication` answers both
  `_enqueueHIDEvent:` and `_handleHIDEvent:` — and it is accepted and routed
  nowhere. All 16 combinations of sink, sender id, display-integrated flag and
  coordinate space dispatched without error and did nothing.

  **What is still out of reach is another process's UI**: a system alert, the remote
  keyboard's own window, SpringBoard, Home and app-switcher gestures. A coordinate
  no window of this process holds is refused by name (`no window of this process
  contains that point`) rather than reported as dispatched. Closing that would need
  a separate authority. **The `system` command family is that authority**: by default
  from the host over a CoreDevice tunnel (`reticle-device`: HID touch, swipe/drag and hardware buttons plus the
  device's own cross-process accessibility tree, nothing installed on the device),
  or through the XCUITest runner (`reticle-runner-ios`, `--via runner`). The
  in-process limit above is unchanged; the reach was added ALONGSIDE it.

  What the host channel's HID reaches, measured on an iPhone 13 Pro Max / iOS
  27.0.1 over USB, each with a side effect read back from the device tree:

  - **One-finger swipe** (contact, a position report every 16 ms, release; 300 ms
    by default): paged the home screen (10 icons → 25, 6 shared — the dock) and
    back to the same set; scrolled a list in Settings (18 rows → 20, 4 shared — the
    navigation chrome); from the top edge left of the notch pulled down
    Notification Center, right of it Control Center.
  - **Drag = hold, then move** (500 ms hold by default, the parameter
    swift-device-use uses): on a home-screen icon it opened the icon's menu; the
    same path with no hold launched the app. Held then moved 1 s, it put the home
    screen in edit mode and moved the icon — and dropped on another icon, made a
    folder.
  - **Buttons** (consumer page, held 80–100 ms): volume-up/down stepped the HUD's
    value 25% → 31% → 37% and back; lock blacked the display (a 46 KB screenshot)
    and a second press woke it; play-pause moved the now-playing module from
    "not playing" to the Music app, the toggle itself not observed (nothing to
    play). Siri (0xCF) changed nothing, but Siri was switched off on that phone,
    so it is left out rather than called broken.
  - **Unlocking:** a swipe up from the bottom edge unlocked a phone with no
    passcode. Later the same phone asked for its 6-digit passcode while lockdown's
    `PasswordProtected` still read `false`, so that value cannot tell a script
    whether locking is safe.
  - **Two fingers at once** (a probe; no command): `send_multitouch` with two
    contacts pinching out in Safari grew a page text element's frame from
    378×38 to 938×94, and pinching in restored it. Multi-touch reaches the
    device; a `pinch` command would be built on it.
  - **Not reached: the bottom-edge gesture.** A swipe up from the bottom edge
    (y 922–926, 250 ms or 2 s) landed in the app as a scroll, never Home or the
    app switcher; `system home` is the button instead.

  Mechanism notes for the runner, all measured on an iPhone 13 Pro Max / iOS 26:

  - The runner is granted a **backboardd HID connection**
    (`HID connection … bundleID:dev.reticle.runner.xctrunner successful`) — the
    authority an in-process `IOHIDEvent` never gets.
  - **Residency is a never-ending test method** (WebDriverAgent's trick), started by
    `xcodebuild test-without-building` against an xctestrun built once at prepare
    time. `xcrun devicectl device process launch` does NOT work: the runner starts,
    prints `Running tests...`, then exits without executing a test method.
  - **Do not delete the runner's embedded `Frameworks/XC*`.** Appium's docs say to;
    on iOS 26 that breaks the bundle with
    `Library not loaded: @rpath/XCTestCore.framework/XCTestCore`.
  - **Settings > Developer > Enable UI Automation must be ON.** When it is off the
    failure disguises itself as `channel refused` / `Exiting due to IDE
    disconnection`, naming no switch at all. If it is ON and that failure persists,
    the device's automation service has wedged and only a reboot clears it.
  - **XCUIElement queries must be issued from the test's own thread.** Serving them
    from a network queue kills the test outright, and the host sees only
    "The network connection was lost".
  - The device has **exactly one automation session**: a leftover `xcodebuild`
    child from an earlier command holds it and makes the next start fail for an
    unrelated-looking reason.

  Everything the private surface rests on is capability-probed
  (`GET /touch`), and `DeviceTouchTests` is the canary that fails by NAME when a
  future iOS moves one of the pieces.

- **`act activate` remains the action-firing path, and is still what a control
  wants.** It resolves the control in the linked agent and fires it in-process
  (`UIControl.sendActions`, else `accessibilityActivate()`).

  **The answer is three-state** (`ActivationOutcome`: `activated` / `unconfirmed` /
  `refused`), and the middle state was forced by a measurement: on an iPhone 13 Pro
  Max / iOS 26 a `UITextView` holding a `.link` run **opens that link** — the
  delegate's `shouldInteractWith` runs, the status label changes, the app logs the
  click — and `accessibilityActivate()` answers `false` anyway. Trusting the Bool
  produced the worst kind of wrong: `error: unsupported_activation_target`, exit 1,
  `{"ok":false}` about a screen that had already navigated — and because the host
  threw, `--verify` recorded nothing and `--trace-output` wrote no package, so no
  channel could contradict it. Now a dispatched-but-unacknowledged activation is
  `unconfirmed`: a warning naming the measurement, `ok:true`, and BOTH evidence
  channels run, so `--verify '#some.status'` prints either the change (it worked)
  or `unchanged` (it did not). Only a target with no activation surface at all — an
  unmatched selector, a text-range region — is `refused`, which still errors.
  Nothing in-process can tell the two `false`s apart, which is why the caller is
  handed the evidence instead of a verdict. Verified on an iPhone 13 Pro
  Max: activating the sample's UIKit button incremented its counter. This is
  limited to activatable controls — no coordinate taps and no gestures on a real
  device; use the simulator's HID path for those. **Typing is not in that list
  any more**: see the next bullet.
- **`act type` on a real device inserts the text in-process, through UIKit's own
  input pipeline.** The agent focuses the resolved field and calls
  `UIKeyInput.insertText` per character (`/type` → `TextInputEngine`), which is
  the entry point the system keyboard itself uses — so `.editingChanged`, the
  text-did-change notification and a SwiftUI `TextField`'s `@State` binding all
  fire, and the keyboard really comes up. It is NOT `mutate --property text`,
  which assigns `.text` and fires nothing. Three things were measured while
  building it, and each shaped the implementation:
  - `insertText` publishes `.editingChanged` but does **not** call
    `textField(_:shouldChangeCharactersIn:replacementString:)` — the text input
    system does that, and a programmatic insert skips it. Every app that formats,
    masks or length-limits in that delegate would have had its rule silently
    bypassed, so the engine asks the delegate itself, in UIKit's order (compute
    the caret range → ask → insert only on yes). A delegate that formats by
    rewriting the text and returning false therefore wins, as under a real key.
  - `insertText` / `deleteBackward` on a field that is **not** the first responder
    still change the text while firing nothing at all. That is `mutate` behaviour
    wearing a keypress's name, so focus is enforced: the field is focused first,
    and a field that loses focus mid-type stops the run with
    `focus-lost-after N of M character(s)` rather than typing into a dead field.
  - `--submit` fires the return key's action without a return key
    (`textFieldShouldReturn` + `.editingDidEndOnExit`), which is the iOS answer to
    Android's `/editor-action`. It reaches a **UIKit** field. A **SwiftUI**
    `TextField` is a measured miss: its delegate is SwiftUI's own
    `PlatformTextFieldCoordinator`, which answers `textFieldShouldReturn` with
    true while `.onSubmit` fires from none of the routes tried
    (`textFieldShouldReturn`, `.editingDidEndOnExit`, `.primaryActionTriggered`,
    `.editingDidEnd`, `textFieldDidEndEditing(reason: .committed)`,
    `resignFirstResponder`, inserting a newline). Since the delegate says yes
    either way, the invocation cannot be checked from inside, so the result names
    the coordinator instead of reading as a submit that worked — activate the
    screen's submit button instead.

  Two things this path does *better* than HID: non-ASCII needs no clipboard
  detour (`insertText` takes the string as it is, where the HID keyboard can only
  emit printable ASCII 0x20–0x7E), and `--type-delay` paces real per-character
  inserts. `--point` has no meaning here and is refused by name. The host resolves
  `--label` / `--region` selectors to a `ref` before sending, so the device path
  keeps the same selector precedence as everything else. The same branch runs on a
  simulator whose HID surface is missing — typing says `hid: unavailable — typed
  in-process instead` rather than refusing work it can still do.
- **`DYLD_INSERT_LIBRARIES` injection is simulator-only; real-device injection
  needs a Mach-O rewrite of a dev-signed debug build.** The built-in `app inject`
  (DYLD via `SIMCTL_CHILD_*`) is a simulator mechanism. A **production / App-Store
  build cannot be injected on a device at all** — no `get-task-allow`, library
  validation on, foreign team; that is Apple's security model, not a Reticle
  limit. But a **debug build you sign yourself** has `get-task-allow=true`, and
  that build *can* be injected without touching its source (validated on a real
  device, iPhone 13 Pro Max / iOS 26.0). Two routes that DON'T work on a
  device: `DYLD_INSERT_LIBRARIES` passed via `devicectl … --environment-variables`
  (the iOS launch path strips `DYLD_*` even for get-task-allow apps) and lldb
  `dlopen` (blocked on iOS 26). The route that works — `scripts/inject-ios-device.sh`
  — builds `ReticleInjection.framework` for device, embeds it in the `.app`, adds
  an `LC_LOAD_DYLIB` to the main binary (`scripts/macho_add_load.py`, needs
  `lief`) so dyld loads it as a normal dependency, then re-signs the framework
  AND the bundle with the **same identity** the app already uses (matching Team ID
  ⇒ library validation passes), reinstalls, and launches with `RETICLE_PORT` set
  (satisfies the injection autostart gate). It ends `runtime: healthy` over the
  same USB tunnel as the linked path. Still, injection re-signs the bundle (same
  effort as linking) and is more fragile — prefer the linked path; reach for
  injection only to drive a debug build whose source you can't or won't edit.
- **The real-device linked path** is validated (iPhone 13 Pro Max, iOS 26): build +
  sign the app, install/launch via `devicectl`, trust the developer cert
  on-device, then tunnel the agent port over USB with
  `iproxy -u <udid> <port>:<port>` (a device's loopback is not the host's).
  `status / ui report / ui compact / ui screenshot / act activate / mutate /
  debug logs` and the **action-trace evidence package** all work over that
  tunnel; screenshots come from the agent's in-process render. See
  `scripts/e2e-ios-device.sh`.

  Two things the device suite measured about *driving* a phone, both now guarded.
  An **input gesture needs `--serial <ECID>`** even though observation does not:
  with no serial the host resolves its target to the booted **simulator**, so a
  device `act type` dispatched at the simulator's screen and reported `via=hid`
  while the phone's field stayed empty. The host now refuses HID for a udid that
  is not a simulator (or one the app is not installed on) and names the ECID
  instead. And the **tunnel port collides with the same app on a simulator**,
  because the port is derived from the bundle id and a simulator shares the host
  loopback: a leftover simulator app holds `:<derivedPort>`, `iproxy` cannot bind,
  and every command then answered from the simulator while reading `runtime:
  healthy`. The script refuses to start in that state, and the host now refuses it
  too: the agent reports its simulator's udid (`RuntimeInfo.deviceId`, from
  `SIMULATOR_UDID`), and an answer from a simulator other than the target is a
  `port conflict` naming both — the same check catches one app on two simulators.
  `status` reports it as `runtime: conflict`. The reverse case (a device's tunnel
  answering for a simulator target) is caught the same way: a device agent cannot
  name its device, but it reports `RuntimeInfo.simulator=false`, which a simulator
  target refuses. An agent older than both fields is not judged.

  Two more device gotchas the script handles: use the
  hardware **ECID** as the device id (`idevice_id -l`) — it is the one id that
  works for `xcodebuild -destination`, `devicectl`, and `iproxy` alike (the
  `devicectl list devices` coredevice UUID does not match an xcodebuild
  destination) — and the device must be **unlocked** to launch (a locked or
  slept device rejects `devicectl process launch` and suspends the app). A free
  developer account caps installs at 3 apps/device, and automatic signing needs
  the team's Apple ID actually signed into Xcode (a keychain cert is not enough).
  Two more, measured on the same device: the first install of a given signing
  identity needs a **manual trust** on the phone (Settings > General > VPN &
  Device Management > the `Apple Development: …` profile) — until then
  `devicectl process launch` fails with `invalid code signature, inadequate
  entitlements or its profile has not been explicitly trusted`, which names three
  causes for one interactive fix — and the device project's SwiftPM state lives
  under its own DerivedData, so a fresh `-derivedDataPath` re-mirrors every
  dependency from the network (lottie-ios is a ~176M full-history clone) even
  though the simulator path already has it in `sample-app-ios/.build/checkouts`.
  Pass `-clonedSourcePackagesDirPath <copy of that .build>` to reuse it; the
  script does, into a temp copy, since Xcode rewrites `workspace-state.json`.
- **`ui screenshot` on a real device is the agent's in-process render, with no
  fallback.** `simctl io screenshot` is simulator-only, so the device path has
  exactly one source: the app rendering its own windows into a borrowed context
  (`via: agent`; validated on-device at native 1284×2778). What is NOT this app's
  window is absent from the picture with no second path to recover it — the
  **status bar** (SpringBoard draws it: bar is blank in the PNG), the system
  keyboard's host window, and any other process's UI. On the simulator those are
  recoverable with a device-level `xcrun simctl io <udid> screenshot`; on a device
  they are not, and the `degraded:` line is the whole answer.
- **SwiftUI addressability = accessibility.** A SwiftUI element surfaces as an
  `axElement` only when it is exposed through the platform accessibility tree
  (i.e. carries `.accessibilityIdentifier(...)` / a label). Elements with no
  accessibility identity are **not** addressable — a documented contract, not a
  bug — exactly like the Android Compose-semantics boundary. The accessibility
  runtime must be engaged for these elements to populate. On the simulator with
  Simulator.app open it already is; on a **real device it is not by default** —
  SwiftUI builds its accessibility tree lazily, only once an accessibility client
  is active, so plain observation would capture just the raw UIKit view tree. The
  agent engages it at startup with `_AXSSetAutomationEnabled(true)` (the private
  flag XCUITest sets to expose accessibility for automation — no VoiceOver, fires
  no control), so `.accessibilityIdentifier`s (e.g. `scenario.checkout`) surface
  on the **first** device observation. Verified on an iPhone 13 Pro Max / iOS 26:
  first `ui report` after launch lists all four SwiftUI scenario buttons, no
  warm-up action needed. (Note: the sibling `_AXSSetApplicationAccessibilityEnabled`
  setter symbol does not exist in `libAccessibility` — only the *automation* pair
  `_AXSAutomationEnabled` / `_AXSSetAutomationEnabled` does.)
- **`act` input (HID) is simulator-only and a capability, not a runtime-version
  cutoff.** `CReticleSimHID` synthesizes real touch/keyboard via the private
  SimulatorKit path, reverse-engineered from Xcode 26: build a real `IOHIDEvent`
  digitizer parent + finger child (`IOHIDEventCreateDigitizerEvent` /
  `…FingerEvent` / `IOHIDEventAppendEvent`), wrap it through
  `IndigoHIDMessageForTrackpadEventFromHIDEventRef`, patch the touch-target tag
  (`0x32`) into the message, and deliver it via `SimDeviceLegacyHIDClient`
  (`-sendWithMessage:freeWhenDone:completionQueue:completion:`). Keyboard goes
  through `IndigoHIDMessageForHIDArbitrary`. Verified to land on native
  UIKit/SwiftUI controls on **iOS 26.2 and 26.3** (observable side effect, not
  just a clean send). **From CoreSimulator 1155.4 (Xcode 27) the touch and
  key events go to the guest's `dtuhidd` instead**, over XPC to its
  `com.apple.coredevice.feature.remote.hid.digitizer` service (one dictionary per
  event, normalized top-left coordinates — idb's DTUHID wire format), and the
  Indigo path above is the fallback for a runtime with no `dtuhidd`. The reason is
  measured, not taste: such a guest boots with SimulatorHID's own touch service
  suppressed in favour of `dtuhidd`, our first Indigo event reconnects it, and
  whether backboardd then re-attaches it as a digitizer is a per-boot race. On iOS
  26.3.1 under CoreSimulator 1174.9 it was lost on 12 of 26 erased boots; on such
  a boot every Indigo touch was dropped until the next boot, while a `dtuhidd`
  touch landed on the same device (and 12 of 12 erased boots took `dtuhidd`
  touches). Skipping the pointer/mouse warm-up lost the race as often (6 of 12). An earlier revision built the message from
  `IndigoHIDMessageForMouseNSEvent` and delivered it over a raw `SimDeviceIO`
  mach send right; that shape *sends* without error on iOS 26.3+ but the touch
  is silently dropped (or misread as a Home gesture) — the worst failure for an
  agent that then believes it tapped. Because the correct path either lands or
  fails with an error (no silent no-op), the host guards `act tap/swipe/drag/type`
  by a **capability probe** (`reticle_sim_hid_available`), failing loudly with
  guidance to use `act activate` only when the private class/symbols are absent
  (a mismatched Xcode SimulatorKit layout) — not by iOS version. `act type` is the
  exception: with no HID surface it types in-process instead of failing, and says
  which path it took. `act` on a real device does not use HID at all (its gestures
  are synthesized in-process); the host HID surface a device does have is the
  `system` channel's.
- **SwiftUI `Text` with inline markdown links collapses in accessibility.** The
  whole Text surfaces as one `axElement` ("Read the Terms and Privacy") with no
  per-link child elements, so individual links inside one SwiftUI `Text` are not
  separately targetable — unlike UIKit rows, where the region probe decomposes
  them. Give each link its own `Link`/`Button` (or an
  `.accessibilityIdentifier`) to make it addressable.
- **Headless suspension.** An app launched by `simctl` on a simulator that isn't
  displayed gets suspended by the OS, which closes the agent's socket. Keep
  Simulator.app open (or hold the app foreground) for a reliable session.
- **No auth, loopback only** — same dev-machine-trusted model as Android. The
  agent auto-starts on injection or in DEBUG / when `ReticleAgentEnabled` is set,
  so it stays out of shipped release builds that merely link the framework.

## Measured WebKit boundary: a page's `alert()` does not reach the app

On iOS 26.3 a page calling `alert()` inside a `WKWebView` never invokes the app's
`WKUIDelegate` panel method in the sample's configuration — the controller is
alive, `uiDelegate` is set, no `deinit` fires, and the statement following
`alert()` executes immediately, so WebKit skips the panel outright. Consequence
for verification: the "a JS modal blocks the DOM bridge" case cannot be produced
this way on iOS. The sample's `webDomBlocked` scenario instead has the page block
its own JS thread with a bounded busy loop, which creates the identical condition
(`evaluateJavaScript` cannot call back) deterministically, and clears itself so
recovery is observable. When a JS modal *does* appear on iOS it is an
app-presented `UIAlertController`, which the system-dialog scenario covers.

## Measured environment fault: WebContent crashes on a disk-image-mounted runtime

On an iOS 26.3.1 (23D8133) simulator runtime mounted the old way, as a disk image
under `/Library/Developer/CoreSimulator/Volumes/`, on a macOS 27 host (2026-12), the
`com.apple.WebKit.WebContent` process segfaulted in JavaScriptCore
(`JSRopeString::resolveRope` / `resolveToBuffer`, reached from `JSON.stringify` or
`querySelector`) whenever a script resolved a concatenated string. It was not
Reticle's script: a one-line `JSON.stringify({a: 'x' + location.href})` crashed it
3 times in 4, a literal `'plain'` 0 in 4, and Safari's own page crashed the same
way with no agent in the app. Host load was not the trigger (it reproduced at a
load average of 4).

The same runtime build registered as a **cryptex mount**
(`/private/var/run/com.apple.security.cryptexd/mnt/`, the registration
`xcodebuild -downloadPlatform iOS` creates) did not crash: the same Safari page ran
cleanly 4 times in 4 with either Xcode's `simctl`, and the full
`scripts/e2e-ios.sh` passed on this branch and on `main`. `xcrun simctl runtime
list` shows which registration is live; the disk-image one is then listed as
`Unusable - Cryptex Mount Preferred`. CJK glyphs rendered as missing-glyph boxes
under both mounts — a separate, cosmetic runtime fault.

What the crash looks like through Reticle: the first DOM read fails
(`dom:unavailable`), the app's `WKWebView` comes back as `about:blank` because the
app does not reload after its content process dies, and every later read returns
an empty DOM. The DOM read's 0.75 s budget is not involved — the failing reads
return in milliseconds — so widening it would change nothing. `scripts/e2e-ios.sh`
lists the run's WebContent crash reports when it fails, so this reads as what it
is.

## Windows are `kind = .window`

Each `UIWindow` is captured as a window node (ordered by `windowLevel`, lowest
first), which is what lets `CompactObservation` compute window-vs-window occlusion
on iOS: a control under an overlay window reports `occluded-by:<windowRef>`. A
`UIAlertController` still produces no occlusion because iOS presents it inside the
presenting window — a presentation difference from Android's separate dialog
window, not a missing capability.
