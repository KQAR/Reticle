---
name: reticle
description: >-
  Inspect and drive a RUNNING Android or iOS app from its live runtime, not its
  source or a screenshot. Use when the task involves an app on a connected
  device / emulator / simulator and you need to: read the on-screen view /
  semantic / Jetpack Compose or SwiftUI accessibility tree or embedded WebView
  DOM, find a stable selector or exact tap coordinates, tap/swipe/type real
  input, target a specific phrase or link inside a multi-region control (e.g. an
  agreement row), inspect DOM CSS styles or image resources, read back what a
  recorded run did (`trace log`), show a read-only local Web panel for a
  multi-action evidence timeline, mock or replay network traffic, read app
  runtime logs, or live-patch a UI property (text/color/size/visibility) without
  rebuilding. iOS needs `--target ios`; on a real iOS device gestures are
  synthesized in-process, and another process's UI (a permission alert,
  SpringBoard, Home) is reached only through the separate `system` channel.
  Triggers: "what's on screen", "drive the app", "change this label at runtime",
  adb/UiAutomator/Espresso/XCUITest-style UI verification.
---

# Reticle — runtime UI evidence + action harness (Android + iOS)

A tiny HTTP server runs inside the app process (loopback) and a host CLI talks to
it — over `adb forward` on Android, the shared host loopback on an iOS simulator,
`iproxy` over USB on an iOS device. Prefer Reticle over guessing from screenshots
when you need precise selectors, coordinates, or live UI state.

The CLI is on PATH as `reticle`. This guide ships inside that binary, so
`reticle update` upgrades the CLI and the guide together.

## What is here, and what to open when

This guide is the whole read-and-drive path: bring the runtime up, capture a
screen, pick a selector, act, and read the markers. The heavier machinery lives in
topics printed by `reticle skill show <topic>` — **read one only when its row
describes what you are doing**, since none of it is needed to inspect a screen or
tap a button:

| Open | When |
| --- | --- |
| `reticle skill show flows-and-waiting` | The check spans several steps (`act batch`, gates), or what you assert on arrives late (`act wait`) |
| `reticle skill show action-traces` | You need to reconstruct what a run did — evidence packages, `trace log`, replay |
| `reticle skill show keyboard` | Typing is involved, a field will not focus, `type` reported a loss, or the keyboard is covering the target |
| `reticle skill show forms` | A form line carries a marker you do not know, or a framework-built field or dropdown has no handle |
| `reticle skill show long-lists` | `act scroll-to` failed or dragged the wrong scroller, or every row of a list is needed |
| `reticle skill show wheels` | A compact line carries `wheel:` and `act wheel --to` is not enough |
| `reticle skill show webview-dom-and-style` | The target is inside a WebView, the question is computed style / geometry, or how `ui coverage` counts |
| `reticle skill show daemon-and-panel` | A run needs a durable timeline across many commands, a browser-visible panel, or network capture |
| `reticle skill show network-rules` | The app must see a different network — mock, block, map to another origin, add latency |
| `reticle skill show app-inject` | `app inject` failed, or the Android app died during it |
| `reticle skill show ios-agent-setup` | `--target ios` and the runtime is unreachable — linking `ReticleKit`, or injecting into a device debug build |
| `reticle skill show ios-device-actions` | Driving a physical iOS device: what gestures reach, and what `activate` answered |
| `reticle skill show ios-system-channel` | On a real iOS device the thing you need is NOT the app's own UI — a permission alert, SpringBoard, Home (`reticle system …`) — or you must type into an app that does not link the agent (`system type`) |

## Install (how the `reticle` binary is obtained)

`reticle` is the **Swift host** — a no-JDK native macOS 15+ arm64 binary that drives
Android through a sibling native helper (`reticle-helper`). **macOS 15+ arm64 only.**
It is installed once with the repository's `install.sh` (a SHA256-verified prebuilt
release, no toolchain) and upgraded with `reticle update`; there is **no silent
source build**. `reticle version` confirms it's ready, and says when a newer
release exists. This guide is compiled into the binary, so an upgrade changes the
CLI and the guide in one step.

The install layout and the source-build path are documented once, in
`README.md` → **How the CLI is obtained**.

## Prerequisites (check, don't assume)

