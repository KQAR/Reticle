# The system keyboard (IME)

Read this when typing is involved, a field will not focus, or something on screen
is hidden behind the keyboard. Back to [SKILL.md](../SKILL.md).

The keyboard is **another process's window**: it never appears in the node
tree, and nodes it covers still read as `tappable`. Reticle surfaces it in
three places so you never tap into the keys by accident:

- Every snapshot carries `screen.keyboard` (`visible` + screen-coordinate
  `frame`), and `ui compact` leads with a `keyboard: visible … (dismiss with
  \`act hide-keyboard\`)` header when it's up.
- Compact items whose tap point is covered are marked `occluded-by:keyboard`
  — the same marker used when a dialog/popup window covers a background item
  (`occluded-by:<windowRef>`). Never tap an occluded item; dismiss the
  occluder first (hide the keyboard, or act inside the top window).
- `act type` results include `keyboardVisible=true/false` when the runtime is
  reachable — typing almost always leaves the keyboard up over the bottom of
  the screen (submit buttons live there).

```bash
reticle act type --package <pkg> --test-id login.code --text "123456"
# … keyboardVisible=true
reticle act hide-keyboard --package <pkg>   # in-app IMM dismiss; reports wasVisible + settled state
reticle act tap  --package <pkg> --test-id login.submit
```

`act hide-keyboard` uses the in-process InputMethodManager (deterministic;
answers with the settled post-hide state). If the agent is unreachable it falls
back to `KEYCODE_ESCAPE`, which — unlike a BACK key — does not navigate back
when the keyboard is already gone.

All of this works identically on iOS (`--target ios`): the agent tracks the
keyboard notification stream and dismisses via `resignFirstResponder`, so
`act hide-keyboard` needs no HID surface and works on real devices too — as
does `act type`, which on a device (or any simulator whose HID surface is
missing) types from inside the app and reports `via=agent insertText`.
Simulator caveat: with "Connect Hardware Keyboard" enabled (Simulator.app
I/O > Keyboard), iOS never shows the software keyboard at all — disable it
and reboot the sim device if `keyboardVisible` stays false after typing.

## What `act type` checks

**`type` verifies FOCUS, not just dispatch (Android).** After tapping the target
field it reads the tree back and reports `focusLanded=`:

- `self` / `descendant` — the field, or an input inside it, took focus. Normal;
- `ancestor` — the platform focus is on a host view (an `AndroidComposeView` with a
  Compose `TextField` focused). As precise as that platform allows, and treated as
  landed. A WebView no longer lands here: the DOM walk reads
  `document.activeElement`, so the focused input is marked `focused` in the tree and
  a DOM field reports `self`/`descendant` like any other;
- `unknown` — no focus reading was available (runtime unreachable, older agent).
  Reported, never enforced;
- `none` / `elsewhere` — **the command fails instead of typing.** The text would go
  nowhere, or into a different field, while reporting `chars=N`.

The shape this exists for: a form row where the outer container carries the unique
test id and the real `EditText` inside it reuses one generic id. The container is
then the only handle a selector can name, and a tap on it focuses nothing —
`keyboardVisible` cannot stand in for the check either, since some IMEs render no
window and it reads 0 in the working case too. When the container holds **exactly
one** focusable input, `type` re-aims at it once and reports `retargetedTo=<ref>`;
with two it refuses rather than guessing which field you meant. `ui compact` marks
the focused node ` focused`, and `ui node` carries `isFocusable` per node.

**`type` also reads the TEXT back (Android, and the iOS simulator).** `chars=N` counts what was *sent*.
A field that reformats its value on every change (and re-renders something bound
to it) can lose characters out of the `adb input text` burst: measured,
`--text "10000"` reported `chars=5` into a field that ended up holding `100`,
while the field beside it took all five. So the result also carries `textLanded=`
and the field's actual `text=`:

