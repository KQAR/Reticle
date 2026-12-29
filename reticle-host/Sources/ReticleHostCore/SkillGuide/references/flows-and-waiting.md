# Multi-step flows and async boundaries

Read this when a check spans several steps, or when the thing you assert on
arrives late (a network call, a navigation, an animation). Back to
[SKILL.md](../SKILL.md).

## Waiting for an async boundary (`act wait`)

`--verify` can only watch a node that **already** resolves, so "tap, then a NEW
screen appears" is inexpressible with it. `act wait` is that primitive — the one
`act` gesture that dispatches no input. Use it instead of a blind sleep whenever a
network call, navigation transition, or animation sits between two steps.

```bash
reticle act wait --package <pkg> --for '#cart.total'                 # appear
reticle act wait --package <pkg> --for '#spinner' --gone             # disappear
reticle act wait --package <pkg> --for '#checkout.status' --text 'Paid'
reticle act wait --package <pkg> --idle                              # screen stops changing
reticle act wait --package <pkg> --for 'css=#pay' --timeout 15000
reticle act wait --package <pkg> --for '#order.placed' --for '#payment.failed'  # whichever comes
```

**When more than one screen can come next** (success or failure, a dialog or the
next page), repeat `--for` instead of waiting on one branch and sleeping: waiting
on the success node alone burns the whole `--timeout` when the failure screen shows
up, and then only tells you success is absent. With several `--for` the wait
returns as soon as **any** candidate resolves and names it with `which=`; add
`--gone` and it waits until **all** of them are gone (`which=` then names one still
there). Every `--for` is resolved against the same capture. `--text` and `--idle`
take a single `--for`. In a batch step, `"for"` is an array:
`{ "gesture": "wait", "for": ["#order.placed", "#payment.failed"], "strict": true }`.

Two budgets, not one. `--timeout <ms>` (default 10000) is how long to keep
looking; `--quiet-for <ms>` (default 400) is how long the tree must stop changing
before that stillness counts. `--idle` is defined **entirely** by the second one —
it returns the moment the screen has been unchanged for `--quiet-for`, without
burning the rest of the timeout — so raise it for a screen with a looping
animation or a polling badge, which would otherwise never be quiet, and lower it
for a fast static screen you do not want to pay 400 ms for. For the other
predicates it only decides whether the answer is reported as settled.

`--for` takes the same token grammar as `--verify` (`#testId`, `@resourceId`,
`css=…`, `ref=…`, a bare ref), or use the ordinary `--test-id` / `--css` flags.
It refuses `--point` (a raw coordinate always "resolves", so there is nothing to
wait for) and `--alias` (an alias describes the screen a wait exists to watch
change). Use `--idle` when you do **not** know the next screen's selectors yet —
that is the case a blind sleep was covering.

**Read the outcome, which is three-state, not two:**

| Outcome | Means | Do this |
| --- | --- | --- |
| `RESOLVED` | The predicate held. The very next `act` resolves the same way | Proceed — but read `caveats:` |
| `ABSENT` | It did not hold, and nothing prevented seeing it. An honest negative | You may act on this ("it is not there") |
| `UNKNOWABLE` | It did not hold, and it **could not have been seen** | Switch tactics per `reasons:`. Conclude NOTHING about the app |

The distinction is the whole point: `UNKNOWABLE` shows up when another process's
window holds focus, a list has not bound the row, a DOM is unreadable, a `--label`
is ambiguous, or the screen never settled. Treating it as `ABSENT` is how you end
up reporting a working feature as broken.

With several `--for`, `ABSENT` means **every** candidate was an honest miss. If one
of them could not be seen (say a `css=` candidate while the DOM is unreadable), the
result is `UNKNOWABLE` even when the others are clean misses, because the one nobody
could see may be the branch that actually happened. A candidate that resolves still
wins over the ones that could not be seen. For `--gone`: one candidate still on a
settled screen makes it `ABSENT`; otherwise any candidate that could not be seen
makes it `UNKNOWABLE`.

