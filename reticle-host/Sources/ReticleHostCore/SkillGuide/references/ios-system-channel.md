# The system channel — another process's UI, on a real iOS device

`ui` and `act` read and drive the app **from inside it**, so everything outside its
own windows is structurally invisible to them: a permission alert, the keyboard's
own window, SpringBoard, Home. `reticle system …` is the second channel, and the
only one that reaches those. It has two backends:

- **host** (default) — driven from this Mac over a CoreDevice tunnel by
  `reticle-device`, which ships beside the CLI. Touch, swipe and the hardware buttons go through a HID
  connection backboardd routes into any process, and reads come from the device's
  own cross-process accessibility tree. **Nothing is installed on the device**: no
  runner, no signing team, no resident process.
- **runner** (`--via runner`) — a resident out-of-process XCUITest runner
  (`reticle-runner-ios`). Use it when the host channel is unavailable, or when you
  need an XCUITest property the device tree does not carry.

**Real iOS devices only**, and `--target ios` is required (`the system channel is
iOS-only; pass --target ios`). There is no Android analogue and none is needed —
on Android that layer is reached with `adb`.

Keep the two apart when reporting. A system read answers about a *different*
process on a *thinner* channel; its results are `SystemObservation` / `SystemNode`,
never the app's `Node`, and every read leads with `channel=…  process=…` for
exactly that reason. Never merge a system tree into an app tree, and never quote a
system node as evidence about the app under test.

## Setup

Host channel: none. The device has to be attached over **USB**, unlocked, trusted
and in **developer mode** with the developer disk image mounted (attaching it to
Xcode once does that). Check it with:

```bash
reticle --target ios system status --serial <udid>   # ready / unavailable missing=[…]
```

The first host command starts a resident session for the device (tunnel, display
stream, HID connections and an accessibility subscription kept open), so the HID part
of a later tap is ~50 ms and a tree read is ~0.05–0.7 s, walked element by element.
The second read of a new session waits ~2 s for the device to settle, and a read the
walk cannot finish falls back to the old ~2 s read: the first line says which one
answered (`read=walk` / `read=fresh (walk failed: …)`). An element of another process
(a home-screen widget) has no frame and lists `frame` as unreadable. The session
ends after 2 minutes idle, on any error (the next command starts a new one), or on
`system stop`. A from-source CLI needs `cargo` to build
`reticle-device`; without it, use `--via runner`.

Runner channel (`--via runner`), once per device:

```bash
reticle --target ios system prepare --serial <udid> --team <signing-team-id>
reticle --target ios system status  --serial <udid> --via runner   # notInstalled / installed / connected
```

`prepare` builds, signs and installs the runner on that device. It needs the
**Reticle repo checkout** (the runner is an xcodegen project — generate it with
`xcodegen generate` inside `reticle-runner-ios/` if `ReticleRunner.xcodeproj` is
missing), Xcode, and a signing team that exists on this machine — a missing
`--team` is answered with the usable ones. Point elsewhere with
`RETICLE_RUNNER_PROJECT=<path to ReticleRunner.xcodeproj>`. It runs once per
device, not per session: after it, any `system` command starts the runner itself.

The device must be **unlocked**, and *Settings → Developer → Enable UI Automation*
must be on. Starting the runner takes the foreground; when a command started it,
the read says so with `warning:runner-started-mid-command`, so an interference you
would otherwise attribute to the app is stated instead of guessed at.

```bash
reticle --target ios system stop --serial <udid>   # release the device
```

A runner built before it opted out of XCTest's diagnostic screen recording left
one video per session on the phone (gigabytes of "System Data", untouched by a
reboot). `reticle --target ios doctor` measures it on each reachable device (`--json`:
`xctestAttachments`) and, above 1 GB, prints the `devicectl` command that clears it.

## Reading

```bash
reticle --target ios system overlay                    # what is covering the app right now
reticle --target ios system tree                       # the topmost overlay (default)
reticle --target ios system tree home                   # SpringBoard
reticle --target ios system tree com.example.other      # a named app
reticle --target ios system screenshot --out shot.png   # display-level PNG
```

`overlay` has a positive empty answer — `overlay: none — nothing is covering the
app right now` — so "clear" and "the read failed" are never the same output.

`system screenshot` is the **display-level** picture (`framing=display-level`): it
includes the status bar, another process's sheet and the keyboard's own window,
all of which the in-process `ui screenshot` on a device structurally cannot show.

**What this channel cannot see** is printed once per read
(`unreadable by this channel: …`): view class name, Compose semantics, WebView DOM,
computed style, interaction regions, `checked`/`expanded`/`isFocusable`, and
visibility. A property missing here means *this channel cannot see it*, never that
the app lacks it — read those through `ui` / `act` on the app's own tree.

