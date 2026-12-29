# Acting on a real iOS device

Read this when `--target ios` drives a physical device: what in-process gestures reach,
and how to read `act activate`. Back to [SKILL.md](../SKILL.md).

**On a real iOS device every gesture works, but not on other apps.** `act tap`
(selector, `--region`, `--point`), `act swipe`, `act drag`, `act scroll-to` and
`act type` are all carried inside the app under test — a real synthesized touch, so
gesture recognizers and scroll views behave normally and `scroll-to` can realize a
lazy row. `via=agent uikit` in the result is how you know which surface carried it.
What a device cannot do **in-process** is touch UI the app does not own: a system
alert, the keyboard's own window, SpringBoard, Home. Those are refused by name (`no
window of this process contains that point`), never reported as dispatched — and
that refusal now has a path beside it rather than being a dead end: the
out-of-process **system channel** (`reticle system overlay|tree|tap|swipe|drag|
home|button|activate|screenshot`) reads and drives exactly that layer, from the Mac over a CoreDevice
tunnel (or a separate XCUITest runner with `--via runner`).
It is a different channel with a different reach — one accessibility layer, no view
class, no DOM, no regions — so its results are never the app's own tree. Setup and
its limits: `reticle skill show ios-system-channel`. An input gesture on a device must
also name it: pass `--serial <device-ECID>`, or the host resolves its target to a
booted simulator instead.

**On a real iOS device, `act activate`'s answer is three-state.** `outcome=activated`
means the target acknowledged it. `outcome=refused` (an error) means nothing was
dispatched — an unmatched selector, or a text-range region, which has no in-process
surface. `outcome=unconfirmed` means it WAS dispatched and the target answered
`false` — which UIKit also does for activations it performed, measured: a
`UITextView` opens its `.link` run and still answers false. So `unconfirmed` is not
a failure and not a success: add `--verify '<selector>'` (or `--trace-output`) to the
same command and read the diff — that is the only thing that settles it. What is
genuinely unreachable in-process is a view that handles raw touches (a
`UIGestureRecognizer`, `touchesBegan/Ended` with its own hit-testing), which is what
most self-drawn agreement rows and `a11yVirtual` sub-elements turn out to be; web
text is unaffected, since `act activate --css` dispatches inside the page.