`caveats:` never change the outcome but must not be ignored — chiefly
`occluded-by:keyboard` (it resolved, and a tap would still land on the keyboard)
and `resolved-but-not-visible`. The success test is **resolution through the same
path an `act` uses**, not visibility, which is why a covered or hidden-but-targetable
node still reports `RESOLVED`.

Every result carries the predicate it was given, `polls`/`treeChanges`, whatever
`observedText` was actually on the node, and a `next:` line with concrete
follow-up commands. A timeout is **not** a failure: `--json` stays
`{"ok":true,…}`. For shell/CI, `--strict` projects the outcome onto exit codes
(`0` resolved, `3` absent, `4` unknowable — 3 and 4 are deliberately distinct).

A `wait` step also works inside `act batch` — see **`act batch`** below; that is
the usual way to make a recorded flow deterministic instead of sleep-padded.

## `act batch` — deterministic multi-step flows

Use `act batch --file steps.json` for short, deterministic multi-step flows.
The file is a JSON array; each object is one normal act RPC using helper-style
keys. **Every selector a single `act` takes works in a step** — `testId`,
`resourceId`, `css`, `ref`, `point` ("x,y"), `alias`, `region` — plus `text`
and `submit` for type, `from`/`to`/`duration` for swipe/drag, `verify`, and
optional `delayMs` after that step.

A `wait` step works inside a batch like any other gesture. Add `"strict": true`
to make it a **gate**: the batch stops there if the predicate did not resolve
(without it, the batch records the outcome and carries on). Note the wire name
`textContains`, so a wait step can never be misread as a `type`:

```json
[
  { "gesture": "type", "testId": "checkout.name", "text": "Ada" },
  { "gesture": "type", "testId": "login.code", "text": "123456", "submit": true },
  { "gesture": "tap",  "testId": "checkout.payButton", "verify": "testId=checkout.status" },
  { "gesture": "wait", "testId": "checkout.status", "textContains": "Paid", "strict": true },
  { "gesture": "tap",  "resourceId": "btnWithdraw" }
]
```

```bash
reticle act batch --package <pkg> --file steps.json --trace-output reticle-batch
```

Batch is host-side sequencing: it stops on the first failing step and still uses
the same tap/swipe/drag/type backend as individual `act` commands. Every step is
recorded like a single `act`, so `--trace-output` is only needed to choose the
directory. An unknown key in any step is an error before the first step runs. When a
step fails, `--json` answers `{"ok":false,"error":…,"data":{"failedStep":2,"count":1,"steps":[…]}}`:
`steps` holds what already ran, and those steps did change the app. After a strict
`wait` that did not resolve, the last entry is that wait's own result.

**`--verify` — act and check the result in one command.** Add `--verify` to any
`act` and Reticle captures the watched node before the gesture, acts, then polls
until it changes (or a ~2s budget elapses) and prints the before→after diff.
Bare `--verify` watches the node you're acting on; `--verify <selector>` watches a
*different* node (tap a control, watch its effect). This is the "tap → did it
change?" loop in one call — no follow-up `ui report` + grep:

```bash
reticle act tap --package <pkg> --test-id submit --verify              # watch the tapped node
reticle act tap --package <pkg> --point 292,1273 --verify "@rata"      # tap a tab, watch #rata
#   => verify @rata: changed (1 field)
#        text: 3414,20 zł -> 6072,49 zł
```

A selector token is `#testId`, `@resourceId`, or a bare `ref` (the key=
spellings `testId=…`, `resourceId=…`, `ref=…` work too). "No change" is an
honest result, not a failure — it means the node didn't move within the budget
(raise it with `--verify-timeout <ms>`). For WebView DOM nodes, use
`css=<selector>` as the verify token:

```bash
reticle act tap --package <pkg> --css '#style-target' --verify 'css=#style-target'
```