- The CLI is installed/buildable: `reticle version` (any output means it's ready).
- A booted device/emulator in the **`device`** state: `reticle doctor`. It now
  flags `offline`/`unauthorized` devices explicitly — those can't be driven until
  fixed (re-plug USB / accept the on-device debugging prompt).
  For each online Android device it also prints maker/model/Android/ROM and any
  vendor finding with that ROM's repair (`--json`: `devices[].checkup`): a proxy
  left on the device (global `http_proxy`, or a Wi-Fi network's own proxy — ColorOS
  copies `serve --proxy-device`'s proxy there, where adb cannot clear it), and on
  MIUI/HyperOS the "USB debugging (Security settings)" switch every `act` input
  needs. A finding of kind `unchecked` is a requirement adb cannot read, not a
  failure doctor saw — check that switch before blaming the app for an ignored tap.
- **One** target device. With several attached (e.g. a phone + a stray emulator),
  every driving command fails fast listing the candidates — scope it with a global
  `--serial <id>` (or export `ANDROID_SERIAL`, which Reticle also honors). `doctor`
  and `reticle devices` always list them all regardless.
- **The device is leased to one worktree at a time.** Every command that changes
  the device (`act` except `wait`, `app launch|inject`, `mutate`, `system` input)
  takes a lease for the worktree it runs in; a command from another worktree fails
  with `lease held: device <id> is being driven by another worktree`, naming the
  holder's path, branch and last command. That is another session mid-flow, not a
  broken device: reads (`ui report`/`compact`/`screenshot`) still work, the lease
  frees after 5 min idle, and `RETICLE_LEASE_STEAL=1 reticle …` takes it over —
  only when the holder is done or the user says so, since the holder's next input
  is then refused in turn.
- `ANDROID_HOME` set, or adb on PATH.
- The target app must expose the Reticle in-process server. Three cases:
  - **Linked app** (you control the build): add the `reticle-agent` AAR — a
    no-op ContentProvider auto-starts the server, no code changes.
  - **Debuggable app without the AAR**: run `reticle app inject --package <pkg>`
    (the app must already be **running**). It loads a payload dex into the live
    process over JDWP and starts the same runtime — **no repackage, no root**,
    works even on locked `user` builds where `wrap.sh` is blocked. After it, every
    other command works unchanged. The target must already hold the `INTERNET`
    permission (real apps do); non-debuggable release builds still need Frida/root.
    Bring the app to the **foreground** first and do **not** send it input while the
    injection runs; if it fails with an ANR verdict, `reticle skill show app-inject`.
  - **Truly unreachable** (non-debuggable, no AAR): without an injection path
    `reticle ui report` cannot reach the app — say so rather than inventing data
    (use `reticle debug logcat` to confirm no agent, and `reticle ui screenshot`
    to still see the screen). The bundled `sample-app` links the agent (the
    `noagent` flavor is the test target for `app inject`).

On **iOS** (`--target ios`) the same "get the agent in" story has an analogue,
but **`app inject` above is Android-only, and its DYLD twin is simulator-only** —
neither reaches a real device. A simulator takes `reticle --target ios app
inject` or a linked build; a real device takes a linked build (recommended) or a
Mach-O rewrite of a debug build you signed, and a production / App-Store build is
unreachable by design. Routes, prerequisites and the two on-device dead ends:
`reticle skill show ios-agent-setup`.

## Ports are per-app

Each app's port is derived from its `applicationId`, by the agent and the CLI alike,
so you normally never pass `--port`. Override with `RETICLE_PORT` in the app plus
`--port` on the CLI.

## Health & conflict checks (run when something looks wrong)

Before any snapshot/act/mutate Reticle does a fast (~2s) classified probe of
`/runtime` and fails with a precise message instead of hanging ~15s on a socket
timeout. Use `status` to inspect the live state:

```bash
reticle status                       # device readiness + what the registry knows
reticle status --package <pkg>       # full probe: app running? port? runtime health + identity
reticle debug logcat                 # the agent's OWN startup lines (works even when HTTP is dead)
```

`status` reports one of: **HEALTHY** (and whether the identity matches the
requested package — a mismatch is a port **CONFLICT** with another linked app),
**UNREACHABLE** (connection refused — app not running or agent not linked; status
cross-checks `debug logcat` to tell *not-linked* from *bound-port-failed*),
**UNRESPONSIVE** (connected but no response — stale socket / hung server; fix
with `adb shell am force-stop <pkg>` then relaunch), or **FOREIGN** (some other
server on the port — pick a different `--port`).

`status --package <pkg>` also compares the current app PID/runtime with the last
Reticle observation for that `serial + package`. If it prints `advisory:`, treat
the previous snapshot/alias/trace context as stale: the app may have restarted,
stopped, or lost its healthy runtime. JSON output carries the same object under
`data.advisory`; when `serve` is running the warning is also published as a
`runtime.advisory` session event.

`doctor`/commands also pre-check device readiness: an `offline` device triggers a
bounded `adb reconnect`, and `unauthorized`/`offline` produce an actionable error
instead of a 30s hang.

## Screenshots without the agent

`reticle ui screenshot [--package <pkg>] [--output shot.png]` uses the agent's
`/screenshot` when the runtime is reachable, and otherwise falls back to
`adb exec-out screencap`. This is the honest degraded mode for apps that don't
link the agent: you can still see the screen (and drive it via `adb`-backed
`act`/`--point`) even when no structured tree is available.

**Do not read a blank rect as "nothing was drawn."** The two capture paths are blind
in complementary ways and each says so (`pixels:unavailable`, `screencap:blank` —
see **Honest boundaries** below for which path to switch to). `ui screenshot`
prints a `degraded:` line for whatever the picture it just wrote is missing.

On **iOS** the fallback is narrower, so say which path produced the picture:
`reticle --target ios ui screenshot --package <bundle-id> --output shot.png`
prints `via agent` or `via simctl`. The device-level path is `simctl io`, which is
**simulator-only** — on a **real device** the agent's in-process render is the only
source (over the `iproxy` tunnel; the app must be foreground, since a suspended app
loses its loopback socket). So on a device, anything that is not this app's own
window is absent from *that* picture: the **status bar**, the system keyboard's
host window, another process's sheet. There is one other source for it — `reticle
system screenshot` is display-level and includes whatever covers the app — it
needs the device attached over USB in developer mode
(`reticle skill show ios-system-channel`). Without it, report the gap as a boundary,
never as "the screen was empty."

## Core workflow

```bash
reticle doctor                                   # verify adb + devices (flags offline/unauthorized)
reticle app launch  --package <pkg>              # launch + adb forward + wait for runtime (LINKED apps)
reticle app inject  --package <pkg>              # debuggable app w/o the AAR: load+start the runtime over JDWP
reticle status      --package <pkg>              # probe runtime health + identity if anything's off
reticle ui report   --package <pkg> --output reticle-report
reticle ui compact  reticle-report/snapshot.json # token-cheap, one line per interactive/labelled node
reticle ui outline  --live --package <pkg>       # numbered outline + @N alias cache (ANDROID-only)
reticle ui node     reticle-report/snapshot.json --test-id <id>   # full node
reticle ui node     reticle-report/snapshot.json --css '#pay'      # WebView DOM node
reticle ui tree     reticle-report/snapshot.json --semantics  # semantic tree
reticle ui style    reticle-report/snapshot.json # geometry + style per node, in px/dp/sp, with provenance
reticle ui coverage --live --package <pkg>       # what share of this screen has no selector over it, and why
```

Use `--json` when another tool or script will parse the result. Helper-backed
commands return one envelope shape: `{ "ok": true, "data": ... }` on success and
`{ "ok": false, "error": ... }` on failure. Keep text output for human-readable
interactive sessions.

Repeated command loops are fast by default: the first helper-backed command
starts a small per-device resident daemon (Unix socket under
`~/.reticle/helperd/`) and later commands reuse its warm helper automatically —
nothing to start or clean up (it exits after 600s idle). `--no-daemon` /
`RETICLE_NO_DAEMON=1` opts out; bring-up failures fall back to a direct spawn
on their own, so never treat the daemon as a precondition.

Send the **compact** observation to reason about the screen; query specific refs
with `ui node` only when you need full properties. Keep the full snapshot on
disk.

`compact` **folds anonymous layers into the node they wrap**. Toolkits build one
on-screen row out of several views and only one of them is nameable — an iOS
`UIPickerView` row is a cell, a label, and the cell's content view, three lines
with one meaning. A layer folds only when it has no id/label/text/region/scroll/
wheel of its own, a named node's tap point falls inside it, it *hugs* that node
(at least as large, at most 2×), and the two are related; the survivor inherits
`tappable`, so a folded row never reads inert. When anything folded, the last line
says how many. Nothing leaves the snapshot: every folded node keeps its ref and
properties, reachable with `ui node --ref rN` and visible in `ui tree`.

`compact` also **caps the list at 200 items** (`ui style` at 500), and a capped
run ends with `(N more item(s) beyond this projection's cap …)` — unlike a fold,
those items are not printed at all, so never read a compact carrying that line as
the whole screen; reach the rest with `ui tree` / `ui node --ref`.

`ui outline` and the `--alias @N` it hands out are **Android-only** — the alias
cache lives in the Kotlin helper, and `--target ios` refuses both by name rather
than running with no selector. On iOS the equivalent loop is `ui compact --live`
plus a stable handle (`--test-id` / `--label` / `--css`).

`ui outline --live --package <pkg>` is the fastest ad-hoc agent loop: it prints
**on-screen** labelled/interactive nodes as `@1`, `@2`, ... and writes a short-lived
alias cache for that package. A row below the fold is reached with `act scroll-to`
and then re-outlined. Repeated vertical controls are annotated as
`item i/n` so list rows can be compared without opening the full snapshot.
`act --alias @N` re-resolves the cached entry against the **live** tree before
acting (matched by the entry's selector, then label+role; nearest to the cached
frame on ties), so a keyboard appearing or a relayout between outline and act
does not land the tap on stale coordinates — the cached frame is only used when
the runtime is unreachable, and `source` in the result tells you which path ran
(`outline:@N->live` vs `outline:@N (cached frame)`). Still re-run outline after
navigation or modal changes: `@N` numbering describes the outlined screen, not
the new one. The `item i/n` text is a hint, not a selector. Stable automation
should still prefer `--test-id`, `--resource-id`, or `--css`.

A DOM node's `css=` on those lines is the **shortest form that still names that one
node** in the capture — `#id` when it has a unique one, otherwise the shortest tail
of its path (`div.form-row:nth-of-type(3) > … > input.control`), and the full
lineage only when nothing shorter is unique. Copy the handle as-is — it is
what `--css` will re-resolve.

**`rN` refs are single-snapshot handles.** A ref is the traversal INDEX of a node
in the capture it came from — any relayout, and in a WebView any re-render,
renumbers the whole tree. On a DOM-heavy screen a ref read out of one `ui report`
can be dead a second later, so do not carry refs between commands: address native
nodes by `--test-id` / `--resource-id` / `--label`, and DOM nodes by `--css`
(which survives a re-render, and takes `:nth-of-type(n)` so a captured path can be
shortened by hand). A `--ref` miss says this and offers such handles.

**A DOM rect that cannot be right says so.** A DOM rect is folded from page
coordinates into device coordinates through the host view's frame and the page's
scroll offsets. When that fold is wrong, a css tap misses while reporting
`settled=1`. Reticle states the one case it can prove — a rect whose centre lands
outside the web view that draws it — as `warning: … folded to a point OUTSIDE the
web view that draws it`. Re-capture, and if it persists: on **iOS** use `act
activate --css`, which needs no coordinates; on **Android** there is no such path
(`act activate` is iOS-only, because it exists to replace an HID surface Android
has), so fall back to `act tap --point` off a screenshot and say that is what
happened. A smaller disagreement has no second source to be judged
against and is NOT guessed at, so a css tap that misses on a page with no warning is
still worth checking against a screenshot.

**Stacked screens: `--window top`.** A capture holds EVERY live window of the
process, and on Android a screen pushed over a still-alive one is the common case.
Flattened by geometry the two interleave: framework ids like `#content` and
`#etContent` appear once per window, and the fields you are driving end up a dozen
aliases apart with unrelated content wedged between them. Two things address it:

- **grouping is automatic.** With more than one window, `ui compact` and `ui outline`
  emit a `window <ref> <what> [top]` / `[behind the top window]` header per window,
  topmost first, and indent its nodes under it. Nothing is dropped, and a single-window
  screen is unchanged;
- **`--window top`** (or `--window <ref>`) on any `ui` view narrows the capture to one
  window before rendering — `tree`, `compact`, `outline`, `style`, and the `@N`
  numbering that follows from the outline, all together. That is usually what you
  want: the screen the user is looking at, several-fold cheaper to read.

`--depth <n>` is the other narrowing knob on a `ui` view: it stops the printed
walk at that depth (the capture is unchanged), which is how a deep tree is read
top-down without the leaves.

Prefer scoping over filtering `occluded-by:` yourself. That marker is overloaded —
it also means "under the keyboard" and "under a popup in the SAME window", which
are different situations with different responses.

**`--live` — inspect the running app without writing a report.** Any `ui` view
(`node`/`compact`/`tree`/`regions`/`style`) takes `--live --package <pkg>` instead of a
snapshot path: it pulls the CURRENT tree straight from the runtime and prints it,
writing nothing to disk. Use it for the cheap "what does that one node say right
now?" check — no 300-node report to grep:

```bash
reticle ui node    --live --package <pkg> --resource-id rata   # one node, live
reticle ui compact --live --package <pkg>                      # whole screen, live
reticle ui compact --live --package <pkg> --window top          # only the top window
reticle ui compact --package <pkg>                             # same thing: no path means live
```

`--package <pkg>` with no snapshot path already implies `--live`, so the flag is
optional; it is kept for scripts that pass it. A path, when given, always wins.

A WebView target, or a question about computed style / box geometry rather than
which node to tap: `reticle skill show webview-dom-and-style` (`ui style`, `ui node
--css`, how DOM nodes fold into the tree).

## Acting on the app

Selector resolution is semantic-first, then view-tree frames, then a raw
point — pass `--test-id`, `--resource-id`, `--css`, `--ref`, or `--point x,y`.
On Android, a node's `testId` is filled from the first of: Compose `testTag` /
classic `view.tag` string (React Native's `testID` writes this), React Native's
`nativeID` (a keyed view tag), then the resource-id entry name — so RN screens
with `testID` or `nativeID` props are targetable by `--test-id` without any
resource ids. When a selector cannot be resolved, Reticle reports candidates
from the current snapshot (matching selector kind: test ids, resource ids, CSS
selectors, or refs) so retry with one of the listed stable handles instead of
guessing coordinates. With no selector at all the miss names `--label` first — the
visible string is the only handle a good many framework controls have.

**A flag a command does not read is an error**, and the message names the commands that
do take it. Applies to `status`, `app`, `ui
*`, `act *`, `mutate` and `debug`; `rule` / `replay` / `trace` / `serve` are not
flag-validated.

```bash
reticle act tap   --package <pkg> --test-id checkout.payButton
reticle act tap   --package <pkg> --css '#web-pay'
reticle act swipe --package <pkg> --from 540,1600 --to 540,400 --duration 300
reticle act drag  --package <pkg> --from x,y --to x,y
reticle act scroll-to --package <pkg> --test-id list.item40   # then tap it
reticle act tap   --package <pkg> --label "Delete item"       # framework rows/menu items
reticle act tap   --package <pkg> --label "Delete item" --settle  # popup still sliding in: full budget
reticle act tap   --package <pkg> --test-id row.a --no-settle     # skip the default re-resolve
reticle act type  --package <pkg> --test-id checkout.name --text "Ada"
reticle act type  --package <pkg> --text "你好 / Zażółć"   # non-ASCII OK
```

**Every `act` prints what it changed.** Under the `trace:` line comes the
before→after delta of the action's own trace — no extra capture, the snapshots
were taken for the trace anyway — in `trace log`'s vocabulary:

```
trace: wrote …/1785150708052-tap (3 change(s))
delta: 3 change(s), after-state read 250ms after the gesture (a slower transition is not in it yet)
  ~ r36 text "Cart: 3 items" → "Paid!" [testId=checkout.status role=text]
  + r102 [testId=checkout.receipt role=text]
  - r40 [testId=checkout.payButton role=button]
```

`+` appeared, `-` disappeared, `~` changed, ranked so the first lines matter most.
Read it before reaching for another `ui compact`. Three things it does NOT say:

- **That the screen settled.** It is the screen `afterDelayMs` after the gesture
  (250ms by default, `--trace-delay <ms>` to move it). A transition slower than that
  is simply not in it yet: `act wait --for …` / `--idle`, then look again.
- **Everything, when it is long.** Past 8 changes it prints `…N more (…)` and a
  `whole after-screen: reticle ui compact <after.snapshot.json>` line — run that for
  the full new screen. `! manifest kept X of Y` means the capture itself dropped some.
- **That an empty delta is a miss.** `(no observable change …)` is two findings — see
  the Rules below.

`--no-delta` drops the lines (the trace is still written); with recording off
(`RETICLE_NO_AUTO_TRACE=1`) there is no trace and so no delta. `--json` output is
unchanged — read `trace.json` or `trace log --json` there.

`window: UNFOCUSED` in a compact means another window — very likely another
process's, e.g. a permission prompt — holds input focus. Nothing in the tree is
tappable in that state, and the prompt itself is NOT in the tree (out of process, by
design). Deal with the prompt first; don't retry taps. On iOS the ACTION says it too
(`warning: … NOT active …`), so a tap into an inactive app is never an ordinary
success whose empty diff you would blame on the target.

**What `--css` supports:** type, `#id`, `.class` and their compounds, with descendant,
child (`>`) and pierce (`>>>`) combinators, plus `:nth-of-type(n)` /
`:nth-child(n)`; a full captured path still matches verbatim too. Anything else —
attribute selectors, every other pseudo-class, `*`, sibling combinators, selector
lists — is **refused by name** rather than answered as a miss, because "not
understood" and "no such element" lead to opposite next actions. A miss lists only
candidates that share part of the query, by their shortest handle.

`:nth-of-type(n)` is the family the captured paths are built out of, so a path can
be **shortened or re-aimed by hand** instead of pasted whole:

```bash
reticle ui node --live --package <pkg> --css 'div.row:nth-of-type(2) input'   # the 2nd row's input
reticle act type --package <pkg> --css 'div.row:nth-of-type(3) input' --text "…"
```

The index is the position the **page** reported, not a count of captured siblings:
the DOM walk drops `display:none` elements, so counting would answer
`:nth-of-type(3)` with the third *visible* sibling. Only a plain 1-based index is
implemented — `:nth-of-type(2n+1)` and keyword arguments are refused by name.

`--label` is for controls the framework builds without ids: `Spinner` dropdown rows
and `PopupMenu` items share one resource id, and a `UIAlertAction` can't take one at
all. It matches visible text / the a11y label (exact, then substring) in the topmost
window that has a match and **refuses an ambiguous match** rather than tapping the
first candidate.
Two matches that are NOT an ambiguity: a nested duplicate (a row container repeating
its child's text — the innermost wins, unless the outer one is a control and the
inner one only its caption: then the control wins, and the tap lands on its
centre), and several views stacked on the same rect (an iOS `UIPickerView` draws its magnifier bands as separate table views, so a row
near the selection exists 2-3× at one spot). The second reports
`source=label:coincident`, so you can see the match was layered. Prefer `--test-id`
whenever the app owns the control.

**A selector `tap` re-resolves its point before dispatching, by default.** Between
resolving a selector and synthesizing the touch the screen can move, and the touch
then lands on the neighbour while the command reports a plain success. Two triggers: the target is animating in, or an EARLIER command relayouted the
page (a `type` that raised the keyboard, a scroll). So every selector tap now
confirms the point repeats before dispatching and reports:

- `settled=1` — confirmed at rest; `settled=0` — still moving when the budget lapsed,
  so this tap may have been aimed at a point that had already changed;
- `rectMoved=<dx>,<dy>` — **only when the first read was stale**. The confirm fixed
  the tap, and this says the screen you reasoned about had already moved.

**A tap on a DOM node also asks the page where it landed.** Everything above is about
Reticle's own intent — resolved, confirmed, dispatched — so a page-to-device fold that
is wrong keeps all of it true while the touch goes elsewhere. The page is therefore
asked directly, and `landed=` appears **only when it disagrees**:

- `landed=the touch arrived in the page at (x,y) on rN ('<css>'), not on '<target>'` —
  the projected rect does not match what is rendered. Re-capture and compare the two
  rects; on iOS `act activate --css` needs no coordinate at all.
- `landed=the page received no pointer event for this tap …` — nothing in the page was
  touched: the coordinate went to a native view drawn over the web view, or to a place
  the page does not occupy. Screenshot it.

No `landed=` line is the normal case and means the touch reached the target (or an
element inside it, which is the same thing). The record is on the tree either way:
`domPointerHit` on the element that received it, `domPointerX/Y/AgeMs/Matched` on the
web view host.

`--settle` still exists and now means *this target IS animating*: it raises the
budget from 800ms to 2s (`--settle-timeout <ms>` overrides either). `--no-settle`
opts out and dispatches on the single read. A raw `--point` never confirms (nothing
to re-resolve; `--point --settle` is refused). Know the limit: it watches the resolved POSITION, so a view that animates in place with a
transform/alpha — an iOS `UIAlertController`, whose accessibility frame is final
immediately — reports `settled` at once while still not being hit-testable. There,
wait (or `--verify` and retry); no position signal can tell you.

**A coordinate tap says why it had to be one.** Every `--point` tap carries a
coverage verdict, printed as a `warning:` line, and both answers are actionable:

- `warning: no semantic selector covers (x,y) — <reason>: …` — the fallback was
  justified, and the reason names what is in the way (`iframe:cross-origin`,
  `dom:capped(N)`, `dom:unavailable`, `dom:unsupported-kernel`, `wheel`,
  `container-only`, `no-interactive-node`, `nothing-captured`). Treat it as the
  filed gap it is: coordinates are the remaining path *for that region only*.
- `warning: --point was not needed at (x,y): --test-id … resolves to rN …` — the
  quieter loss. Something at that point had a handle, so the coordinate threw away
  the re-resolution, the settle confirm and the stale-rect evidence a selector tap
  performs. Re-issue it with the named flag.

A selector tap prints no such line, so the warning always means "a coordinate was
used here".

`ui coverage` asks the same about the whole screen and lists each region no selector
reaches, with the reason. `container-only` means a screen-sized container covers the
point, which does not count; `inert` means nodes are there but none is interactive.

**Wheel columns (date, time, region pickers).** An unselected value is canvas paint,
not a node, so on Android neither `tap` nor `scroll-to` can reach it. When the compact
line carries `wheel:value="09" 10/24 …`, drive the column by name:

```bash
reticle act wheel --package <pkg> --test-id wheel.hour --to "17"
```

`wheel:selection-only` and `wheel:opaque` publish less and need another recipe:
`reticle skill show wheels`. On iOS a wheel's visible rows are nodes: `act tap --label`.

A recycling / lazy list binds only its visible window, so a far-down row has **no
node at all** — `tap` can never reach it and a "not found" there does not mean the
app lacks the element. Scrollable containers report their remaining travel
(`scroll:up,down` in `ui compact`), and `act scroll-to` drags one until the
selector resolves inside it, confirms the position stopped moving (`settled=1`),
and reports the point the next command can use. If the container runs out of
travel it fails loudly — that is the honest "nothing under that selector came into
view", not a claim about the app.

`--container`, `--direction` and `--max-swipes` steer it. To read **every** row, use
`reticle ui read-list --package <pkg>`: it scrolls the list and prints its lines with
the overlap between screens removed. Only its `COMPLETE` outcome means "exactly these
rows". Both in full: `reticle skill show long-lists`.

`act type` types **any** text. Give it a targeting selector (`--test-id`,
`--label`, `--css`, `--point`, …) and it taps that field first so the text lands in *that*
field; with no selector it types into whatever currently holds focus. Text is
**inserted at the cursor** (standard Android input) — it does not clear the
field, so clear first (or mutate the value) when you need replacement rather
than appending. ASCII goes through `adb input text` and works even on apps that
don't link/inject the agent. Non-ASCII (CJK, accented Latin, emoji — which
`adb input text` silently drops) is staged on the device clipboard by the
in-process agent and pasted, so it **requires a reachable runtime**.

**`type` checks its own work; read two fields of the result.**

- `focusLanded=`: `self` / `descendant` / `ancestor` are fine. On `none` / `elsewhere`
  the command fails instead of typing into nothing or into another field.
- `textLanded=`: `exact`, or `reformatted` (the app's own formatting), means all of it
  is there. `partial` / `none` is a loss, `changed` is yours to judge from `text=`, and
  `unreadable` is never a claim that it landed. `chars=N` only counts what was sent.

`--clear` empties the field first and refuses to type if that failed, `--submit`
presses the keyboard's action key, `--type-delay <ms>` paces a field that drops
characters. All values and the recovery rules: `reticle skill show keyboard`.

**A form's state is on the compact line, not in the screenshot:** ` checked` /
` unchecked`, ` placeholder:"…"` (the prompt) apart from the quoted value,
` name:"…"`, ` invalid:"…"`, ` collapsed` / ` expanded`. A `textField` with **no quoted
value is empty**; a missing `checked` marker means there is no checkbox. A field built
from plain `div`s may publish nothing at all: tap its visible caption with `--label`,
then verify the effect. Every marker and that recipe: `reticle skill show forms`.

**Every `act` reports a toast the action raised (Android).** An app rejecting a
submit usually says so with `Toast.makeText`, and on Android 11+ that toast is
drawn by the SYSTEM in a window of its own — it is in no tree, in no in-process
screenshot, takes no focus, and cannot be waited for. The result carries:

- `toast="…"` + `toastKind=text` — the message, from the system Toast Queue;
- `toastKind=custom-view` — a `Toast.setView` toast: the app drew it, so the queue
  record has no text and **the text is a node in the tree** (`ui compact` shows it);
- `toastDuration=short|long`, and `toastCount=` when an action raised more than one.

An in-app overlay (a view a "toast library" adds through `WindowManager`) is not a
`Toast` at all: it never enters the queue, is reported as no toast, and needs no
help — it is an ordinary node. A toast raised by ANOTHER process (the system's
"Screenshot saved") is filtered out rather than attributed to your app. The watch
costs ~25ms of `adb shell`; `--no-toast-probe` turns it off.

**On a real iOS device** gestures are carried inside the app under test, so they reach
that app only; pass `--serial <device-ECID>` or they go to a booted simulator. A system
alert, SpringBoard or Home goes through `reticle system …`
(`reticle skill show ios-system-channel`). `act activate` may answer
`outcome=unconfirmed`: neither success nor failure, so add `--verify` and read the
diff. Details: `reticle skill show ios-device-actions`.

Beyond a single gesture, in the order you usually need them:

- the effect lands late (network, navigation, animation), or the flow is several
  steps that must not run past a failure — `reticle skill show flows-and-waiting`
  (`act wait`, `act batch` with `"strict"` gates);
- typing, a field that will not focus, or the keyboard covering the target —
  `reticle skill show keyboard`;
- read back what a whole run did, without re-capturing — `reticle skill show action-traces`
  (`trace log`, the per-action evidence packages, replay).

Do not start `serve` for a simple one-off screen read;
`ui report`, `ui node --live`, and `act --verify` stay the cheaper default paths
— and actions record either way, so `reticle trace log` can reconstruct the run
afterwards without the daemon. When you do need it (a durable timeline, the
panel, network capture): `reticle skill show daemon-and-panel`, and
`reticle skill show network-rules` to make the app see a different network.

## Multi-region controls (one View, several tap targets)

Agreement rows, "highlight = link" text, and self-drawn controls pack several
targets into one node. List them, then tap a specific phrase/link by substring:

```bash
reticle ui regions reticle-report/snapshot.json
reticle act tap --package <pkg> --test-id agreement --region "Privacy"
reticle act tap --package <pkg> --test-id agreement --region "Terms"
```

`ui regions` reports `span` / `colorSpan` / `textMarker` regions (with rects and
link color) and flags `suspectedMultiRegion` self-drawn controls that are still
targetable by substring via the char grid. A `colorSpan` is a *candidate* link
(colored text) — weigh it, don't assert it.

Links that live inside ONE declarative text node work the same way on both
platforms: a Compose `Text` with `LinkAnnotation`s (Android) and a SwiftUI
markdown `Text` (iOS) each capture as a single node, and their links come back as
`span` sub-regions with a char grid — so `--region "Privacy"` is the way in, not
a separate selector. On iOS that geometry is **reconstructed** from the element's
accessibility attributed label (fonts + link runs), so treat the rects as
accurate-enough-to-tap rather than exact.

Region matching is plain substring matching and is **script-agnostic** — pass
whatever text appears on screen, in any language (e.g. `--region "Política"`).
The `textMarker` channel splits self-drawn rows on paired bracket delimiters
across scripts (the markdown `[text](url)` form, plus quote/title brackets like
`«…»` and `《…》`).

## Logs and live UI patching

```bash
reticle debug logs --package <pkg>               # app-authored runtime logs
reticle mutate --package <pkg> --test-id <id> --property text       --value "New label"
reticle mutate --package <pkg> --test-id <id> --property textColor  --value "#FFE53935"
reticle mutate --package <pkg> --test-id <id> --property textSize   --value "72"
reticle mutate --package <pkg> --test-id <id> --property backgroundColor --value "#FF0000"
```

Mutations are allowlisted (`text`, `textColor`, `textSize`, `backgroundColor`,
`alpha`, `visibility`, `enabled`), run in-process, and are NOT persisted — a
rebind or restart reverts them. Compose nodes are intentionally immutable here;
drive declarative UI through the app's own state.

## Honest boundaries (what no retry will fix)

Some things are structurally out of reach for an in-process observer. Reticle
reports each one instead of returning a plausible-looking nothing, so read the
marker rather than concluding the screen is empty. **If you see one of these, stop
and switch tactics — retrying, waiting, or re-capturing will not change it.**

| You see | It means | Do this |
| --- | --- | --- |
| `window: UNFOCUSED …` | Another process's window (permission prompt, biometric sheet, share sheet, Custom Tab) has input focus. It is in NO node of the tree and NOT in the agent's screenshot | Deal with that window first; don't tap into the void. On a **real iOS device** that window is readable and drivable through the system channel (`system overlay` / `system tap`) — nowhere else |
| `dom:capped(N)` | This web view's DOM walk stopped at the traversal's own node cap after N nodes. Unlike the projection cap, the rest were never captured — no `ui tree` or `ui node --ref` can reach them | Narrow the page, or scroll and re-capture |
| `dom:unavailable` | The DOM could not be read *at this moment* (a JS modal blocking the page thread, JS off, budget) | Dismiss the modal / re-capture — this one CAN clear |
| `dom:unsupported-kernel` | A third-party WebView kernel (X5/UC). There is no DOM for it at any level | Target it as a plain view (`--test-id` / `--point`); `--css` will never match |
| `iframe:cross-origin` | This frame's document is another origin's; browser policy withholds it from the page itself | Coordinates inside the frame's rect are the only path in. `--css` into it never resolves — **unless** the line also shows no `iframe:probe-*`, on iOS, where such a frame is read in its own context and its content IS addressable by chained selector |
| `iframe:probe-unavailable` (Android) | The per-frame read needs androidx.webkit in the app (and provider support for it); this app has neither | Coordinates inside the frame's rect. An app that adds `androidx.webkit` gets the frame's contents as ordinary nodes |
| `iframe:probe-needs-reload` | The frame COULD be read in its own context, but the probe that makes that possible only reaches documents loaded after it was installed — and this frame predates it | Drive the app so the frame navigates (its own reload/next step), then re-capture. Reticle will not reload the page for you: that is the app's state, not the observer's |
| `iframe:probe-budget` / `-depth-budget` / `-failed` / `-no-handle` | The per-frame read did not happen: this capture's allowance (6 frames, 4 deep) was spent, the handle went stale, or the frame has no addressable identity | Re-capture on a screen with fewer frames, or fall back to coordinates inside the frame's rect |
| `iframe:sandboxed` | The page's own `sandbox` attribute has no `allow-same-origin`, so the frame is sealed even though it may be same-site | Same as above for driving it. This one is the PAGE's choice, so it is also the one a code change can lift |
| `iframe:not-loaded` | A `src` is still pending; the frame is answering with its placeholder document | **The one frame marker where retrying is right** — `act wait` / re-capture |
| `geometry:approx` | A frame in this element's chain is rotated or skewed, so the rect is the axis-aligned hull of the real box | The centre may be outside the element; prefer `act activate` (in-page dispatch, geometry-free) over a coordinate tap |
| `pixels:unavailable` | These pixels are missing from the in-process screenshot (Android `SurfaceView`, iOS keyboard window) | Use a device-level capture if you need the picture |
| `screencap:blank` | A `FLAG_SECURE` window blanks device-level captures | Use the in-process capture (`--package`, agent up) |
| `occluded-by:<ref>` / `occluded-by:keyboard` | Something is on top of your target's tap point — a higher window, the keyboard, **or a later-drawn sibling in the same window** (a second screen pushed over a still-alive one, or an **in-page dialog**: a framework sheet's backdrop is a painted out-of-flow DOM layer with no window of its own, and it eats the click across the whole screen) | Dismiss it (`act hide-keyboard`, or the page's own cancel) or target the thing on top |
| `scroll:up,down` on a container + selector miss | The row may simply not be bound yet | `act scroll-to`, then tap |
| `act wait` → `UNKNOWABLE` | The predicate did not hold, and the screen was in a state where it could not have been seen. **Not** a negative | Read `reasons:` and switch tactics — never conclude the app lacks the thing |

Also structural, with no marker because there is nothing to mark: a **closed**
shadow root (the host element is captured, its contents are not — open roots ARE
pierced), **text baked into a bitmap** (no OCR — that would be a guess dressed as
an observation; a Lottie is the exception, its text layers are recovered), and a
**pure-Canvas control** that exposes no accessibility surface at all (only its rect
and coordinates exist). `docs/architecture.md` has the full table with what pins
each one.

## Rules

- Verify with evidence: check the changed node/state after an action — don't
  claim success from the tap alone. Prefer the cheap paths: the `delta:` lines
  every `act` already prints, `act … --verify` to watch one node's fields, `reticle trace log` to read
  back what a whole run did, or `ui node --live` to read one node. Fall back to a
  full re-`ui report` only when you need the whole tree.
- A dispatched action is not a landed one — but an empty diff is **two** findings
  wearing one face, so never report it as a miss on its own; read it as described
  under **`trace log`** in `reticle skill show action-traces`.
- If the runtime is unreachable (app not linked / not injected), report that
  honestly; never fabricate a tree or coordinates. For a debuggable app without
  the AAR, try `reticle app inject --package <pkg>` before giving up.
- Authorized testing only: injecting into — or, on iOS, re-signing — an app you
  don't own requires explicit authorization from its owner. Default to the
  bundled `sample-app` / `sample-app-ios` for demos.

## When Reticle gets in your way

Reticle's developers want to hear where it fell short: a command that failed or
returned something wrong, a screen it read badly, a step it could not do, a
refusal that blocked something harmless, a flag or command you missed, an error
that did not say what to do next.

- After the task (also when you give up), tell the person in a sentence or two
  and suggest reporting it. Offer them the text: the command you ran, the line
  or error it returned, what you expected, plus `reticle version` and the
  platform (Android / iOS, emulator / simulator / real device, OS version).
- A marker for a documented boundary (**Honest boundaries** above,
  `UNKNOWABLE`) is Reticle working as designed — report it only if the marker
  was missing, wrong, or did not tell you what to do instead. Bugs in the app
  under test do not belong there either.
- Issues are public. Leave out everything identifying: what was on the screen
  (names, messages, amounts, accounts), screenshots, device serials / UDIDs /
  ECIDs, app names, package or bundle ids, hostnames. Write "a login screen of a
  hybrid app", not what was typed into it.
- Never file it yourself without the person's yes. If they agree and `gh` is
  available, show them the exact text first, then
  `gh issue create --repo KQAR/Reticle`.

For architecture, the Compose-semantics boundary, and the region/char-grid
design, see `docs/architecture.md` and `AGENTS.md` in the Reticle repository
(https://github.com/KQAR/Reticle).
