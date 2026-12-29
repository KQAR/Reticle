# Long lists: `scroll-to` and `read-list`

Read this when `act scroll-to` failed or picked the wrong scroller, or when every row
of a list is needed. Back to [SKILL.md](../SKILL.md).

Three flags steer `act scroll-to`, and its two failures mean different things:

```bash
reticle act scroll-to --package <pkg> --test-id list.item40 \
  --container list.orders --direction down --max-swipes 20
```

`--container <test-id|resource-id|ref>` picks **which** scroller to drag — needed
whenever the screen stacks more than one (a page that scrolls behind an inner
list), since the default picks the top-most window's own scrollable. `--direction
down|up|left|right` overrides the auto-pick; without it the direction is chosen
once from the container's remaining travel and then **locked** for the whole run,
so reaching the end is a complete sweep of one axis rather than a ping-pong.
`--max-swipes` (default 12) is the budget. Budget-exhausted (`the container can
still scroll <dir> — raise --max-swipes`) means "not far enough yet, try again
bigger"; travel-exhausted means "this list does not contain it" — only the second
is a fact about the app.

To read **every** row rather than reach one, use `ui read-list` instead of looping
`act swipe` + `ui compact` and de-duplicating by hand. It drags the same way
`scroll-to` does (same container pick, same slow drag), waits for each screen to
settle, and prints the list's text lines page by page with each page's overlap with
the one before removed (matched on text AND on every kept row having moved by the
same distance, so repeated labels and recycled row views do not fool it):

```bash
reticle ui read-list --package <pkg> [--container list.orders] [--direction down] [--max-pages 10]
reticle ui read-list --package <pkg> --continuation <token>   # carry on a partial read
```

The first line carries an outcome, and only one of them means "the list holds
exactly these": `COMPLETE` — the container itself reported no further travel and
every page joined the last cleanly. `PARTIAL` — `--max-pages` ran out; pass the
printed `continuation:` token to carry on from where the list was left.
`UNKNOWABLE` — the read stopped without evidence of the end (a drag that did not
move the list, the container gone, or another window taking input focus — it
stops there rather than drag what it cannot see) or a seam may have skipped or dropped lines
(`gap`, `ambiguous`); the `reason:` lines say which. A `start:` reason means the
list was already scrolled when the read began, so `COMPLETE` covers the first page
to the end, not the lines above it. Both platforms; `--json` returns the pages as
structured items with test ids.
