# Forms: state markers and framework-built fields

Read this when a form line carries a marker you do not know, or when a dropdown or
field built by a component library has no handle. Back to [SKILL.md](../SKILL.md).

**A form's own state is on the line, not in the screenshot.** `ui compact` renders
four things a form screen otherwise made you look at pixels for:

- ` checked` / ` unchecked` / ` checked:mixed` — a checkable control's state. A node
  that is **not** checkable prints nothing here, and that silence is the third
  answer: "there is no checkbox" and "there is a checkbox and it is unticked" lead
  to opposite next actions. Sources are readings, not guesses — an Android
  `Checkable` view, Compose's `ToggleableState`/`Selected`, a DOM
  `input[type=checkbox|radio]`, or `aria-checked`/`aria-pressed` on a control a
  framework built out of divs;
- ` placeholder:"…"` — what an input is *asking* for, kept apart from the quoted
  label, which is what it *holds*. The two used to be folded together, so an empty
  field and a filled one printed identically. Read from a DOM `placeholder`, an
  Android `EditText.hint`, or a `UITextField.placeholder` — the same marker for all
  three, since the question ("value, or prompt?") is the same. It is also a
  `--label` handle, which for an empty field is often the only one;
- ` name:"…"` — the control's **accessible name**, kept out of the quoted slot on a
  `textField` for the same reason: on a text field the quoted slot means *what it
  holds*, so a field whose name comes from a sibling `<label>` used to print
  `textField "Given name"` whether it was empty or someone had typed `Given name` into it. An
  empty input now reads `textField [rect] tappable name:"Given name"` — **the absence of a
  quoted value is the reading "empty"**. On a control whose text really is its value
  (a component-library select is a `<button>` displaying the chosen option) the value
  stays quoted and `name:` says which field it belongs to;
- ` invalid` / ` invalid:"…"` — the field declares itself invalid
  (`aria-invalid`), with the message its `aria-describedby` names. Without it a
  validation error is a sibling node belonging to nothing;
- an `<input>`'s **type is its role**: `checkbox`, `radio`, `slider`, `button` for
  `submit`/`button`/`reset`/`image`. Only a genuine text input reads `textField`;
- ` collapsed` / ` expanded` + ` popup:<kind>` — a control that opens something.
  **This is how a dropdown built out of divs is driven.** Such a control has no
  `<select>`, often no id and no tabindex, and its options do not exist in the DOM
  until it is opened — so before the first tap there is nothing to diff against and
  ` expanded` is the only evidence a tap did anything. `popup:listbox` is also the
  cue that an empty subtree under it is EXPECTED rather than a capture failure. A
  node declaring no disclosure state prints nothing here, which is again the third
  answer.

A click handler bound in JS cannot be read from a page (`getEventListeners` is a
devtools API), so `tappable` on a framework-built control comes from what the page
publishes: a widget `role` (`combobox`, `option`, `treeitem`, …), `aria-haspopup`,
`aria-expanded`, `tabindex`, `onclick` — and, when none of those are declared,
`cursor: pointer`. That last one is the page telling a human "this is clickable"
and is the weakest of them; it is recorded as `custom.domCursor` so you can see
when tappability rested on it. It is applied only at the node where the pointer
**starts**: `cursor` is inherited, so a pointer on a wrapper computes as pointer on
every descendant, and marking all of them would turn one control into four.

**A field with nothing published is driven by its CAPTION.** A component library
builds a select out of `div`s: the handler is bound in JS, so the row has no
`role`, no `tabindex`, no `aria-*` and often not even `cursor: pointer` — nothing
in the tree calls it a control, and its options do not exist in the DOM until it is
opened. Measured on a real form, five such rows read as plain `div`/`label`, `ui
coverage` called the whole area `container-only`, and driving one took four
commands (read the caption's y, tap a coordinate, re-read for the options, tap
one). Don't reach for coordinates there — `act tap --label "<the caption>"` lands
inside the row and the app's own handler does the rest, and the options that appear
are tappable the same way:

```bash
reticle act tap --package <pkg> --label "Education level"   # opens the sheet
reticle act tap --package <pkg> --label "University"        # picks the option
```

Such a tap prints `note: the resolved node (rN, div) publishes no control of its
own …`. It is not a warning about the touch — this is how these rows work — it says
the tree never vouched for the target, so **verify the effect** (the row shows the
chosen value, or `--verify`) rather than reading `settled=1` as success.

`--label` resolves a **caption and the control it names** to the control. One
string legitimately belongs to two nodes in different subtrees (`aria-labelledby`,
`<label for>`) and only one of them does anything when tapped, so the single
*actionable* match wins. Two actionable matches is still a refusal.

A DOM input also carries `custom.domName` (its `name` attribute) and
`custom.domPlaceholder`, and its accessible name resolves through `aria-label` →
`aria-labelledby` → `title`/`alt`. On a form built from framework components — no
`id`, no `data-testid`, no value — those are the only handles that tell several
identical fields apart.