- `exact` — the typed text is in the field, verbatim;
- `reformatted` — everything you sent is there plus the app's own formatting
  (`10000` → `10,000`). Not a loss;
- `partial` — a proper prefix landed; `landedChars=N` says how much;
- `none` — the field did not change at all. When the field itself explains that,
  the reason comes with it: `textLandedReason=at-maxLength(11)` means the field was
  already full, so nothing could land and a retry cannot change it (clear it first,
  or `type --clear`);
- `changed` — the text changed into something not derivable from what was sent
  (uppercasing, masking, a `maxLength` rewrite). The app transforming its own
  input is not a defect and Reticle does not call it one — read `text=` and judge;
- `unreadable` — no read-back was possible; `textReadback=unavailable:<reason>`
  names why (no text channel on the field, runtime unreachable, field gone).
  **Never** a claim that it landed.

On the **iOS simulator** the HID keystrokes go through the simulator's keyboard, so
an IME or autocorrect can rewrite them (Pinyin: `abc123 xyz` → `安倍吃3 x y z`).
Anything but `exact` there is rewritten in-process and reported as
`via=hid → agent insertText` with `hidLanded=<what HID left>`; `textLanded=` is
then the in-process result.

**Web forms read back like any other field.** They used to be the one place this
whole check did not apply: every DOM input answered
`unavailable:dom-input-value-not-separable-from-placeholder`, so no `type` into a
web form could be verified and the partial/none recovery — which only fires on a
classified loss — could never fire there at all. Both are gone now that a DOM
input's value and its placeholder are separate fields. Two consequences worth
knowing: an empty input reads as **empty**, not as unreadable (the agents omit a
blank value, so there is no `text` at all), and a DOM node that is not an input
says `unavailable:dom-node-is-not-a-text-input` rather than the generic
"no text field" — and when a selector resolves a WRAPPER rather than the input
inside it, the read-back follows the input (the focused one when several are
under there) instead of reporting the wrapper unreadable. If it still cannot
read, the message names the node it looked at AND where the caret is, because
those are two different nodes. The read-back also re-reads a DOM field up to three times: the
characters go in through the IME and the page's own handlers run afterwards, so
the first read can legitimately still show the old value.

On `partial` / `none` — and only when the field was empty to begin with — `type`
clears it and re-sends the text over the clipboard, which the app sees as one
change rather than a run of keystrokes, then re-reads. It says so in `recovery=`;
it never retries silently, and it never retries a `changed` (that would be
fighting the app). `--type-delay <ms>` sends one character at a time with that
gap if you would rather avoid the burst than recover from it.

`type --clear` empties the field first — one Delete per character it actually
holds — and reports what that did: `cleared=already-empty`, `cleared=emptied(6ch)`,
or a refusal. It **refuses to type** when the clear did not take (a field longer
than 64 characters, an unreadable field, one whose content survives the deletes),
because typing then appends to what is still there while the result reads like a
clean write. Without `--clear`, `type` inserts at the caret: on a field that
already holds a value that is an append, and on one already at its `maxLength` it
is a no-op the read-back reports as `textLanded=none`.

## `--submit`

Add `--submit` to press the keyboard's action key after the text lands —
Android performs the focused field's IME editor action in-process (Done / Next
/ Go / Search / Send; the exact hook React Native's `onSubmitEditing` listens
for), falling back to `KEYCODE_ENTER` when the agent is unreachable; iOS sends
a HID Return on the simulator. On a real iOS device there is no HID at all:
`type` inserts the characters through the app itself (`UIKeyInput.insertText`,
so the field's delegate, `.editingChanged` and SwiftUI bindings all fire) and
`--submit` fires the return key's action in-process. That reaches a UIKit
field's `textFieldShouldReturn`; a SwiftUI `.onSubmit` is a measured miss and
the result says so — activate the screen's submit button instead. For OTP/login
flows this replaces the `type` → `hide-keyboard` → `tap submit` three-step with
one command.