**The host channel reads only what is on screen.** With a system modal up, the
device reports SpringBoard holding the modal's texts and buttons and nothing else,
so `overlay` means "SpringBoard is in front and is not the home screen". `tree home`
and `tree <bundle-id>` answer only when that process is in front; otherwise they
are refused with what IS in front. It has no hit test, so `isHittable` is listed
as unreadable, and home-screen icons read as `unrecognized:44`.

**Runner reads are expensive**: every attribute is a cross-process query (a WebView tree
took 126s, measured). Reads are bounded by node count and depth, default to the
topmost overlay only, and declare truncation (`truncated: returned=… limit=…
reason=…`). Ask for a bigger target by name, and expect a Home-screen read to be
slow.

## Driving

```bash
reticle --target ios system tap --label "Allow"      # a labelled control on the system layer
reticle --target ios system tap --point 120,480      # absolute screen coordinate
reticle --target ios system home                     # backgrounds the app under test
reticle --target ios system activate --package <bundle-id>   # foreground it again, no restart
reticle --target ios system swipe --from 380,500 --to 60,500 # one finger; --duration ms (300)
reticle --target ios system drag --from <x,y> --to <x,y>     # press and hold first: --hold ms (500), --duration ms (1000)
reticle --target ios system button volume-up         # home|lock|volume-up|volume-down|play-pause
```

`swipe`, `drag` and `button` are host-channel only (`--via runner` is refused).
What a swipe reaches, measured on iOS 27.0.1: it pages the home screen, scrolls a
list inside an app, and pulls down Notification Center from the top edge left of
the notch or Control Center from right of it (`system home` puts either away).
A swipe up from the bottom edge does NOT go Home or open the app switcher (it
lands in the app as a scroll); use `system home`.
`drag` is a swipe that holds still first; that hold is what makes iOS read a
press: on a home-screen icon it opens the icon's menu, where the same path with no
hold is a tap that launches the app. A long drag of an icon puts the home screen in
edit mode and moves the icon, and one that ends on another icon makes a folder, so
drag icons only when that is the point. A point off the screen is refused before
anything moves.

`button` reports `changed=unchecked`: a button's effect is often in no tree (the
volume HUD is, as `value=NN%`, but only while it shows). `lock` locks; a second
`lock` wakes it to the lock screen, and a swipe up from the bottom edge unlocks a
phone **with no passcode only**. One with a passcode stays locked and nothing here
can type it, so do not lock a phone you were not told is passcode-less. `play-pause`
is delivered (the now-playing module took the Music app), but whether it toggles
playback was not observed. Siri's button is not offered: on the measured phone Siri
was off, so its effect could not be seen.

An action reports `dispatched` and `changed` **separately**, so "delivered but
nothing moved" is a stateable outcome rather than a success. On the host channel
`changed` compares two accessibility reads — the app in front, every label and every
value — never pixels: a flipped switch reads `changed=yes`, but something drawn
with no accessibility element reads `changed=no` even when it moved; check that
one with `system screenshot`. A refusal lists what
*is* on the system layer instead of failing blank.

`system home` really does background the app under test — its loopback socket goes
with it, so bring it back with `system activate --package <bundle-id>` (which does
not restart it, unlike `app launch`) before the next `ui` / `act` command.

### Typing into an app without the agent (host only)

```bash
reticle --target ios system tap --point <x,y>        # focus the field first
reticle --target ios system type --text "hello 你好"  # paste into the focused field
```

`system type` puts the text on the device pasteboard, presses Cmd+V, answers the
paste prompt iOS raises (`Allow Paste` / `允许粘贴`), and reads the field back:
`textLanded=` uses `act type`'s words (`exact`, `reformatted`, `changed`, `none`, …)
with `before=`/`after=`, or `unreadable:<why>` (a secure field, several fields
changing). The user's pasteboard is saved first and put back
(`pasteboard=restored`); plain text and one image can be restored, anything else is
listed in `pasteboardLost=[…]` and the pasteboard is left `cleared`. A first tap on
a freshly raised prompt is sometimes not acted on, so a prompt still up a second
later is tapped again (at most 3 taps, `promptTaps=N` when more than one), and the
field is read back only once the prompt is gone and the app is in front again. A
prompt that never goes is reported `prompt=still-up:…` with `stopped=` and no
read-back; an app that does not come back reads `textLanded=unreadable:app-changed`
with `stopped=`. Any OTHER modal stops it with that modal's controls. Use it only for an app that does not link the
agent; with the agent, `act type` inserts in-process with no prompt. Measured: ~9 s
per call (three tree reads and a prompt).

## When NOT to use it

For anything inside the app under test. The in-app channel sees far more and costs
far less, and on a real device it can already tap, swipe, drag, `scroll-to` and
type in-process. Reach for `system` only when the target is not the app's own UI —
or when the honest answer would otherwise be `window: UNFOCUSED`.
