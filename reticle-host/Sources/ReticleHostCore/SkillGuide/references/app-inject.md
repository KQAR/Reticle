# Injecting into a running Android app

Read this when `reticle app inject` failed or the app died during it. Back to [SKILL.md](../SKILL.md).

Two things `app inject` needs from you, both about the main thread: the app must be
**foregrounded** (injection runs on the app's own looper; the screen may be off,
but an app left in the background can be frozen by the system), and you must **not** nudge it with input in
a loop while it runs. Reticle sends its own nudge; an extra queued touch stays
unconsumed for the whole JDWP suspension and trips Android's 5s input-dispatch
ANR, which kills the app mid-injection. When that happens the failure now says
so — an ANR verdict with the system's own exit record, not a bare
`EOFException`. `--restart-under-debugger` prevents it (it marks the app as
being debugged, so AMS relaxes the verdict) but is **opt-in for a reason**:
setting the debug app force-stops the target, so the app is relaunched and
whatever screen it was on is gone. Reach for it after an ANR verdict, not
before.
