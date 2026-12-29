# Wheel pickers

Read this when a compact line carries a `wheel:` marker and `act wheel --to` is not
enough: what each marker means, and how to move a wheel that publishes nothing. Back to [SKILL.md](../SKILL.md).

**Wheel columns.** A wheel paints its candidate values onto its own canvas, so
"1995" exists as pixels and nowhere else: there is no node to tap, and `scroll-to`
can never converge because no selector for an unselected value will ever resolve.
The marker on the compact line is the cue to switch tactics — without it three
rectangles read as decorative empty views. Three shapes, in order of how much the
widget tells you:

```
wheel:value="09" 10/24 pitch=157px~ items   # an android.widget.NumberPicker
wheel:selection-only                        # a wheel whose current value is a node, and nothing else
wheel:opaque                                # a self-drawn wheel: nothing inside it is readable
```

The first form is the widget's own public state: the current **value** (its label,
not its index), its position in the range, and `pitch` — the pixel distance one
value travels, which is what a swipe has to be a multiple of. A trailing `~` means
the pitch is `height / 3` (the platform default) rather than a reading, so a swipe
built on it can be off by a row. `items` means the full label set is on the node:
read it with `ui node --test-id <wheel>` (`wheelItems`, plus `wheelItemsTruncated`
when the list is longer than the capture's cap) — it is not on the compact line
because a year wheel has 120 of them.

The first form is **not** limited to platform widgets. The third-party families most
date/region pickers are built on (`WheelView`, `LoopView`, `PickerView`) publish
nothing to the tree and still publish their position, count and item text through
public accessors on their own class, so they read as the first form too — with
`wheelSource` on the node naming the accessors that answered, because a name-matched
reading is one you should be able to audit. `wheel:opaque` therefore means what it
says: this column answered none of them. Absent is absent, never estimated.

**Moving a wheel that publishes its state: `act wheel`.** When the marker carries a
value, the column can be driven by name and the tool converges on the wheel's own
reading — no pixel calibration, no screenshot round-trip:

```bash
reticle act wheel --package <pkg> --test-id wheel.hour --to "17"      # by label
reticle act wheel --package <pkg> --test-id wheel.hour --to-index 17  # by position
```

It aims each swipe at the rows still between here and the target (that is what
`pitch` is for), re-reads the value, and repeats; the result says where it landed
and how many swipes it took (`from=09 value=17 index=17 swipes=2 rowsPerSwipe=7`).
An estimated pitch (`~`) costs an extra iteration, never a wrong answer, and the
result flags it. It refuses rather than pretending: a `wheel:opaque` column has no
reading to converge on (only a column that publishes nothing at all is one), a value
the wheel does not offer is named as such, and a
wheel that stops moving is reported **where it stopped** — "it is at its end" and
"the tool gave up" are different facts. Android only for now: on iOS a wheel's
visible rows are real nodes, so `act tap --label "<value>"` selects one directly (the
command says so if you try it there).

For a wheel that publishes nothing, the recipe is unchanged (the read side does not
make an unselected value tappable):

1. `swipe` along the column's centre, endpoints derived from its frame — not a
   hardcoded distance, which is device- and widget-specific;
2. take the **app's own committed state** as the verdict (`ui compact` on the
   status/summary the app renders, or `debug logs`), never the wheel's own node;
3. repeat until it reads what you want. Do **not** `act type` into a wheel — on
   Android that succeeds and lies (the `EditText` shows the typed text while the
   widget's value stays put until it validates on focus change).

iOS is the asymmetric twin: `UIPickerView` builds a real subview per visible row,
so its neighbours ARE nodes and a `--label` tap on one selects it.
