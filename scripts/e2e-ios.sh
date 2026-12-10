#!/usr/bin/env bash
# End-to-end smoke test for the iOS agent on a simulator. Builds the shared
# protocol, the in-process agent, the sample apps, installs them, and exercises
# the full round trip through `reticle --target ios`: linked launch + inject,
# ui report, compact, screenshot, a mutate, an `act --verify` node-state diff,
# the wheel picker (a UIPickerView's rows ARE nodes, unlike Android's — and the
# CGRectInfinite frames its scroll indicators carry),
# the system dialog (UIAlertController content recognition), the native Lottie
# dialog, the web Lottie modal, the web-component (shadow DOM) modal, the
# Lottie-only dialog (recovering elements baked into one Lottie), and — last, for
# the reasons stated there — the system permission prompt (an out-of-process window
# -> `window: UNFOCUSED`, asserted both while it is up and once it is answered).
#
# Requires: Xcode + an iOS Simulator runtime, and a built ReticleHost binary
# (swift build --package-path reticle-host). Pass a booted simulator udid as $1,
# or the script boots the first available iPhone.
#
# NOTE (headless caveat): a plain `simctl launch` app gets SUSPENDED on a
# simulator that isn't displayed, which tears down the agent's loopback socket.
# For a reliable run either keep Simulator.app open, or (as this script does for
# the observation steps) hold the app foreground with `simctl launch --console-pty`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
HOST="${RETICLE_HOST:-$ROOT/reticle-host/.build/debug/ReticleHost}"
UDID="${1:-}"
LINKED_ID="dev.reticle.sampleios"
NOAGENT_ID="dev.reticle.sampleios.noagent"
TMP="$(mktemp -d)"

[ -x "$HOST" ] || { echo "build the host first: swift build --package-path reticle-host"; exit 1; }
if [ -z "$UDID" ]; then
  UDID="$(xcrun simctl list devices available -j | /usr/bin/python3 -c 'import json,sys;d=json.load(sys.stdin)["devices"];print(next((x["udid"] for r in d.values() for x in r if "iPhone" in x["name"]),""))')"
fi
[ -n "$UDID" ] || { echo "no iPhone simulator available"; exit 1; }
# Every device command goes through R, so none can omit the device. Without
# --serial the host picks the FIRST booted simulator — measured with two booted:
# a run's input landed on the other run's simulator and took its lease — and only
# with --serial does a read check that the agent answering the shared loopback
# port is the one on THIS simulator, instead of quietly reading another screen.
R() { "$HOST" --target ios --serial "$UDID" "$@"; }

# On failure, say what the host and the simulator's WebKit were doing. A WebContent
# process that crashes leaves the page blank and every later DOM read empty or
# `dom:unavailable` — measured on a disk-image-mounted iOS 26.3.1 runtime, where its
# JSC segfaults resolving a rope string (Safari's own pages too, with no agent
# involved; see docs/ios.md). That
# reads exactly like a capture problem unless the crash reports are next to it.
STARTED="$(date +%Y-%m-%d-%H%M%S)"
echo "== load average at start: $(sysctl -n vm.loadavg) =="
on_exit() {
  local rc=$?
  [ "$rc" -eq 0 ] && return
  echo "== load average at failure: $(sysctl -n vm.loadavg) =="
  # By the stamp in the file NAME, not mtime: macOS refreshes the mtime of old reports.
  # It also stops writing reports for a process after its daily cap (~25), so an empty
  # list after a day of crashes proves nothing.
  local crashes="" f stamp
  for f in "$HOME"/Library/Logs/DiagnosticReports/com.apple.WebKit.WebContent-*.ips; do
    [ -e "$f" ] || continue
    stamp="${f##*WebContent-}"; stamp="${stamp:0:17}"
    [[ "$stamp" > "$STARTED" || "$stamp" == "$STARTED" ]] && grep -q "$UDID" "$f" && crashes+="$f"$'\n'
  done
  crashes="${crashes%$'\n'}"
  if [ -n "$crashes" ]; then
    echo "== WebKit content process crashed on $UDID during this run ($(printf '%s\n' "$crashes" | wc -l | tr -d ' ')x) — a blank page / dom:unavailable after one is that crash, not a capture fault =="
    printf '%s\n' "$crashes"
  fi
}
trap on_exit EXIT
# The LOGIN scenario needs the on-screen software keyboard. With "Connect
# Hardware Keyboard" on (the Simulator.app default), iOS suppresses it and the
# keyboard-trap assertions can never hold. Turn it off up front; the setting is
# read when the device BOOTS, so writing it under a device that is already up
# changes nothing this run — a sim booted by hand (or left over from an earlier
# run) still suppresses the keyboard and the login section fails ~700 lines later.
# So: read the setting first, and if a booted device is carrying the wrong value,
# reboot it here where the reason is obvious.
# ...and the setting is not enough on its own. Measured across seven consecutive
# runs on iOS 26.3: the FIRST HID keyboard event of a device's life makes iOS treat a
# hardware keyboard as attached FOREVER — persisted in the device's own
# com.apple.keyboard.preferences (`HardwareKeyboardLastSeen`) — and this suite types.
# So every run poisons the next one: run N sees the keys, types, and run N+1 finds the
# software keyboard suppressed and fails the keyboard-trap section ~700 lines in.
# Nothing host-side clears it (all three `ConnectHardwareKeyboard` writes, quitting
# Simulator.app, a reboot, editing the plist by hand were each measured as no-ops);
# `simctl erase` does.
#
# So: erase, which makes the suite REPEATABLE rather than green once per manual reset.
# It wipes this simulator's data — the suite reinstalls both sample apps below, so
# nothing it needs survives that anyway. Opt out with RETICLE_E2E_NO_ERASE=1 when the
# device holds state you want to keep (the keyboard section will then fail on a
# device that has typed before).
if [ "${RETICLE_E2E_NO_ERASE:-0}" = "1" ]; then
  echo "== skipping erase (RETICLE_E2E_NO_ERASE=1); the keyboard section needs a device that has never typed =="
else
  echo "== erasing $UDID (clears the sticky hardware-keyboard flag; wipes this simulator's data) =="
  xcrun simctl shutdown "$UDID" >/dev/null 2>&1 || true
  xcrun simctl erase "$UDID"
fi
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false
defaults write com.apple.iphonesimulator DevicePreferences -dict-add "$UDID" '{ConnectHardwareKeyboard = 0;}' 2>/dev/null || true
# A device already up read those prefs at ITS boot, and a live Simulator.app can
# hold the hardware keyboard attached whatever the plist says — measured: the
# plist read 0 and the keyboard was still suppressed. The write above only takes
# effect on a boot, so take one: reboot a pre-booted device here, where the reason
# is one line away, instead of failing in the login section ~700 lines later.
if xcrun simctl list devices booted | grep -q "$UDID"; then
  echo "== rebooting $UDID so the keyboard settings above apply =="
  xcrun simctl shutdown "$UDID"
fi
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" >/dev/null 2>&1 || true

echo "== build protocol + agent =="
(cd reticle-swift && swift test >/dev/null)
AGENT_BIN="$("$ROOT/scripts/build-ios-agent.sh" | tail -1)"
DYLIB="${AGENT_BIN#BIN_DIR=}/libReticleInjection.dylib"
[ -f "$DYLIB" ] || { echo "FAIL: no injection dylib at $DYLIB"; exit 1; }

echo "== build + install sample apps =="
# Keep the linked app's bundle path: the permission section reinstalls it to re-arm
# the notification prompt (see the last section for why).
LINKED_APP="$("$ROOT/scripts/build-sample-ios.sh" SampleApp "$LINKED_ID" "$UDID" | tail -1)"
LINKED_APP="${LINKED_APP#APP_BUNDLE=}"
[ -d "$LINKED_APP" ] || { echo "FAIL: build-sample-ios.sh did not report the .app bundle path"; exit 1; }
"$ROOT/scripts/build-sample-ios.sh" SampleAppNoAgent "$NOAGENT_ID" "$UDID" >/dev/null

hold_launch() { # bundleId [dylib port]
  xcrun simctl terminate "$UDID" "$1" 2>/dev/null || true
  sleep 1
  if [ -n "${2:-}" ]; then
    ( SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$2" SIMCTL_CHILD_RETICLE_PORT="$3" \
        xcrun simctl launch --console-pty "$UDID" "$1" >/dev/null 2>&1 ) & echo $!
  else
    ( xcrun simctl launch --console-pty "$UDID" "$1" >/dev/null 2>&1 ) & echo $!
  fi
}

# Poll a live compact until it contains `needle`, instead of guessing with a fixed
# sleep. A `WKWebView` scenario needs this specifically: the agent answers as soon
# as the process is up, and the app's own views draw long before the page inside
# the web view has parsed — so a report taken too early comes back with the web
# view present and a single `domNode` (the document) under it, which reads exactly
# like a DOM capture that failed rather than one that had nothing to capture yet.
# Measured on a loaded host: 3s was short, 10s was enough — hence a poll, not a
# bigger constant.
wait_live() { # bundleId needle
  local id="$1" needle="$2" last="" deadline=$(( $(date +%s) + 60 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    last="$(R ui compact --live --package "$id" 2>&1 || true)"
    if printf '%s' "$last" | grep -q "$needle"; then return 0; fi
    sleep 2
  done
  echo "FAIL: '$needle' never appeared on screen for $id within 60s"
  echo "--- last observation (why it timed out) ---"
  printf '%s\n' "$last"
  echo "-------------------------------------------"
  exit 1
}

# HID input (real synthesized touch/keyboard) works on every simulator runtime
# where the private SimulatorKit HID path initializes — verified on iOS 26.2 and
# 26.3. It is a capability, not a version cutoff, so HID steps run unconditionally
# and each asserts an observable side effect (below): a tap that merely "doesn't
# error" is worthless — the failure mode we guard against is a synthesized touch
# that sends cleanly yet never reaches a native control.

echo "== LINKED path =="
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
R status --package "$LINKED_ID"
R ui report --package "$LINKED_ID" --output "$TMP/home"
R ui compact "$TMP/home/snapshot.json"
# Navigate into the Checkout scenario: the home row is a SwiftUI NavigationLink
# (an axElement), driven by in-process activation — the path that also works on
# a real device and on runtimes below the HID-supported iOS 26.3, so scripted
# navigation never depends on HID.
R act activate --package "$LINKED_ID" --test-id scenario.checkout
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/checkout"
R ui compact "$TMP/checkout/snapshot.json"
# A UIKit field's own prompt, projected through the same `placeholder:` marker as a
# DOM input's. Without it a field's text is ambiguous — a prefilled value reads
# exactly like a prompt showing through an empty field — and on a real form that
# left a screenshot as the only way to tell.
R ui compact "$TMP/checkout/snapshot.json" \
  | grep -q '#checkout.nameField .*placeholder:"Name on card"' \
  || { echo "FAIL: a UITextField's placeholder must project like a DOM one"; exit 1; }
# ...and it is a --label handle, since for an empty field it is the only text there.
# A HID tap, not `activate`: label resolution is host-side (SelectorResolution),
# while activation matches inside the agent.
NAME_TAP="$(R act tap --package "$LINKED_ID" --label "Name on card" 2>&1)" \
  || { echo "FAIL: a native placeholder must be resolvable by --label"; echo "$NAME_TAP"; exit 1; }
# This is the suite's first HID gesture, so it doubles as a check that HID input
# reaches the app at all. Measured on iOS 26.3.1 (CoreSimulator 1174.9): over the
# legacy Indigo path, 12 of 26 erased boots came up where EVERY synthesized touch
# was dropped until the next boot — the guest's `dtuhidd` suppresses the
# Indigo touch service and re-attaching it is a per-boot race (see
# reticle_sim_hid.m), which is why input now goes to `dtuhidd` first. If that ever
# regresses, it surfaces here, by name, instead of two sections later as
# "payButton did not land".
# The signal is the keyboard, not the tap's trace delta: that is read 250ms after the
# gesture, before the keyboard is up, so it reads 0 changes on a tap that landed. A
# freshly erased device has never typed, so a tap that focuses the field always
# brings the software keyboard up. With RETICLE_E2E_NO_ERASE=1 the keyboard may be
# suppressed (see the erase above), so there is no signal and no check.
if [ "${RETICLE_E2E_NO_ERASE:-0}" != "1" ]; then
  hid_ok=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    R ui compact --live --package "$LINKED_ID" 2>/dev/null | head -1 | grep -q '^keyboard: visible' && { hid_ok=1; break; }
    sleep 0.5
  done
  if [ "$hid_ok" -ne 1 ]; then
    printf '%s\n' "$NAME_TAP"
    echo "FAIL: HID input does not reach the app — the first HID tap (focusing checkout.nameField) brought no keyboard up within 5s. If this runtime has no dtuhidd, the Indigo fallback lost its per-boot race (see reticle_sim_hid.m): rerun"
    exit 1
  fi
fi
# ...and hand the screen back the way it was found. That tap focuses the field, so
# the software keyboard comes up and the layout below it moves — which broke the
# COVERAGE section further down, whose point is read from the capture ABOVE and then
# tapped: a stale point plus a shifted layout reported `container-only` for the pay
# button. Leaving state behind is the bug, not the coverage verdict.
R act hide-keyboard --package "$LINKED_ID" >/dev/null 2>&1 || true
sleep 1
R ui screenshot --package "$LINKED_ID" --output "$TMP/shot.png"
# Style evidence. Two things are asserted because both were silent when wrong:
# UIKit lengths are POINTS, already density-independent, so the projection must
# NOT print a dp figure for them (dividing by `density` again would halve every
# length while looking perfectly plausible); and `fontScale` must be probed, or a
# text size cannot be split into "wrong size" and "user enlarged text".
STYLE="$(R ui style "$TMP/checkout/snapshot.json")"
echo "$STYLE" | head -20
echo "$STYLE" | grep -q "pt density=" \
  || { echo "FAIL: expected the screen line to report points, not px, on iOS"; exit 1; }
echo "$STYLE" | grep -q "fontScale=[0-9]" \
  || { echo "FAIL: expected a probed fontScale on iOS (got 'unprobed')"; exit 1; }
echo "$STYLE" | grep -q "textSize .*pt" \
  || { echo "FAIL: expected a textSize in points from a UILabel"; exit 1; }
echo "$STYLE" | grep -qE "^ +frame .*pt \| [0-9.]+%x" \
  || { echo "FAIL: a frame must render as points + a share of the screen, never pt->dp"; exit 1; }
echo "$STYLE" | grep -q "dp" \
  && { echo "FAIL: an iOS length was converted to dp — points are already density-independent"; exit 1; }
echo "$STYLE" | grep -q "\[viewField\]" \
  || { echo "FAIL: expected style values to carry their channel"; exit 1; }
# HID tap must LAND on a native control, not merely send without error. Tapping
# the Pay button flips checkout.status to "Paid!" — observable proof the
# synthesized touch reached UIKit. This is the regression guard for the silent
# no-op that shipped when the HID message shape drifted from the runtime (the
# tap sent fine and did nothing). Runs on every runtime; HID is a capability.
# `--trace-output` also exercises the iOS action-trace evidence package (the
# analogue of Android's traces): before/after snapshots + screenshots + a
# trace.json manifest whose diff records the observable change.
R act tap --package "$LINKED_ID" --test-id checkout.payButton --trace-output "$TMP/trace"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/checkout-paid"
R ui compact "$TMP/checkout-paid/snapshot.json" | grep -q "Paid!" \
  || { echo "FAIL: HID tap on payButton did not land (checkout.status never became Paid!)"; exit 1; }
TRACE_JSON="$(find "$TMP/trace" -name trace.json | head -1)"
[ -n "$TRACE_JSON" ] || { echo "FAIL: no action-trace manifest written under --trace-output"; exit 1; }
grep -q '"platform":"ios"' "$TRACE_JSON" || grep -q '"platform": "ios"' "$TRACE_JSON" \
  || { echo "FAIL: trace.json missing platform=ios"; exit 1; }
grep -q "Paid!" "$TRACE_JSON" \
  || { echo "FAIL: trace.json diff did not record the checkout.status change to Paid!"; exit 1; }
[ -f "$(dirname "$TRACE_JSON")/before.snapshot.json" ] && [ -f "$(dirname "$TRACE_JSON")/after.snapshot.json" ] \
  || { echo "FAIL: trace missing before/after snapshot artifacts"; exit 1; }
# `replay gif` stitches the recorded trace into the animated evidence artifact
# (host-local, no device). It must find the screenshots the trace just wrote.
"$HOST" replay gif "$TMP/trace"
[ -s "$TMP/trace/replay.gif" ] || { echo "FAIL: replay gif produced no artifact"; exit 1; }
echo "== A MISPLACED FLAG IS REPORTED AS ONE, AND A MISS NAMES --label =="
# Flag validation is host-side, so it is the same code on both ports — what only a
# run proves is that it fires BEFORE any device work and rejects nothing real. The
# selector-miss half is per-port: this is the iOS resolver's own message.
IOS_MISPLACED="$(R act tap --package "$LINKED_ID" --text "Tak" 2>&1 || true)"
echo "$IOS_MISPLACED" | grep -q "unknown option --text for \`act tap\`" \
  || { echo "FAIL: a flag this gesture does not read must be reported by name; got: $IOS_MISPLACED"; exit 1; }
IOS_NO_SELECTOR="$(R act tap --package "$LINKED_ID" 2>&1 || true)"
echo "$IOS_NO_SELECTOR" | grep -q -- '--label "<visible text>"' \
  || { echo "FAIL: a selector miss must name --label; got: $IOS_NO_SELECTOR"; exit 1; }

echo "== COVERAGE: THE SCREEN REPORTS WHAT AN AGENT CANNOT ADDRESS =="
# The iOS half of the blind-agent self-report. The derivation is the host's, one for
# both platforms, pinned by reticle-protocol/fixtures/screen-coverage.cases.json; what
# only a device can prove is the WIRING — that `ui coverage` is a view here too, and
# that the HID tap path attaches the verdict a coordinate needs. Before this, a
# `--point` tap reported success and said nothing about why pixels were the only
# path, so the gaps that forced them could only be found by hand.
IOS_COVERAGE="$(R ui coverage "$TMP/checkout/snapshot.json")"
echo "$IOS_COVERAGE"
echo "$IOS_COVERAGE" | grep -qE '^coverage: [0-9]+x[0-9]+, sampled on a [0-9]+x[0-9]+ grid of [0-9]+px cells$' \
  || { echo "FAIL: coverage must state the grid it sampled"; exit 1; }
echo "$IOS_COVERAGE" | grep -qE '^addressable: [0-9]+ of [0-9]+ touch-relevant cell\(s\) \([0-9]+%\)$' \
  || { echo "FAIL: coverage must report the addressable share"; exit 1; }

# `--package` alone means the live tree, on this port too — it used to be rejected
# in favour of `--live --package`, costing one failed command per session.
R ui coverage --package "$LINKED_ID" | grep -q "^coverage: " \
  || { echo "FAIL: ui coverage --package alone must read the live tree"; exit 1; }
R ui compact --package "$LINKED_ID" | grep -q "checkout\." \
  || { echo "FAIL: ui compact --package alone must read the live tree"; exit 1; }
IOS_NO_TARGET="$(R ui compact 2>&1 || true)"
echo "$IOS_NO_TARGET" | grep -q -- "--package <pkg> for the live tree" \
  || { echo "FAIL: with no target, the error must name --package; got: $IOS_NO_TARGET"; exit 1; }
# And an explicit path still wins over --package.
R ui compact --package "$LINKED_ID" "$TMP/checkout/snapshot.json" \
  | grep -q "checkout.payButton" \
  || { echo "FAIL: an explicit snapshot path must win over --package"; exit 1; }

# A coordinate over a control that HAD a selector: the quiet loss this catches. The
# point is read off the same capture, so the assertion is about the verdict, not
# about whether the tap lands (the LINKED section already proved that).
PAY_POINT="$(R ui compact "$TMP/checkout/snapshot.json" | /usr/bin/python3 -c '
import re, sys
for line in sys.stdin:
    if "checkout.payButton" not in line:
        continue
    m = re.search(r"\[(-?\d+),(-?\d+) (\d+)x(\d+)\]", line)
    if m:
        x, y, w, h = (int(g) for g in m.groups())
        print(f"{x + w // 2},{y + h // 2}")
        break
')"
[ -n "$PAY_POINT" ] || { echo "FAIL: could not read the pay button rect"; exit 1; }
PAY_TAP="$(R act tap --package "$LINKED_ID" --point "$PAY_POINT" 2>&1)"
echo "$PAY_TAP" | grep -q "warning: --point was not needed" \
  || { echo "FAIL: a coordinate over an addressable node must be reported as unnecessary; got: $PAY_TAP"; exit 1; }
echo "$PAY_TAP" | grep -q "checkout.payButton" \
  || { echo "FAIL: the warning must name the flag that would have worked"; exit 1; }
# And a selector tap carries no verdict: it resolved through the tree, so a warning
# on every action would be noise an agent learns to ignore.
R act tap --package "$LINKED_ID" --test-id checkout.payButton 2>&1 \
  | grep -q "^warning:" \
  && { echo "FAIL: a selector tap must not print a coverage warning"; exit 1; }

echo "== WAIT: three-state outcome (resolved / absent) + --strict exit codes =="
# The iOS half of `act wait`. It dispatches no input, so unlike `tap` it needs no
# HID surface and works on real devices too. The classification comes from
# ReticleProtocol — the same code the Android helper runs, pinned by
# reticle-protocol/fixtures/wait-classification.cases.json — so what this proves
# is that the iOS poll loop feeds it the right probe.
#
# checkout.status is "Paid!" by now, so a matching text predicate holds.
WAIT_OK="$(R act wait --package "$LINKED_ID" --for '#checkout.status' --text 'Paid' --timeout 4000)"
echo "$WAIT_OK"
echo "$WAIT_OK" | grep -q "RESOLVED" \
  || { echo "FAIL: wait on the already-flipped checkout.status was not RESOLVED"; exit 1; }
echo "$WAIT_OK" | grep -q 'text testId=checkout.status contains "Paid"' \
  || { echo "FAIL: wait did not echo the predicate it was given"; exit 1; }
# A miss on a node that DOES resolve, on a settled screen: an honest negative that
# reports what was actually there.
WAIT_ABSENT="$(R act wait --package "$LINKED_ID" --for '#checkout.status' --text 'NeverGonnaHappen' --timeout 3000)"
echo "$WAIT_ABSENT"
echo "$WAIT_ABSENT" | grep -q "ABSENT" \
  || { echo "FAIL: a settled miss on a resolved node must be ABSENT, not unknowable"; exit 1; }
echo "$WAIT_ABSENT" | grep -q 'observed: "Paid!"' \
  || { echo "FAIL: an absent text predicate must report the text it DID find"; exit 1; }
# A timeout is an observation, not a tool failure: ok stays true, exit stays 0.
R act wait --package "$LINKED_ID" --for '#checkout.status' --text 'NeverGonnaHappen' \
  --timeout 1500 --json | grep -q '"ok":true' \
  || { echo "FAIL: a timed-out wait must still be ok:true in the JSON envelope"; exit 1; }
# --strict projects the outcome onto an exit code. 3 (not there) and 4 (could not
# see) must stay distinct — the unknowable side is asserted in the permission
# section below.
set +e
R act wait --package "$LINKED_ID" --for '#checkout.status' --text 'Paid' --timeout 3000 --strict >/dev/null
WAIT_RC_OK=$?
R act wait --package "$LINKED_ID" --for '#checkout.status' --text 'NeverGonnaHappen' --timeout 1500 --strict >/dev/null
WAIT_RC_ABSENT=$?
set -e
[ "$WAIT_RC_OK" -eq 0 ] || { echo "FAIL: --strict on a resolved wait exited $WAIT_RC_OK, expected 0"; exit 1; }
[ "$WAIT_RC_ABSENT" -eq 3 ] || { echo "FAIL: --strict on an absent wait exited $WAIT_RC_ABSENT, expected 3"; exit 1; }
# `gone` on a selector that never existed holds immediately.
R act wait --package "$LINKED_ID" --for '#no.such.node.anywhere' --gone --timeout 2000 \
  | grep -q "RESOLVED" \
  || { echo "FAIL: gone on a nonexistent selector was not RESOLVED"; exit 1; }
# `--idle` states no expectation about content, so it can never report `absent`,
# and must return once the screen is quiet rather than at the deadline.
WAIT_IDLE="$(R act wait --package "$LINKED_ID" --idle --timeout 20000)"
echo "$WAIT_IDLE"
echo "$WAIT_IDLE" | grep -q "idle: RESOLVED" \
  || { echo "FAIL: --idle did not settle on a static screen"; exit 1; }
IDLE_MS="$(printf '%s' "$WAIT_IDLE" | sed -n 's/.*RESOLVED in \([0-9]*\)ms.*/\1/p')"
[ -n "$IDLE_MS" ] && [ "$IDLE_MS" -lt 5000 ] \
  || { echo "FAIL: --idle took ${IDLE_MS:-?}ms on a static screen; it must return once quiet"; exit 1; }
# Both platforms must refuse the same unanswerable predicates, word for word.
set +e
R act wait --package "$LINKED_ID" --point 10,20 --timeout 1000 >/dev/null 2>"$TMP/wait-point.err"
WAIT_RC_POINT=$?
set -e
[ "$WAIT_RC_POINT" -ne 0 ] || { echo "FAIL: wait --point must be refused (a coordinate always resolves)"; exit 1; }
grep -q -- "--point" "$TMP/wait-point.err" \
  || { echo "FAIL: the --point refusal must say why; got: $(cat "$TMP/wait-point.err")"; exit 1; }

R mutate --package "$LINKED_ID" --test-id checkout.payButton --property alpha --value 0.4
# The SwiftUI back button on the Liquid Glass bar is an accessibility element listed
# BEFORE the bar's interactive content view, which holds the button's own backing
# view. Read as a later sibling, that container was reported drawn over the button:
# the tap landed while warning `occluded:node` (#355). The tap must be quiet AND land.
BACK_TAP="$(R act tap --package "$LINKED_ID" --test-id BackButton --no-delta 2>&1)"
echo "$BACK_TAP" | grep -q "may not reach the target" \
  && { echo "FAIL: the back button's own bar must not be reported as occluding it; got: $BACK_TAP"; exit 1; }
R act wait --package "$LINKED_ID" --for testId=scenario.checkout --timeout 5000 | grep -q "RESOLVED" \
  || { echo "FAIL: the back-button tap did not return to the home screen"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== AGREEMENT regions =="
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=agreements
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R ui report --package "$LINKED_ID" --output "$TMP/agreements"
REGIONS="$(R ui regions "$TMP/agreements/snapshot.json")"
echo "$REGIONS"
echo "$REGIONS" | grep -q "span "       || { echo "FAIL: expected a span region (.link run)"; exit 1; }
echo "$REGIONS" | grep -q "textMarker"  || { echo "FAIL: expected textMarker regions (self-drawn row)"; exit 1; }
echo "$REGIONS" | grep -q "colorSpan"   || { echo "FAIL: expected a colorSpan region"; exit 1; }
# --region resolution must produce a tap point from a discovered region rect and
# from the char grid (plain phrase with no markers). Text regions have no
# in-process activation surface, so this is HID-only.
R act tap --package "$LINKED_ID" --test-id agreement.markdown --region "Privacy"
R act tap --package "$LINKED_ID" --test-id agreement.plain --region "Privacy Policy"

# ---- activation is three-state, and the middle state is the point --------------
#
# Measured on an iPhone 13 Pro Max / iOS 26 (the reason `unconfirmed` exists): a
# UITextView holding a `.link` run OPENS that link — its delegate runs, this
# screen's status label changes — and answers `false` to accessibilityActivate()
# anyway. Reported as a failure, that was a lie about a screen that had already
# acted, and because the host threw, `--verify` recorded nothing and
# `--trace-output` wrote no package. Asserted here rather than only on a device: the
# mechanism is the agent's, so it behaves the same on a simulator.
SPAN_ACT="$(R act activate --package "$LINKED_ID" --test-id agreement.span \
  --verify '#agreement.status')"
echo "$SPAN_ACT"
echo "$SPAN_ACT" | grep -q "outcome=unconfirmed" \
  || { echo "FAIL: a dispatched-but-unacknowledged activation must read unconfirmed; got: $SPAN_ACT"; exit 1; }
echo "$SPAN_ACT" | grep -q "opened agreement (link attribute)" \
  || { echo "FAIL: --verify must run for an unconfirmed activation and show the side effect"; exit 1; }
# A text-range region dispatches NOTHING, so it must stay an error — collapsing the
# two into one answer is exactly what this split exists to prevent.
if R act activate --package "$LINKED_ID" --test-id agreement.color \
     --region "Terms of Service" >/dev/null 2>&1; then
  echo "FAIL: a text-range region must be refused, not reported as attempted"; exit 1
fi
kill "$HOLD" 2>/dev/null || true

echo "== SWIFTUI TEXT LINKS (two links inside ONE Text) =="
# The SwiftUI shape of the agreement row, and the asymmetry this closes: a markdown
# `Text` is ONE accessibility element with one label — no UILabel, no
# NSAttributedString .link run, no child element, no view to measure — so every
# RegionProbe channel came up empty and the links were unaddressable, while the
# UIKit row above decomposes fine. (The Android twin was fixed for Compose in the
# same sweep.) The surface that does exist is `accessibilityAttributedLabel`:
# system-emitted `UIAccessibilityTokenLink` runs plus per-run font tokens, from
# which the geometry is re-laid out inside the element's own screen frame.
# Each assertion is an OBSERVABLE side effect: the app's openURL handler names the
# link it received, so a rect that is merely plausible fails here.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=swiftui
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R ui report --package "$LINKED_ID" --output "$TMP/swiftui"
SWIFTUI_REGIONS="$(R ui regions "$TMP/swiftui/snapshot.json")"
echo "$SWIFTUI_REGIONS"
echo "$SWIFTUI_REGIONS" | grep -q 'span "Terms"' \
  || { echo "FAIL: the 'Terms' link inside the SwiftUI Text was not recovered"; exit 1; }
echo "$SWIFTUI_REGIONS" | grep -q 'span "Privacy"' \
  || { echo "FAIL: the 'Privacy' link inside the SwiftUI Text was not recovered"; exit 1; }
R act tap --package "$LINKED_ID" --test-id swiftui.agreement --region "Privacy"
sleep 1
R ui compact --live --package "$LINKED_ID" | grep "swiftui.status" | grep -q "opened privacy" \
  || { echo "FAIL: tapping the recovered 'Privacy' rect did not open the privacy link"; exit 1; }
# The other link must be its own target, not the same rect: tapping "Terms" opens
# terms. Two links in one node are worth nothing if they resolve to one point.
R act tap --package "$LINKED_ID" --test-id swiftui.agreement --region "Terms"
sleep 1
R ui compact --live --package "$LINKED_ID" | grep "swiftui.status" | grep -q "opened terms" \
  || { echo "FAIL: tapping the recovered 'Terms' rect did not open the terms link"; exit 1; }
R debug logs --package "$LINKED_ID" | grep -q "swiftui_link_clicked" \
  || { echo "FAIL: expected swiftui_link_clicked in the app log bridge"; exit 1; }
# The char grid rides along, so a phrase that is NOT a link is addressable too.
R act tap --package "$LINKED_ID" --test-id swiftui.agreement --region "Read the" \
  || { echo "FAIL: the reconstructed char grid must resolve a non-link substring"; exit 1; }

# ---- in-process typing, the REAL-DEVICE path, on the same screen ----------
#
# A phone has no host-reachable HID keyboard, so `act type` there hands the
# characters to the app itself (`/type` -> `UIKeyInput.insertText`). That path is
# forced here with RETICLE_IOS_NO_HID=1: the simulator then reports no HID
# keyboard, and the host types through the agent as it does on a device. (It used
# to name a serial that resolves to no device and reach this simulator's agent over
# the shared loopback; the agent identity check now refuses that, rightly.)
# Without this, the device branch would only ever run in scripts/e2e-ios-device.sh,
# which needs a phone and does not run in CI.
TYPED="$(RETICLE_IOS_NO_HID=1 R act type --package "$LINKED_ID" \
  --test-id swiftui.nickname --text "héllo 世界")"
echo "$TYPED"
echo "$TYPED" | grep -q "via=agent insertText" \
  || { echo "FAIL: the no-HID path must type in-process, got: $TYPED"; exit 1; }
# Non-ASCII needs no clipboard here — `insertText` takes the string as it is,
# where the HID keyboard can only emit printable ASCII.
echo "$TYPED" | grep -q "after=héllo 世界" \
  || { echo "FAIL: in-process typing must read the field back with the text it typed"; exit 1; }
# The side effect that separates this from `mutate --property text`: the value
# went through the input pipeline, so SwiftUI's @State binding updated and the
# echo below the field moved. A direct `.text` assignment leaves it stale.
R ui compact --live --package "$LINKED_ID" | grep "swiftui.nicknameEcho" \
  | grep -q "Nickname: héllo 世界" \
  || { echo "FAIL: in-process typing did not drive the SwiftUI binding"; exit 1; }
# `--clear` on this path deletes what is there (one backspace per character,
# through the same pipeline) and proves the field was empty before typing.
CLEARED="$(RETICLE_IOS_NO_HID=1 R act type --package "$LINKED_ID" \
  --test-id swiftui.nickname --text "abc" --clear)"
echo "$CLEARED"
echo "$CLEARED" | grep -q "cleared=emptied(8ch)" \
  || { echo "FAIL: --clear must report emptying the 8 characters that were there; got: $CLEARED"; exit 1; }
R ui compact --live --package "$LINKED_ID" | grep "swiftui.nicknameEcho" \
  | grep -q "Nickname: abc" \
  || { echo "FAIL: the field must hold exactly what was typed after --clear"; exit 1; }
# NOT asserted here: that the keyboard came up. Focusing in-process does raise it,
# but this simulator may already be in the hardware-keyboard state any earlier HID
# `type` puts it in for the rest of the boot (see the LOGIN section and
# docs/boundaries.md), and that would fail for a reason that has nothing to do with
# this path. scripts/e2e-ios-device.sh asserts it where the state is real.
# `--submit` on a SwiftUI field is a MEASURED MISS, and the assertion is that it
# says so. SwiftUI's own coordinator is the field's delegate; it answers
# `textFieldShouldReturn` with true and runs `.onSubmit` for none of the routes
# tried (see `TextInputEngine.submit`). The sample's handler would set
# "submitted 42" if it ever fired — it does not, so what must not happen is the
# result reading like a submit that worked.
SUBMITTED="$(RETICLE_IOS_NO_HID=1 R act type --package "$LINKED_ID" \
  --test-id swiftui.nickname --text "42" --clear --submit)"
echo "$SUBMITTED"
echo "$SUBMITTED" | grep -q "swiftui-coordinator" \
  || { echo "FAIL: an in-process --submit on a SwiftUI field must carry the coordinator caveat"; exit 1; }
R ui compact --live --package "$LINKED_ID" | grep "swiftui.status" \
  | grep -q "submitted 42" \
  && { echo "FAIL: SwiftUI .onSubmit now fires in-process — drop the caveat and assert it instead"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== LONG LIST (lazy boundary + scroll evidence) =="
# SwiftUI's List realizes only the rows near the viewport, so a far-down row has
# no view, no accessibility element, and no frame: the selector is absent, not
# off-screen. Reticle reports the scroll view's remaining travel so an agent can
# tell "not realized yet" from "this app has no such element".
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=list
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R ui report --package "$LINKED_ID" --output "$TMP/list"
LIST_COMPACT="$(R ui compact "$TMP/list/snapshot.json")"
echo "$LIST_COMPACT"
echo "$LIST_COMPACT" | grep -q "scrollView.*scroll:down" \
  || { echo "FAIL: the List's scroll view must report it can still scroll down"; exit 1; }
/usr/bin/python3 - "$TMP/list/snapshot.json" <<'PY' || exit 1
import json, re, sys
nodes = json.load(open(sys.argv[1]))["nodes"].values()
rows = sorted(int(re.sub(r"\D", "", n["testId"]))
              for n in nodes if (n.get("testId") or "").startswith("list.item"))
if not rows or rows[0] != 0:
    print(f"FAIL: expected the first rows to be realized, got {rows}"); sys.exit(1)
if 40 in rows:
    print("FAIL: row 40 should NOT be realized yet — the lazy boundary is what this asserts")
    sys.exit(1)
PY
MISS="$(R act tap --package "$LINKED_ID" --test-id list.item40 2>&1 || true)"
echo "$MISS" | grep -q "scrollable content" \
  || { echo "FAIL: a miss on an unrealized row must mention the scrollable container: $MISS"; exit 1; }
# The same evidence must lift a `wait` out of `absent`. An unrealized row has no
# node at all, so reporting `absent` would tell an agent the app lacks a feature
# it simply had not scrolled to.
WAIT_UNKNOWABLE="$(R act wait --package "$LINKED_ID" --for '#list.item40' --timeout 3000)"
echo "$WAIT_UNKNOWABLE"
echo "$WAIT_UNKNOWABLE" | grep -q "UNKNOWABLE" \
  || { echo "FAIL: a wait for an unrealized row must be UNKNOWABLE, never ABSENT"; exit 1; }
echo "$WAIT_UNKNOWABLE" | grep -q "scroll:" \
  || { echo "FAIL: the unknowable verdict must name the scroll travel that clouds it"; exit 1; }
echo "$WAIT_UNKNOWABLE" | grep -q "next: act scroll-to --test-id list.item40" \
  || { echo "FAIL: the unknowable verdict must suggest scroll-to for the row"; exit 1; }
set +e
R act wait --package "$LINKED_ID" --for '#list.item40' --timeout 1500 --strict >/dev/null
WAIT_RC_UNKNOWABLE=$?
set -e
[ "$WAIT_RC_UNKNOWABLE" -eq 4 ] \
  || { echo "FAIL: --strict on an unknowable wait exited $WAIT_RC_UNKNOWABLE, expected 4 (not 3)"; exit 1; }
# The Android suite's twin: a node that IS in the tree but laid out past the
# bottom of the display must be refused rather than tapped at a y no display has.
OFF_ROW="$(/usr/bin/python3 - "$TMP/list/snapshot.json" <<'PY2'
import json, sys
snap = json.load(open(sys.argv[1]))
height = snap["screen"]["size"]["height"]
for node in snap["nodes"].values():
    frame, test = node.get("frame"), node.get("testId")
    if frame and test and frame["y"] >= height:
        print(test); break
PY2
)"
if [ -n "$OFF_ROW" ]; then
  OFF_TAP="$(R act tap --package "$LINKED_ID" --test-id "$OFF_ROW" 2>&1 || true)"
  echo "$OFF_TAP"
  echo "$OFF_TAP" | grep -q "laid out off screen" \
    || { echo "FAIL: a tap on a node laid out past the display must be refused: $OFF_TAP"; exit 1; }
else
  echo "note: no node was laid out past the display on this simulator; off-screen refusal not exercised here"
fi

# `act scroll-to` drags the container until the selector resolves INSIDE it, then
# polls until the position stops moving before reporting it. The settle step is
# the contract: a flinging list keeps moving after the gesture returns, and a
# point reported mid-fling is already stale for the next command.
SCROLLED="$(R act scroll-to --package "$LINKED_ID" --test-id list.item40)"
echo "$SCROLLED"
echo "$SCROLLED" | grep -q "found=true" \
  || { echo "FAIL: scroll-to did not bring list.item40 into view"; exit 1; }
echo "$SCROLLED" | grep -q "settled=true" \
  || { echo "FAIL: scroll-to reported a position it could not confirm had stopped moving"; exit 1; }
R act tap --package "$LINKED_ID" --test-id list.item40
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/list-40"
R ui compact "$TMP/list-40/snapshot.json" | grep -q "Picked row 40" \
  || { echo "FAIL: the point scroll-to reported was not usable by the next tap"; exit 1; }
# Scrolled this far, the large title has collapsed to inline. The bar still vends
# the large-title UILabel as an element at its old frame, but that label is hidden
# (its container is 0 tall): it must not read as a visible header, which compact
# printed as `occluded-by:` the bar's content view (#357).
R ui compact "$TMP/list-40/snapshot.json" | grep -q 'header "Long list"' \
  && { echo "FAIL: the collapsed large title still reads as a visible header (#357)"; exit 1; }
R ui compact "$TMP/list/snapshot.json" | grep -q 'header "Long list"' \
  || { echo "FAIL: the expanded large title must still read as a visible header"; exit 1; }
# `ui read-list` reads the WHOLE list rather than reaching one row: the same drag
# as scroll-to, each screen settled, adjacent screens joined on text AND a single
# consistent shift (a recycler reuses its row views, so identity says nothing).
# The list is mid-way down here (scroll-to left it near row 40). The absent-row
# check drags it to the end, so it runs after this block. No --container: the
# List's scroll view is the only scroller, and the auto-pick is what an agent
# would rely on.
R ui read-list --package "$LINKED_ID" --json > "$TMP/rl-mid.json"
python3 scripts/check_read_list.py mid-down "$TMP/rl-mid.json" || exit 1
R ui read-list --package "$LINKED_ID" --direction up --json > "$TMP/rl-up.json"
python3 scripts/check_read_list.py up "$TMP/rl-up.json" || exit 1
# From the top: a budget stop is PARTIAL with a continuation, and the continuation
# picks up with no line repeated or lost — together exactly Row 0..Row 59.
R ui read-list --package "$LINKED_ID" --max-pages 2 --json > "$TMP/rl-p1.json"
RL_TOKEN="$(python3 scripts/check_read_list.py partial "$TMP/rl-p1.json")" || exit 1
R ui read-list --package "$LINKED_ID" --continuation "$RL_TOKEN" --json > "$TMP/rl-p2.json"
python3 scripts/check_read_list.py whole "$TMP/rl-p1.json" "$TMP/rl-p2.json" || exit 1
R ui read-list --package "$LINKED_ID" | head -3

# A selector nothing in the list can satisfy must fail LOUDLY, saying the
# container ran out of travel rather than implying it might still appear.
NOPE="$(R act scroll-to --package "$LINKED_ID" --test-id list.item999 2>&1 || true)"
echo "$NOPE" | grep -qE "reached the end|gave up after" \
  || { echo "FAIL: scroll-to must report exhaustion for an absent row: $NOPE"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== WHEEL PICKER (the asymmetric twin of Android's) =="
# The one scenario that measures a DIFFERENCE between the platforms rather than
# parity. Android's `NumberPicker` paints its unselected values onto the wheel
# canvas, so only the selection is a node. `UIPickerView` builds a real subview
# per visible row, so its neighbours ARE nodes and a label tap on one selects it;
# on top of that the picker exposes each component's current value as an
# `a11yVirtual` region, so "which wheel is on what" is readable without parsing
# rows. Both facts are asserted here, because losing either would make the iOS
# side silently as blind as the Android one.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=wheelPicker
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R ui report --package "$LINKED_ID" --output "$TMP/wheel"
WHEEL_COMPACT="$(R ui compact "$TMP/wheel/snapshot.json")"
echo "$WHEEL_COMPACT"
# The selection of each component, as a region on the picker node itself.
WHEEL_REGIONS="$(R ui regions "$TMP/wheel/snapshot.json")"
echo "$WHEEL_REGIONS" | grep -q 'a11yVirtual "09"' \
  || { echo "FAIL: the picker must expose each component's value as a region, got: $WHEEL_REGIONS"; exit 1; }
# A `UIPickerView`'s hidden scroll indicators carry CGRectInfinite as their frame.
# Those components are FINITE doubles (~1.8e308), so an `isFinite` guard waves
# them through while `Int(_:)` traps on them — formatting one used to abort the
# whole host with SIGTRAP while writing an action trace. The capture now drops a
# frame it cannot represent, which is why this assertion is here and not a unit
# test: the sentinel only exists on a real UIKit view.
/usr/bin/python3 - "$TMP/wheel/snapshot.json" <<'PY' || exit 1
import json, sys
nodes = json.load(open(sys.argv[1]))["nodes"].values()
bad = [(n.get("ref"), n.get("typeName"), n["frame"]) for n in nodes
       if n.get("frame") and any(abs(n["frame"].get(k, 0)) > 1e6 for k in ("x", "y", "width", "height"))]
if bad:
    print(f"FAIL: unrepresentable frames reached the wire: {bad[:3]}"); sys.exit(1)
PY
# One on-screen row must be ONE compact line. UIKit builds a picker row out of
# three views (cell, label, cell content view) and only the label can be named;
# the other two are anonymous rectangles at the same place. Folding them is what
# keeps this screen readable — measured before the fold: 86 lines for a two-column
# wheel, 46 of them carrying nothing actionable.
WHEEL_COMPACT="$(R ui compact "$TMP/wheel/snapshot.json")"
echo "$WHEEL_COMPACT" | grep -q "anonymous layer(s) folded" \
  || { echo "FAIL: the picker's anonymous layers must be folded and said out loud"; exit 1; }
# The fold, asserted in terms of its own rule: an anonymous `container`/`view`
# line is a LEFTOVER WRAPPER when it hugs a labelled line — contains its centre
# and is at most twice its area. Rendered before the fold this finds 84 of them
# on this screen; after, none. Two things it must NOT flag: the same value
# appearing twice at one spot (the picker draws magnifier bands, both are real
# labels, and `label:coincident` handles tapping them), and the scroll views,
# which carry `scroll:` and are identity, never folded.
printf '%s\n' "$WHEEL_COMPACT" > "$TMP/wheel-compact.txt"
/usr/bin/python3 - "$TMP/wheel-compact.txt" <<'PYFOLD' || exit 1
import re, sys
Q = chr(34)
pattern = re.compile(r"(\S+) (\w+)(?: " + Q + r"(.*?)" + Q + r")? \[(\d+),(\d+) (\d+)x(\d+)\](.*)")
rows = []
for line in open(sys.argv[1]).read().splitlines():
    m = pattern.match(line)
    if m:
        rows.append((m.group(1), m.group(2), m.group(3),
                     tuple(int(g) for g in m.group(4, 5, 6, 7)), m.group(8)))

def area(r):
    return r[3][2] * r[3][3]

def hugs(outer, inner):
    ox, oy, ow, oh = outer[3]
    ix, iy, iw, ih = inner[3]
    cx, cy = ix + iw / 2, iy + ih / 2
    inside = ox - 1 <= cx <= ox + ow + 1 and oy - 1 <= cy <= oy + oh + 1
    return inside and area(inner) <= area(outer) <= 2 * area(inner)

labelled = [r for r in rows if r[2]]
anon = [r for r in rows if r[1] in ("container", "view") and not r[2]
        and r[0].startswith("r") and "scroll:" not in r[4]]
leftovers = [(a, l) for a in anon for l in labelled if hugs(a, l)]
if leftovers:
    print("FAIL: %d anonymous layer(s) still wrap a labelled line:" % len(leftovers))
    for a, l in leftovers[:4]:
        print("   %s %s %s  wraps  %s %r %s" % (a[0], a[1], a[3], l[0], l[2], l[3]))
    sys.exit(1)
if not labelled:
    print("FAIL: no labelled rows in compact at all")
    sys.exit(1)
print("fold verified: %d labelled line(s), no anonymous wrapper left on any" % len(labelled))
PYFOLD
# The tappability has to MOVE to the survivor, or a folded row reads inert and an
# agent skips it. The picker itself is named, so the fold must leave it alone.
echo "$WHEEL_COMPACT" | grep -E '^r[0-9]+ text "[0-9]+"' | grep -q "tappable" \
  || { echo "FAIL: a folded picker row must inherit the tappability it absorbed"; exit 1; }
echo "$WHEEL_COMPACT" | grep -q "#wheel.picker" \
  || { echo "FAIL: the named picker must survive the fold"; exit 1; }

# Unlike Android, a neighbouring row IS a node here — tapping one selects it, and
# the app's committed state is the proof. Row 13 is three below the initial 09,
# inside the ~6 rows a picker renders.
R act tap --package "$LINKED_ID" --label "13"
sleep 1
# ...and now that 13 IS the selection, the same label must still be tappable.
# `UIPickerView` renders its magnifier bands as separate table views, so the row
# under the selection exists 2-3x at one spot (measured: '09' at 50,487 / 50,487 /
# 42,487) and `--label` on it was refused as ambiguous — for exactly the values
# worth tapping. Views stacked on ONE rect are one target; the tap reports
# `source=label:coincident` so the collapse is stated, not hidden.
STACKED_TAP="$(R act tap --package "$LINKED_ID" --label "13" 2>&1 || true)"
echo "$STACKED_TAP"
echo "$STACKED_TAP" | grep -q "Refusing to guess" \
  && { echo "FAIL: views stacked on one rect must not read as an ambiguous label: $STACKED_TAP"; exit 1; }
echo "$STACKED_TAP" | grep -q "source=label" \
  || { echo "FAIL: the selected row must still resolve by label, got: $STACKED_TAP"; exit 1; }
sleep 1
R act tap --package "$LINKED_ID" --test-id wheel.confirm \
  --verify 'testId=wheel.status' | tee "$TMP/wheel-confirm.txt"
grep -q "Time: 13:" "$TMP/wheel-confirm.txt" \
  || { echo "FAIL: a tap on a picker row must change the committed value to 13"; exit 1; }
# A swipe along the wheel must land too — the gesture Android is limited to, so
# both platforms are driven the same way at least once. This is also the command
# that crashed the host before the rect fix, so a clean exit is part of the test.
R act swipe --package "$LINKED_ID" \
  --from 115,530 --to 115,455 --duration 300 --trace-output "$TMP/wheel-trace"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/wheel-swiped"
R ui regions "$TMP/wheel-swiped/snapshot.json" | grep -q 'a11yVirtual "13"' \
  && { echo "FAIL: the swipe did not move the hour wheel off 13"; exit 1; }
WHEEL_LOGS="$(R debug logs --package "$LINKED_ID")"
echo "$WHEEL_LOGS" | grep -q "wheel_hour_changed" \
  || { echo "FAIL: expected wheel_hour_changed in the app log bridge"; exit 1; }
echo "$WHEEL_LOGS" | grep -q "wheel_confirmed" \
  || { echo "FAIL: expected wheel_confirmed in the app log bridge"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== CANVAS CONTROL regions (accessibility sub-elements) =="
# Two self-drawn controls, one per legal `UIAccessibilityContainer` convention:
# `accessibilityElements` (the shorthand) and the container METHODS
# (`accessibilityElementCount` / `accessibilityElement(at:)`, elements built on
# demand). The probe originally read only the array, so every control written the
# second way surfaced zero sub-regions. There is no touch-delegate analogue on
# iOS: an expanded hit area is a `point(inside:with:)` override, i.e. app code
# with no introspectable rect.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=canvasControl
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R ui report --package "$LINKED_ID" --output "$TMP/canvas"
CANVAS_REGIONS="$(R ui regions "$TMP/canvas/snapshot.json")"
echo "$CANVAS_REGIONS"
echo "$CANVAS_REGIONS" | grep -q 'a11yVirtual "Monthly"' \
  || { echo "FAIL: expected sub-regions from the accessibilityElements control"; exit 1; }
echo "$CANVAS_REGIONS" | grep -q 'a11yVirtual "A3"' \
  || { echo "FAIL: expected sub-regions from the CONTAINER-METHODS control"; exit 1; }
# The segments are painted, not subviews, and the control hit-tests taps itself,
# so only a correct recovered rect produces the status change. HID-only (a
# painted segment has no in-process activation surface).
R act tap --package "$LINKED_ID" --test-id canvas.segments --region "Monthly"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/canvas-seg"
R ui compact "$TMP/canvas-seg/snapshot.json" | grep -q "Segment: Monthly" \
  || { echo "FAIL: tap on the accessibilityElements sub-region did not land"; exit 1; }
R act tap --package "$LINKED_ID" --test-id canvas.seats --region "A3"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/canvas-seat"
R ui compact "$TMP/canvas-seat/snapshot.json" | grep -q "Seat: A3" \
  || { echo "FAIL: tap on the container-methods sub-region did not land"; exit 1; }
CANVAS_LOGS="$(R debug logs --package "$LINKED_ID")"
echo "$CANVAS_LOGS" | grep -q "canvas_seat_picked" \
  || { echo "FAIL: expected canvas_seat_picked in the app log bridge"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== WEBVIEW DOM =="
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=webview
HOLD="$(hold_launch "$LINKED_ID")"
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
wait_live "$LINKED_ID" "complex.title"
R ui report --package "$LINKED_ID" --output "$TMP/webview"
R ui compact "$TMP/webview/snapshot.json" | grep -q "complex.title" \
  || { echo "FAIL: expected folded domNodes (complex.title) from the WKWebView"; exit 1; }
# Computed CSS is the DOM's style channel on BOTH platforms — a WKWebView and an
# android.webkit.WebView must answer `ui style` alike. The values keep their own
# suffixes and are NOT converted: a page's zoom and viewport scaling are not
# observable from in-process, so a CSS px is not a UIKit point and must never be
# rendered as one. A computed value at its CSS initial is dropped, since
# getComputedStyle answers for every property whether or not the page stated it.
WEB_STYLE="$(R ui style "$TMP/webview/snapshot.json")"
echo "$WEB_STYLE" | grep -A 8 computedStyle | head -12
echo "$WEB_STYLE" | grep -qE "domStyleFontSize +[0-9]+px +\\[computedStyle\\]" \
  || { echo "FAIL: expected a domStyleFontSize via computedStyle on iOS"; exit 1; }
echo "$WEB_STYLE" | grep -qE "domStyleFontSize +[0-9]+px +\\| " \
  && { echo "FAIL: a computed CSS length was converted — a CSS px is not a UIKit point"; exit 1; }
echo "$WEB_STYLE" | grep -qE "domStyle\\w+ +(auto|none|static|visible|0px) " \
  && { echo "FAIL: a computed style at its CSS initial value must be dropped, not printed"; exit 1; }
# CSS selector resolution: node lookup and a tap point from the dom frame.
# (#role-button sits above the fold regardless of fixture growth; below-fold
# elements are intentionally not captured.)
R ui node "$TMP/webview/snapshot.json" --css "#role-button" >/dev/null \
  || { echo "FAIL: --css lookup on a folded domNode"; exit 1; }
# `:nth-of-type(n)` matches here too — the index comes from the position the PAGE
# reported (`domNthOfType`), which is what makes it the same answer on both ports
# even though each walks its own WebView. The shared fixture
# (reticle-protocol/fixtures/selector-resolution.cases.json) pins the semantics;
# this pins the wiring through a real capture.
IOS_NTH="$(R ui node "$TMP/webview/snapshot.json" --css 'div:nth-of-type(1)' 2>&1)"
echo "$IOS_NTH" | grep -q "domNthOfType" \
  || { echo "FAIL: a captured DOM node must carry its page sibling position; got: $IOS_NTH"; exit 1; }
IOS_HOVER="$(R ui node "$TMP/webview/snapshot.json" --css 'div:hover' 2>&1 || true)"
echo "$IOS_HOVER" | grep -q "':hover'" \
  || { echo "FAIL: a non-positional pseudo-class must be refused by name; got: $IOS_HOVER"; exit 1; }
# A dead ref on a DOM screen: refs are traversal indices, so a re-render renumbers
# them. The answer must say that and name the handle that survives, rather than offer
# native refs no DOM node can be addressed by.
IOS_REF_MISS="$(R act tap --package "$LINKED_ID" --ref r9999 2>&1 || true)"
echo "$IOS_REF_MISS" | grep -q "traversal INDEX" \
  || { echo "FAIL: a ref miss must say a ref is snapshot-scoped; got: $IOS_REF_MISS"; exit 1; }
echo "$IOS_REF_MISS" | grep -q -- "--css" \
  || { echo "FAIL: a ref miss on a DOM screen must name the handle that survives"; exit 1; }
echo "$IOS_REF_MISS" | grep -q "lazy list" \
  && { echo "FAIL: a ref miss on a DOM screen must not blame scrolling"; exit 1; }
# HID tap onto a folded DOM frame; the observable click below goes through DOM
# activation, which is HID-independent.
IOS_DOM_TAP="$(R act tap --package "$LINKED_ID" --css "#echo-name")"
echo "$IOS_DOM_TAP"
# The page's own account of that touch — the one answer a tap has that is not
# Reticle's own arithmetic, and the half that matters most here is that it says
# NOTHING on a tap that hit its target. The witness exists because a wrong
# page-to-device fold is silent (#234); a complaint on every screen would be one
# nobody reads, so `landed=` appearing here is the regression.
echo "$IOS_DOM_TAP" | grep -q "landed=" \
  && { echo "FAIL: a tap that hit its target must report no landing complaint, got: $IOS_DOM_TAP"; exit 1; }
R ui report --package "$LINKED_ID" --output "$TMP/webview-landed" >/dev/null
grep -q '"domPointerHit"' "$TMP/webview-landed/snapshot.json" \
  || { echo "FAIL: the page must record which element the touch landed on"; exit 1; }
grep -q '"domPointerMatched"' "$TMP/webview-landed/snapshot.json" \
  || { echo "FAIL: the web view host must carry the pointer record"; exit 1; }
# Playwright-style piercing: an OPEN shadow root's content must fold in with a
# chained selector, and activation must resolve chains through shadow roots and
# same-origin iframes (works with no HID — the real-device path).
R ui compact "$TMP/webview/snapshot.json" | grep -q "complex.shadowButton" \
  || { echo "FAIL: expected shadow DOM content (complex.shadowButton) folded in"; exit 1; }
R act activate --package "$LINKED_ID" --css "#shadow-host >>> #shadow-button"
R act activate --package "$LINKED_ID" --css "#fixture-frame >>> #iframe-button"
# Same-origin iframe GEOMETRY, not just chain resolution: frame content
# coordinates are relative to the frame viewport, so the walk accumulates the
# frame's page offset. Dropping it is silent — the rect lands near the top of the
# page. Assert the inner rect is inside the frame's, then prove it with a HID tap
# (activation above would pass even with a wrong rect).
/usr/bin/python3 - "$TMP/webview/snapshot.json" <<'PY' || exit 1
import json, sys
nodes = json.load(open(sys.argv[1]))["nodes"].values()
frame = next(n["frame"] for n in nodes if n.get("testId") == "complex.iframe")
button = next(n["frame"] for n in nodes if n.get("testId") == "complex.iframeButton")
inside = (button["x"] >= frame["x"] - 1 and button["y"] >= frame["y"] - 1
          and button["x"] + button["width"] <= frame["x"] + frame["width"] + 1
          and button["y"] + button["height"] <= frame["y"] + frame["height"] + 1)
if not inside:
    print(f"FAIL: iframe content rect {button} is not inside the frame rect {frame}")
    sys.exit(1)
PY
R act tap --package "$LINKED_ID" --css "#fixture-frame >>> #iframe-button"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/webview-frame"
R ui compact "$TMP/webview-frame/snapshot.json" | grep -q "Frame clicked" \
  || { echo "FAIL: coordinate tap at the iframe content rect did not fire its onclick"; exit 1; }
# In-process dom activation with an observable side effect. It lives HERE, inside
# the WEBVIEW section, because `#echo-name` is on THIS page: it used to sit after the
# frame-wall section below, which relaunches the app into the `webFrames` scenario —
# so the element was gone and the step failed, aborting the suite before the login,
# dialog, Lottie and permission sections ever ran. Measured 2026-08-08: `error:
# activation failed: no dom element matched selector #echo-name`.
R act activate --package "$LINKED_ID" --css "#echo-name"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/webview-after"
R ui compact "$TMP/webview-after/snapshot.json" | grep -q "Echo: Ada" \
  || { echo "FAIL: dom activation did not fire #echo-name onclick"; exit 1; }
# Web evidence hooks: the report above installed them; the button logs to the
# console and fetches, and both must surface through /logs. Also on THIS page, and
# stranded after the frame-wall section for the same reason as the step above.
R act activate --package "$LINKED_ID" --css "#web-evidence"
sleep 1
WEBLOGS="$(R debug logs --package "$LINKED_ID")"
echo "$WEBLOGS" | grep -q "web_console: evidence button clicked" \
  || { echo "FAIL: expected the web console event in /logs"; exit 1; }
echo "$WEBLOGS" | grep -q "web_network: GET data:text/plain,ok" \
  || { echo "FAIL: expected the web fetch event in /logs"; exit 1; }
echo "== EVERY FRAME WALL, AND A SEALED FRAME READ IN ITS OWN CONTEXT =="
# A dedicated screen, because these fixtures cannot share the complex page: a SEALED
# frame has no children, and the traversal prunes a childless node below the viewport —
# so on the long page the frames under test were exactly the ones dropped (measured on
# an emulator for the Android twin) while the walkable frames survived on the strength
# of their content.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=webFrames
HOLD="$(hold_launch "$LINKED_ID")"
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
# Poll for the page rather than sleep: a fixed 3s was measured short on a loaded host,
# and a report taken before the page parsed fails the wall assertions below as if the
# walls were missing. The LAST frame in the document, then the content of a srcdoc
# frame, so both the page and its frames have loaded before the report.
wait_live "$LINKED_ID" "frames.nestedForeignFrame"
wait_live "$LINKED_ID" "Inside scaled frame"
R ui report --package "$LINKED_ID" --output "$TMP/frames"
WALLS="$(R ui compact "$TMP/frames/snapshot.json")"
# The walls must stay separate markers: they ask for opposite moves — coordinates
# (cross-origin), fix the page (sandboxed), retry (not-loaded). A `sandbox` without
# `allow-same-origin` seals a frame that is plainly same-site, so reporting it as
# cross-origin sent a reader hunting a domain problem that does not exist.
echo "$WALLS" | grep -q 'frames.sandboxFrame .*iframe:sandboxed' \
  || { echo "FAIL: a sandboxed frame must say sandboxed, not come back silently empty"; exit 1; }
echo "$WALLS" | grep -q 'frames.sandboxFrame .*iframe:cross-origin' \
  && { echo "FAIL: a same-site sandboxed frame must not be reported as cross-origin"; exit 1; }
echo "$WALLS" | grep -q 'frames.nestedForeignFrame .*iframe:cross-origin' \
  || { echo "FAIL: a cross-origin frame must say so, not just come back empty"; exit 1; }
# The per-frame reader's own limit, asserted as a marker rather than left as an absence:
# this frame loaded before the probe was installed, so no probe answered for it — and
# the line SAYS which of those it is.
echo "$WALLS" | grep -q 'frames.sandboxFrame .*iframe:probe-needs-reload' \
  || { echo "FAIL: a frame the probe could not reach must say so, not just look empty"; exit 1; }
echo "$WALLS" | grep -q "Inside sandboxed frame" \
  && { echo "FAIL: a sealed frame's content must not be readable before the probe reaches it"; exit 1; }
# A frame that scrolls its OWN document, which the page's scroll offset says nothing
# about: without this a truncated frame looked exactly like a short one.
echo "$WALLS" | grep -q 'frames.scrollFrame .*scroll:down' \
  || { echo "FAIL: a frame with more content below must publish scroll:down"; exit 1; }
# A frame under `transform: scale(0.5)`: the content's pixels are not the page's, so a
# fold that ignores the transform reports every child at double size in the wrong place
# — silently. Rect containment first, then the consequence.
/usr/bin/python3 - "$TMP/frames/snapshot.json" <<'PY' || exit 1
import json, sys
nodes = json.load(open(sys.argv[1]))["nodes"].values()
frame = next(n["frame"] for n in nodes if n.get("testId") == "frames.scaledFrame")
inner = next((n["frame"] for n in nodes
              if n.get("custom", {}).get("domId", {}).get("value") == "scaled-frame-button"), None)
if inner is None:
    print("FAIL: the scaled frame's button was not captured at all")
    sys.exit(1)
inside = (inner["x"] >= frame["x"] - 1 and inner["y"] >= frame["y"] - 1
          and inner["x"] + inner["width"] <= frame["x"] + frame["width"] + 1
          and inner["y"] + inner["height"] <= frame["y"] + frame["height"] + 1)
if not inside:
    print(f"FAIL: scaled-frame content rect {inner} is not inside the frame rect {frame}")
    sys.exit(1)
PY
R act tap --package "$LINKED_ID" \
  --css "#scaled-frame >>> #scaled-frame-button"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/frames-scaled"
R ui compact "$TMP/frames-scaled/snapshot.json" | grep -q "Scaled frame clicked" \
  || { echo "FAIL: a tap at the scaled frame's reported rect missed its button"; exit 1; }

# The capability the per-frame reader exists for. `evaluateJavaScript` runs in the MAIN
# frame, so a sealed frame used to be a wall: no nodes, no selectors, and on a real
# device not even a coordinate fallback, since in-process activation is the only input
# path there. WebKit's per-frame evaluation crosses it — but a `WKFrameInfo` only
# arrives with a message FROM a frame, so the probe must already be inside, which means
# the frame must have loaded after the probe was installed. The page's OWN button
# re-navigates it; Reticle does not reload an app's page to widen its own reach.
R act activate --package "$LINKED_ID" --css "#reload-frames"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/frames-sealed"
SEALED="$(R ui compact "$TMP/frames-sealed/snapshot.json")"
echo "$SEALED" | grep -q "Inside sandboxed frame" \
  || { echo "FAIL: a sealed frame reloaded under the probe must be readable"; exit 1; }
echo "$SEALED" | grep -q 'frames.sandboxFrame .*iframe:sandboxed' \
  && { echo "FAIL: a frame that WAS read must not still claim to be a wall"; exit 1; }
R ui node "$TMP/frames-sealed/snapshot.json" --css "#sandbox-frame >>> #sandbox-button" >/dev/null \
  || { echo "FAIL: content read per-frame must resolve by its chained selector"; exit 1; }
/usr/bin/python3 - "$TMP/frames-sealed/snapshot.json" <<'PY' || exit 1
import json, sys
nodes = json.load(open(sys.argv[1]))["nodes"].values()
frame = next(n["frame"] for n in nodes if n.get("testId") == "frames.sandboxFrame")
inner = next((n["frame"] for n in nodes
              if n.get("custom", {}).get("domId", {}).get("value") == "sandbox-button"), None)
if inner is None:
    print("FAIL: the sealed frame's button was not captured")
    sys.exit(1)
inside = (inner["x"] >= frame["x"] - 1 and inner["y"] >= frame["y"] - 1
          and inner["x"] + inner["width"] <= frame["x"] + frame["width"] + 1
          and inner["y"] + inner["height"] <= frame["y"] + frame["height"] + 1)
if not inside:
    print(f"FAIL: per-frame content rect {inner} is not inside the frame rect {frame}")
    sys.exit(1)
PY
# And it must be DRIVABLE the way a real device drives web content: in-process
# activation, routed into the frame it belongs to. A control Reticle reports and cannot
# act on is half a capability.
R act activate --package "$LINKED_ID" --css "#sandbox-frame >>> #sandbox-button"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/frames-sealed-after"
R ui compact "$TMP/frames-sealed-after/snapshot.json" | grep -q "Sandbox clicked" \
  || { echo "FAIL: activation into a sealed frame did not fire its onclick"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== TAB BAR (SwiftUI TabView) =="
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=tabbar
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R ui report --package "$LINKED_ID" --output "$TMP/tabbar"
TABBAR="$(R ui compact "$TMP/tabbar/snapshot.json")"
for item in Home Orders Messages Profile; do
  echo "$TABBAR" | grep -q "control \"$item\"" \
    || { echo "FAIL: expected tab bar item \"$item\" (UITabBar view walk)"; exit 1; }
done
# The page content must fold in as axElements. Regression guard for the
# unlabeled-AX-container shape: a TabView page host (TabHostingController's
# hosting view) wraps its whole page in ONE unlabeled AX container, and a
# one-level element read used to filter it out and drop the page wholesale —
# content plainly on screen, invisible in the snapshot.
echo "$TABBAR" | grep -q "tabbar.status" \
  || { echo "FAIL: tab page SwiftUI content missing (unlabeled AX container regression)"; exit 1; }
echo "$TABBAR" | grep -q "Selected: home" \
  || { echo "FAIL: tabbar.status should read 'Selected: home' before any tap"; exit 1; }
# Tab buttons carry no testId (SwiftUI .tabItem cannot attach one), so resolve
# the Orders button's ref from the snapshot and HID-tap it. Observable side
# effect: the SwiftUI page swaps and tabbar.status flips to "Selected: orders".
ORDERS_REF="$(/usr/bin/python3 -c 'import json
s=json.load(open("'"$TMP"'/tabbar/snapshot.json"))
print(next(r for r,v in s["nodes"].items()
  if "Tab" in str(v.get("typeName","")) and "Button" in str(v.get("typeName",""))
  and v.get("contentDescription")=="Orders"))')"
R act tap --package "$LINKED_ID" --ref "$ORDERS_REF"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/tabbar-orders"
R ui compact "$TMP/tabbar-orders/snapshot.json" | grep -q "Selected: orders" \
  || { echo "FAIL: tapping the Orders tab did not update tabbar.status"; exit 1; }
# The same tap by --label, which is how an agent names a tab. The sample is linked
# against the iOS 26+ SDK, so this is the Liquid Glass tab bar: each button is drawn
# twice and its caption sits 14pt below the button's centre, inside the
# home-indicator band where the system swallows a tap. A label that resolved to the
# caption reported success while the tab never changed (the selector fix in #322).
R act tap --package "$LINKED_ID" --label Messages
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/tabbar-messages"
R ui compact "$TMP/tabbar-messages/snapshot.json" | grep -q "Selected: messages" \
  || { echo "FAIL: act tap --label Messages did not switch the tab (did --label resolve to the caption?)"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== LOGIN keyboard trap =="
# The stuck-login reproduction: a bottom submit button the keyboard covers.
# Reticle must (1) report the keyboard in the snapshot, (2) mark the covered
# button occluded-by:keyboard, (3) dismiss it with hide-keyboard, and (4) the
# button must then be actionable.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=login
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
# Focus the code field with a HID tap so the system keyboard actually comes up.
#
# ORDER MATTERS HERE, and it is not a style choice. Measured 2026-07-28 on iOS 26.3:
# a HID *tap* raises the software keyboard, but the first HID *keyboard* event of a
# boot attaches a hardware keyboard as far as iOS is concerned — so `act type`
# dismisses the very keyboard this section is about, and it does not come back. Not
# for the rest of that app run, not after a relaunch, and not after a device reboot:
# the sim persists it (`HardwareKeyboardLastSeen` in the device's own
# com.apple.keyboard.preferences), and only `xcrun simctl erase` clears it. Every
# HOST-side fix is a red herring — `ConnectHardwareKeyboard` false in all three
# places, quitting Simulator.app, rebooting the device — and it reproduces with the
# field focused programmatically and no HID in play, so it is not Reticle's input
# path being wrong either. It is a simulator-only artifact of typing at all.
#
# So the keyboard is asserted here, BEFORE anything types, and the typing that the
# login flow needs happens after the keyboard evidence is banked.
R act tap --package "$LINKED_ID" --test-id login.codeField
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/login"
LOGIN_COMPACT="$(R ui compact "$TMP/login/snapshot.json")"
echo "$LOGIN_COMPACT"
echo "$LOGIN_COMPACT" | grep -q "keyboard: visible" \
  || { echo "FAIL: compact must lead with 'keyboard: visible' while the keyboard is up"; exit 1; }
echo "$LOGIN_COMPACT" | grep "login.submitButton" | grep -q "occluded-by:keyboard" \
  || { echo "FAIL: the covered submit button must be marked occluded-by:keyboard"; exit 1; }
# The screenshot's own blind spot, on the same screen. The keyboard's host window
# refuses to render into a borrowed context (`drawHierarchy` returns false), and the
# capture skips it rather than let it black out everything below — correct, but
# silent until now. Measured on iOS 26.3: over the keys the agent's picture is the
# app's plain background (255,255,255) while `simctl io screenshot` shows the
# keyboard (239,240,242 / 226,228,232). So the absence gets labelled, exactly as
# `dom:unavailable` labels an unreadable DOM: `pixels:unavailable` on the window,
# plus a `degraded:` line on the picture that is missing it.
echo "$LOGIN_COMPACT" | grep "window" | grep -q "pixels:unavailable" \
  || { echo "FAIL: the keyboard host window must be marked pixels:unavailable"; exit 1; }
R ui screenshot --package "$LINKED_ID" --output "$TMP/login-shot.png" | tee "$TMP/login-shot.txt"
grep -q "is not in this picture" "$TMP/login-shot.txt" \
  || { echo "FAIL: the screenshot must report the window it could not capture"; exit 1; }
# A wait for the covered button must RESOLVE — it is targetable, and the next act
# resolves it the same way — carrying the occlusion as a caveat plus the command
# that clears it. Testing isVisible instead (the reason an earlier wait proposal
# was dropped) would have turned this into a spurious failure.
WAIT_OCCLUDED="$(R act wait --package "$LINKED_ID" --for '#login.submitButton' --timeout 3000)"
echo "$WAIT_OCCLUDED"
echo "$WAIT_OCCLUDED" | grep -q "RESOLVED" \
  || { echo "FAIL: a keyboard-covered but targetable button must still be RESOLVED"; exit 1; }
echo "$WAIT_OCCLUDED" | grep -q "caveats: occluded-by:keyboard" \
  || { echo "FAIL: the resolved wait must carry the occlusion as a caveat"; exit 1; }
echo "$WAIT_OCCLUDED" | grep -q "next: act hide-keyboard" \
  || { echo "FAIL: the occlusion caveat must suggest hide-keyboard"; exit 1; }
# The tap that used to be silent: aim at the covered button WITH the keyboard up.
# It resolves, dispatches and reports settled — and the IME window takes the touch.
# Android's twin assertion lives in the same section of e2e-android.sh.
OCCLUDED_TAP="$(R act tap --package "$LINKED_ID" --test-id login.submitButton)"
echo "$OCCLUDED_TAP"
echo "$OCCLUDED_TAP" | grep -q "occluded:keyboard" \
  || { echo "FAIL: a tap under the keyboard must warn that the IME receives the touch"; exit 1; }
echo "$OCCLUDED_TAP" | grep -q "act hide-keyboard" \
  || { echo "FAIL: the obstruction warning must name the command that clears it"; exit 1; }

# Dismiss in-process and confirm the settled state round-trips.
HIDE_OUT="$(R act hide-keyboard --package "$LINKED_ID")"
echo "$HIDE_OUT"
echo "$HIDE_OUT" | grep -Eq "wasVisible=(1|true)" \
  || { echo "FAIL: hide-keyboard must report wasVisible"; exit 1; }
R ui report --package "$LINKED_ID" --output "$TMP/login-hidden"
LOGIN_AFTER="$(R ui compact "$TMP/login-hidden/snapshot.json")"
echo "$LOGIN_AFTER" | grep -q "keyboard: hidden" \
  || { echo "FAIL: compact must report 'keyboard: hidden' after hide-keyboard"; exit 1; }
echo "$LOGIN_AFTER" | grep "login.submitButton" | grep -q "occluded-by" \
  && { echo "FAIL: submit button still occluded after hide-keyboard"; exit 1; }
# NOW type, with the keyboard evidence already banked (see the note above). The
# field lost first responder to `hide-keyboard`, so re-focus it first. `type` still
# lands its text with no software keyboard on screen — that is what the HID keyboard
# IS — and the read-back is what proves it, not the keyboard flag.
R act tap --package "$LINKED_ID" --test-id login.codeField
sleep 1
TYPE_OUT="$(R act type --package "$LINKED_ID" --text "123456")"
echo "$TYPE_OUT"
echo "$TYPE_OUT" | grep -q "text=123456" \
  || { echo "FAIL: act type did not land the code in the field, got: $TYPE_OUT"; exit 1; }
# `--clear` empties the field first and proves it did — the Android suite's twin,
# for the same measured defect (the flag was accepted and ignored, so a second
# type appended to the first while the result read like a clean write). The HID
# path has no Delete in its ASCII table, which is why this needed its own key.
#
# The count is READ, not hard-coded: the section above deliberately taps a button the
# keyboard covers, and with a working software keyboard that touch lands on a KEY —
# so the field legitimately holds one more character than the code that was typed
# into it. Hard-coding 6 asserted the simulator's keyboard was broken (measured: it
# passed only while the keys were suppressed, and read 7 the moment they came back).
R ui report --package "$LINKED_ID" --output "$TMP/login-before-clear"
BEFORE_CLEAR="$(R ui node "$TMP/login-before-clear/snapshot.json" --test-id login.codeField \
  | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("text") or "")')"
BEFORE_LEN="${#BEFORE_CLEAR}"
[ "$BEFORE_LEN" -gt 0 ] \
  || { echo "FAIL: the field should hold the typed code before --clear"; exit 1; }
CLEAR_OUT="$(R act type --package "$LINKED_ID" --test-id login.codeField --text "9999" --clear)"
echo "$CLEAR_OUT"
echo "$CLEAR_OUT" | grep -q "cleared=emptied(${BEFORE_LEN}ch)" \
  || { echo "FAIL: --clear must report emptying the ${BEFORE_LEN} characters that were there; got: $CLEAR_OUT"; exit 1; }
R ui report --package "$LINKED_ID" --output "$TMP/login-cleared"
R ui compact "$TMP/login-cleared/snapshot.json" | grep "login.codeField" | grep -q "9999" \
  || { echo "FAIL: the field must hold exactly what was typed after --clear"; exit 1; }
# The same field, typed the way a real DEVICE types it (no HID surface): the
# characters go through the agent, and `--submit` fires the return-key action
# in-process — `textFieldShouldReturn` on a UIKit field, which this screen
# implements. The proof is the app's own status line, not the reported `via`.
DEVICE_PATH_SUBMIT="$(RETICLE_IOS_NO_HID=1 R act type \
  --package "$LINKED_ID" --test-id login.codeField --text "4321" --clear --submit)"
echo "$DEVICE_PATH_SUBMIT"
echo "$DEVICE_PATH_SUBMIT" | grep -q "via=agent insertText" \
  || { echo "FAIL: the no-HID path must type in-process, got: $DEVICE_PATH_SUBMIT"; exit 1; }
R ui compact --live --package "$LINKED_ID" | grep "login.status" | grep -q "Logged in: 4321" \
  || { echo "FAIL: in-process --submit did not fire the field's return action"; exit 1; }
# Put the code back for the submit assertions below.
R act type --package "$LINKED_ID" --test-id login.codeField --text "123456" --clear >/dev/null

# The freed button must now actually work: activate it with --verify watching the
# status node, and confirm iOS reports the login-status text flip as a diff (the
# iOS analogue of the Android helper's --verify; iOS previously dropped it).
LOGIN_OUT="$(R act activate --package "$LINKED_ID" --test-id login.submitButton --verify '#login.status')"
echo "$LOGIN_OUT"
echo "$LOGIN_OUT" | grep -Eq "verify #login.status: changed" \
  || { echo "FAIL: iOS --verify did not report the login.status change"; exit 1; }
echo "$LOGIN_OUT" | grep -q "Logged in: 123456" \
  || { echo "FAIL: iOS --verify diff did not capture the 'Logged in: 123456' status text"; exit 1; }
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/login-done"
R ui compact "$TMP/login-done/snapshot.json" | grep -q "Logged in: 123456" \
  || { echo "FAIL: submit after hide-keyboard did not log in"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== OVERLAY WINDOW (a real second UIWindow occludes what is beneath) =="
# The window-vs-window occlusion path had never fired on iOS: every UIWindow was
# captured as kind=.view, and `CompactObservation` walks the application node's
# WINDOW children to compute occlusion. So an overlay window covering the screen
# left the controls underneath looking perfectly tappable — the exact silent
# wrongness this suite exists to catch. Windows are now kind=.window.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=overlayWindow
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R ui report --package "$LINKED_ID" --output "$TMP/overlay-before"
R ui compact "$TMP/overlay-before/snapshot.json" | grep "overlay.covered" | grep -q "occluded-by" \
  && { echo "FAIL: nothing should be occluded before the overlay window exists"; exit 1; }
R act activate --package "$LINKED_ID" --test-id overlay.trigger
sleep 2
R ui report --package "$LINKED_ID" --output "$TMP/overlay-up"
OVERLAY="$(R ui compact "$TMP/overlay-up/snapshot.json")"
echo "$OVERLAY"
echo "$OVERLAY" | grep "overlay.covered" | grep -q "occluded-by" \
  || { echo "FAIL: a control under an overlay UIWindow must be reported occluded-by"; exit 1; }
echo "$OVERLAY" | grep -q "overlay.label" \
  || { echo "FAIL: the overlay window's own content must be captured"; exit 1; }
# And the act path must say the same thing the read path does: a tap aimed at the
# covered control resolves fine and is taken by the overlay window above it.
COVERED_TAP="$(R act tap --package "$LINKED_ID" --test-id overlay.covered)"
echo "$COVERED_TAP"
echo "$COVERED_TAP" | grep -q "occluded:window" \
  || { echo "FAIL: a tap under an overlay UIWindow must warn that the window takes the touch"; exit 1; }
# The overlay's own button is reachable by label even though window scoping now
# applies — and dismissing it must clear the occlusion.
R act tap --package "$LINKED_ID" --label "Dismiss overlay"
sleep 2
R ui report --package "$LINKED_ID" --output "$TMP/overlay-gone"
GONE="$(R ui compact "$TMP/overlay-gone/snapshot.json")"
echo "$GONE" | grep -q "Overlay dismissed" \
  || { echo "FAIL: tapping the overlay's dismiss button did not land"; exit 1; }
echo "$GONE" | grep "overlay.covered" | grep -q "occluded-by" \
  && { echo "FAIL: occlusion must clear once the overlay window is gone"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== SYSTEM DIALOG (UIAlertController) =="
# A UIAlertController raised over the scenario. Unlike Android's AlertDialog
# (a distinct WindowManagerGlobal root), iOS presents the alert *inside* the
# presenting window's hierarchy, so this asserts the capture surfaces the alert's
# own content — title / message / actions — and deliberately makes no occluded-by
# assertion: there is no second window here to occlude anything. That is a
# presentation difference, NOT a missing capability — the overlay-window section
# above proves window-vs-window occlusion does fire on iOS for a real second
# UIWindow.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=dialog
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
# Raise the alert. The trigger is a UIButton, so in-process activation works
# (no HID needed) — the same path that works on a real device.
R act activate --package "$LINKED_ID" --test-id dialog.trigger
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/dialog"
DIALOG_COMPACT="$(R ui compact "$TMP/dialog/snapshot.json")"
echo "$DIALOG_COMPACT"
echo "$DIALOG_COMPACT" | grep -q "Delete account?" \
  || { echo "FAIL: alert title 'Delete account?' not captured"; exit 1; }
echo "$DIALOG_COMPACT" | grep -q "This action cannot be undone." \
  || { echo "FAIL: alert message not captured"; exit 1; }
echo "$DIALOG_COMPACT" | grep -q '"Delete"' \
  || { echo "FAIL: alert 'Delete' action not captured"; exit 1; }
echo "$DIALOG_COMPACT" | grep -q '"Cancel"' \
  || { echo "FAIL: alert 'Cancel' action not captured"; exit 1; }
# Alert actions carry no testId (UIAlertAction cannot attach one), which is exactly
# what `--label` is for: match the visible text, refuse ambiguity, and never fall
# back to guessing. This replaced a snapshot-scraping hack that dug the ref out
# with python — refs are minted per capture, so that was fragile by construction.
#
# `--settle` rides along here, and the settling delay above it (the `sleep 1` after
# `activate`, plus the captures in between) STAYS on purpose. Measured
# on iOS 26.3: the alert's accessibility frame is FINAL from the first capture
# ([205,463 140x48], unchanged across six back-to-back captures) because
# UIAlertController animates in with a transform/alpha, not a layout change — yet a
# tap dispatched immediately after `activate` never lands (three runs, dialog.status
# stayed "No choice yet"), while the same tap ~1s later does. So settle honestly
# reports `settled=true` at once and cannot help: "the position stopped moving" is
# not "the view is hit-testable yet". Android's popup case is the one it fixes (see
# the PopupMenu note in scripts/e2e-android.sh). Asserted here so the flag's iOS path
# has coverage, and so this distinction is not quietly forgotten.
DIALOG_TAP="$(R act tap --package "$LINKED_ID" --label "Delete" --settle)"
echo "$DIALOG_TAP"
echo "$DIALOG_TAP" | grep -q "settled=true" \
  || { echo "FAIL: tap --settle must report the settled position on iOS, got: $DIALOG_TAP"; exit 1; }
# ...and it must refuse a raw point rather than pretend it waited for one.
SETTLE_ERR="$(R act tap --package "$LINKED_ID" --point 100,100 --settle 2>&1 || true)"
echo "$SETTLE_ERR" | grep -q "settle needs a selector" \
  || { echo "FAIL: --settle with --point must be refused, got: $SETTLE_ERR"; exit 1; }
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/dialog-done"
DIALOG_AFTER="$(R ui compact "$TMP/dialog-done/snapshot.json")"
echo "$DIALOG_AFTER" | grep -q "Deleted" \
  || { echo "FAIL: HID tap on 'Delete' did not land (dialog.status never became Deleted)"; exit 1; }
echo "$DIALOG_AFTER" | grep -q "Delete account?" \
  && { echo "FAIL: alert still present after tapping Delete (it should be dismissed)"; exit 1; }
# App-authored log bridge: the dialog logs must surface through /logs.
DIALOG_LOGS="$(R debug logs --package "$LINKED_ID")"
echo "$DIALOG_LOGS" | grep -q "dialog_opened" \
  || { echo "FAIL: expected dialog_opened in the app log bridge"; exit 1; }
echo "$DIALOG_LOGS" | grep -q "dialog_confirmed" \
  || { echo "FAIL: expected dialog_confirmed in the app log bridge"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== LOTTIE DIALOG (native, with a real Lottie animation view) =="
# A custom modal card whose content includes a real Lottie animation view. The
# animation is opaque (no text); this asserts the recognizable elements around it
# — title, message, button — are captured with correct content, and that the
# Lottie view itself is located as a node with a frame.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=lottieDialog
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R act activate --package "$LINKED_ID" --test-id lottieDialog.trigger
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/lottie"
LOTTIE_COMPACT="$(R ui compact "$TMP/lottie/snapshot.json")"
echo "$LOTTIE_COMPACT"
echo "$LOTTIE_COMPACT" | grep -q "Please wait" \
  || { echo "FAIL: lottie dialog title 'Please wait' not captured"; exit 1; }
echo "$LOTTIE_COMPACT" | grep -q "Processing your request." \
  || { echo "FAIL: lottie dialog message not captured"; exit 1; }
echo "$LOTTIE_COMPACT" | grep -q "lottieDialog.animation" \
  || { echo "FAIL: the Lottie animation view must be located as a node with a frame"; exit 1; }
echo "$LOTTIE_COMPACT" | grep "lottieDialog.done" | grep -q 'button' \
  || { echo "FAIL: lottie dialog 'Done' button not captured"; exit 1; }
# The button must land: Done dismisses and flips lottieDialog.status to "Done".
R act tap --package "$LINKED_ID" --test-id lottieDialog.done
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/lottie-done"
R ui compact "$TMP/lottie-done/snapshot.json" | grep "lottieDialog.status" | grep -q "Done" \
  || { echo "FAIL: tapping Done did not flip lottieDialog.status to Done"; exit 1; }
R debug logs --package "$LINKED_ID" | grep -q "lottie_dialog_confirmed" \
  || { echo "FAIL: expected lottie_dialog_confirmed in the app log bridge"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== WEB LOTTIE DIALOG (lottie-web modal inside a WKWebView) =="
# A modal rendered in the WKWebView by lottie-web. Asserts the DOM bridge folds
# the modal's elements (dialog role, animation container, title, message, button)
# into the unified tree with content + frames while an animated <svg> plays.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=webLottieDialog
HOLD="$(hold_launch "$LINKED_ID")"
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
wait_live "$LINKED_ID" "webLottie.trigger"
R act activate --package "$LINKED_ID" --css "#open-lottie"
sleep 2
R ui report --package "$LINKED_ID" --output "$TMP/web-lottie"
WEB_LOTTIE="$(R ui compact "$TMP/web-lottie/snapshot.json")"
echo "$WEB_LOTTIE"
echo "$WEB_LOTTIE" | grep "webLottie.dialog" | grep -q "dialog" \
  || { echo "FAIL: web lottie modal (role=dialog) not folded in"; exit 1; }
echo "$WEB_LOTTIE" | grep -q "webLottie.animation" \
  || { echo "FAIL: lottie-web animation container not captured"; exit 1; }
echo "$WEB_LOTTIE" | grep "webLottie.title" | grep -q "Please wait" \
  || { echo "FAIL: web lottie title not captured"; exit 1; }
echo "$WEB_LOTTIE" | grep "webLottie.message" | grep -q "Processing your request." \
  || { echo "FAIL: web lottie message not captured"; exit 1; }
echo "$WEB_LOTTIE" | grep "webLottie.done" | grep -q 'button' \
  || { echo "FAIL: web lottie 'Done' button not captured"; exit 1; }
# The DOM button must land: #lottie-done sets #web-status to "Done".
R act activate --package "$LINKED_ID" --css "#lottie-done"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/web-lottie-done"
R ui compact "$TMP/web-lottie-done/snapshot.json" | grep "webLottie.status" | grep -q "Done" \
  || { echo "FAIL: tapping the web lottie 'Done' button did not update the status"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== WEB DOM BLOCKED (unreadable DOM degrades to dom:unavailable) =="
# The DOM bridge caps its evaluateJavaScript wait and, on failure, keeps the web
# view as ONE opaque node. An absence is ambiguous, so the node must also SAY the
# DOM was unreadable — otherwise "blocked bridge" and "empty page" are the same
# observation. Android produces this with a JS `alert()`; on iOS a page's alert()
# never reaches the app's WKUIDelegate in this configuration (measured), so the page
# blocks its own JS thread with a bounded busy loop — the same condition, and it
# clears itself so recovery is observable.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=webDomBlocked
HOLD="$(hold_launch "$LINKED_ID")"
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
wait_live "$LINKED_ID" "jsDialog.busyButton"
R ui report --package "$LINKED_ID" --output "$TMP/dom-ok"
R ui compact "$TMP/dom-ok/snapshot.json" | grep -q "jsDialog.busyButton" \
  || { echo "FAIL: expected the page's DOM nodes before blocking its JS thread"; exit 1; }
# Block the page's JS thread, then capture while it is blocked.
R act tap --package "$LINKED_ID" --css "#js-busy"
START="$(date +%s)"
R ui report --package "$LINKED_ID" --output "$TMP/dom-blocked"
ELAPSED=$(( $(date +%s) - START ))
[ "$ELAPSED" -lt 20 ] \
  || { echo "FAIL: capture took ${ELAPSED}s with the page's JS blocked — degrade, don't block"; exit 1; }
DOM_BLOCKED="$(R ui compact "$TMP/dom-blocked/snapshot.json")"
echo "$DOM_BLOCKED"
echo "$DOM_BLOCKED" | grep -q "dom:unavailable" \
  || { echo "FAIL: an unreadable DOM must be reported as dom:unavailable"; exit 1; }
echo "$DOM_BLOCKED" | grep -q "jsDialog.busyButton" \
  && { echo "FAIL: no DOM nodes should be reported while the page's JS is blocked"; exit 1; }
# The degrade is scoped to the web view: native content on the same screen stays.
echo "$DOM_BLOCKED" | grep -q "domBlocked.status" \
  || { echo "FAIL: native content next to the web view must still be captured"; exit 1; }
# Once the loop ends the bridge answers again — the marker must clear, not stick.
wait_live "$LINKED_ID" "Busy done"
R ui report --package "$LINKED_ID" --output "$TMP/dom-back"
DOM_BACK="$(R ui compact "$TMP/dom-back/snapshot.json")"
echo "$DOM_BACK" | grep -q "Busy done" \
  || { echo "FAIL: the page's JS did not finish / DOM never came back"; exit 1; }
echo "$DOM_BACK" | grep -q "dom:unavailable" \
  && { echo "FAIL: dom:unavailable must clear once the DOM is readable again"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== WEB COMPONENT DIALOG (custom element + open shadow root) =="
# A modal built as a Web Component whose content lives in an OPEN shadow root.
# Asserts Reticle pierces the shadow boundary and folds the modal's elements into
# the unified tree with content + frames, and that a shadow-piercing activate lands.
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=webComponentDialog
HOLD="$(hold_launch "$LINKED_ID")"
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
wait_live "$LINKED_ID" "webComponent.trigger"
R act activate --package "$LINKED_ID" --css "#open-wc"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/web-comp"
WEB_COMP="$(R ui compact "$TMP/web-comp/snapshot.json")"
echo "$WEB_COMP"
echo "$WEB_COMP" | grep "webComponent.title" | grep -q "Delete item?" \
  || { echo "FAIL: shadow-DOM title not folded in (shadow piercing)"; exit 1; }
echo "$WEB_COMP" | grep "webComponent.message" | grep -q "remove it permanently." \
  || { echo "FAIL: shadow-DOM message not folded in"; exit 1; }
echo "$WEB_COMP" | grep "webComponent.cancel" | grep -q 'button "Cancel"' \
  || { echo "FAIL: shadow-DOM Cancel button not folded in"; exit 1; }
echo "$WEB_COMP" | grep "webComponent.confirm" | grep -q 'button "Delete"' \
  || { echo "FAIL: shadow-DOM Delete button not folded in"; exit 1; }
# A shadow-piercing activate must land: #wc-confirm sets #wc-status to "Deleted".
R act activate --package "$LINKED_ID" --css "confirm-dialog >>> #wc-confirm"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/web-comp-done"
R ui compact "$TMP/web-comp-done/snapshot.json" | grep "webComponent.status" | grep -q "Deleted" \
  || { echo "FAIL: shadow-piercing activate on Delete did not update the status"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== LOTTIE-ONLY DIALOG (whole dialog baked into one Lottie) =="
# The title / message / both buttons are Lottie layers, not views. The Lottie
# bridge (Mirror-reflects the parsed model) surfaces each text layer as a
# `lottie` region (content + screen rect). Asserts those elements are recovered
# and that an HID tap at a recovered position fires the app's in-canvas hit-test
# callback (there are no child views to activate).
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=lottieOnlyDialog
HOLD="$(hold_launch "$LINKED_ID")"; sleep 2
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
R act activate --package "$LINKED_ID" --test-id lottieOnly.trigger
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/lottie-only"
LOTTIE_REGIONS="$(R ui regions "$TMP/lottie-only/snapshot.json")"
echo "$LOTTIE_REGIONS"
echo "$LOTTIE_REGIONS" | grep -q 'lottie "Delete item?"' \
  || { echo "FAIL: Lottie title not recovered from the model"; exit 1; }
echo "$LOTTIE_REGIONS" | grep -q 'lottie "This will remove it permanently."' \
  || { echo "FAIL: Lottie message not recovered"; exit 1; }
echo "$LOTTIE_REGIONS" | grep -q 'lottie "Cancel"' \
  || { echo "FAIL: Lottie Cancel button not recovered"; exit 1; }
echo "$LOTTIE_REGIONS" | grep -q 'lottie "Delete"' \
  || { echo "FAIL: Lottie Delete button not recovered"; exit 1; }
# Tap the *recovered* Delete position and confirm the in-canvas callback fires.
DELETE_PT="$(/usr/bin/python3 -c 'import json,sys
s=json.load(open(sys.argv[1]))
for v in s["nodes"].values():
    for g in (v.get("regions") or []):
        if g.get("source")=="lottie" and g.get("label")=="Delete":
            r=g["rects"][0]; print("%d,%d" % (int(r["x"]+r["width"]/2), int(r["y"]+r["height"]/2))); sys.exit(0)' \
  "$TMP/lottie-only/snapshot.json")"
[ -n "$DELETE_PT" ] || { echo "FAIL: could not resolve the recovered Delete region point"; exit 1; }
R act tap --package "$LINKED_ID" --point "$DELETE_PT"
sleep 1
R ui report --package "$LINKED_ID" --output "$TMP/lottie-only-done"
R ui compact "$TMP/lottie-only-done/snapshot.json" | grep "lottieOnly.status" | grep -q "Deleted" \
  || { echo "FAIL: tapping the recovered Lottie 'Delete' position did not fire the in-canvas callback"; exit 1; }
R debug logs --package "$LINKED_ID" | grep -q "lottie_only_choice" \
  || { echo "FAIL: expected lottie_only_choice in the app log bridge"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== IME REWRITE (HID type is read back, and retried in-process) =="
# HID keystrokes go through the simulator's keyboard, so an IME rewrites ASCII on
# the way in — measured: Pinyin turned "abc123 xyz" into "安倍吃3 x y z" while the
# result said via=hid. `type` now reads the field back and, when the text did not
# land verbatim, writes it in-process instead and says so.
xcrun simctl keyboard "$UDID" zh_Hans
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=swiftui
HOLD="$(hold_launch "$LINKED_ID")"
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
wait_live "$LINKED_ID" "swiftui.nickname"
IME_OUT="$(R act type --package "$LINKED_ID" \
  --test-id swiftui.nickname --clear --text "abc123 xyz")"
echo "$IME_OUT"
echo "$IME_OUT" | grep -q "textLanded=exact" \
  || { echo "FAIL: the typed text must end up in the field verbatim, got: $IME_OUT"; exit 1; }
R ui compact --live --package "$LINKED_ID" | grep -q 'Nickname: abc123 xyz' \
  || { echo "FAIL: the app's own echo must show the text verbatim"; exit 1; }
kill "$HOLD" 2>/dev/null || true
xcrun simctl keyboard "$UDID" en_US

echo "== INJECTION path (noagent app) =="
PORT="$(/usr/bin/python3 -c 'x=0x811C9DC5
for b in "'"$NOAGENT_ID"'".encode(): x^=b; x=(x*0x01000193)&0xFFFFFFFF
print(8765+(x%1000))')"
HOLD="$(hold_launch "$NOAGENT_ID" "$DYLIB" "$PORT")"; sleep 3
R ui report --package "$NOAGENT_ID" --output "$TMP/inject"
R ui compact "$TMP/inject/snapshot.json"
kill "$HOLD" 2>/dev/null || true

echo "== SYSTEM PERMISSION PROMPT (out of process: focus evidence) =="
# The one on-screen thing an in-process agent structurally CANNOT capture: the
# alert belongs to another process, so it is in no window of this app and no node of
# this tree, yet it takes every touch. Reticle cannot show it; it CAN report that
# this app is no longer the active recipient of input
# (`screen.windowFocused == false`). The Android twin asserts the same evidence.
#
# This section runs LAST and holds the two facts that make it scriptable at all
# (both measured on iOS 26.3 — do not "simplify" them away):
#   - RE-ARM. Once answered, the authorization is remembered, and
#     `xcrun simctl privacy … reset notifications` fails outright ("Operation not
#     permitted"), so a second run would never see a prompt. Re-INSTALLING the
#     bundle does reset it to notDetermined — hence the reinstall here, and hence
#     last: it wipes the linked app's container.
#   - ANSWER. Nothing in simctl can answer an open alert (`simctl privacy grant` ->
#     "Operation not permitted"; terminating the app leaves the alert standing), and
#     an unanswered alert silently swallows every later HID tap. A coordinate HID tap
#     does answer it: the buttons sit at ~57% of screen height, ~32% (deny) and ~68%
#     (allow) of its width. Coordinates only, no text is read, so the simulator's
#     language does not matter. Answer -> retry -> re-check, so a missed tap fails
#     loudly instead of poisoning the run.
xcrun simctl terminate "$UDID" "$LINKED_ID" 2>/dev/null || true
xcrun simctl uninstall "$UDID" "$LINKED_ID" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$LINKED_APP" >/dev/null
export SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO=permission
HOLD="$(hold_launch "$LINKED_ID")"
unset SIMCTL_CHILD_RETICLE_SAMPLE_SCENARIO
wait_live "$LINKED_ID" "permission.trigger"
R ui report --package "$LINKED_ID" --output "$TMP/permission-before"
R ui compact "$TMP/permission-before/snapshot.json" | grep -q "UNFOCUSED" \
  && { echo "FAIL: the app should hold focus before the prompt is raised"; exit 1; }
R act tap --package "$LINKED_ID" --test-id permission.trigger
sleep 3
R ui report --package "$LINKED_ID" --output "$TMP/permission"
PERM_COMPACT="$(R ui compact "$TMP/permission/snapshot.json")"
echo "$PERM_COMPACT"
echo "$PERM_COMPACT" | head -1 | grep -q "UNFOCUSED" \
  || { echo "FAIL: compact must LEAD with the lost-focus evidence while the prompt is up"; exit 1; }
# The trap this evidence exists for: the tree is unchanged and still calls the
# app's own controls tappable, while a touch would in fact go to the alert.
echo "$PERM_COMPACT" | grep "permission.trigger" | grep -q "tappable" \
  || { echo "FAIL: expected the app's controls to still be captured (that IS the trap)"; exit 1; }
# The strongest case for the three-state outcome. permission.status genuinely has
# not changed — but only because nobody answered a prompt this process cannot see,
# so `absent` would be a lie an agent would act on. It must be UNKNOWABLE.
WAIT_UNFOCUSED="$(R act wait --package "$LINKED_ID" --for '#permission.status' --text 'granted' --timeout 3000)"
echo "$WAIT_UNFOCUSED"
echo "$WAIT_UNFOCUSED" | grep -q "UNKNOWABLE" \
  || { echo "FAIL: a wait behind another process's window must be UNKNOWABLE, never ABSENT"; exit 1; }
echo "$WAIT_UNFOCUSED" | grep -q "reasons:.*window-unfocused" \
  || { echo "FAIL: the unknowable verdict must name the lost window focus"; exit 1; }
set +e
R act wait --package "$LINKED_ID" --for '#permission.status' --text 'granted' --timeout 1500 --strict >/dev/null
WAIT_RC_UNFOCUSED=$?
set -e
[ "$WAIT_RC_UNFOCUSED" -eq 4 ] \
  || { echo "FAIL: --strict behind a foreign window exited $WAIT_RC_UNFOCUSED, expected 4"; exit 1; }
/usr/bin/python3 - "$TMP/permission-before/snapshot.json" "$TMP/permission/snapshot.json" <<'PYEOF' || exit 1
import json, sys
before = json.load(open(sys.argv[1]))
after = json.load(open(sys.argv[2]))
if before["screen"].get("windowFocused") is not True:
    print("FAIL: screen.windowFocused should be true before the prompt is raised")
    sys.exit(1)
if after["screen"].get("windowFocused") is not False:
    print("FAIL: screen.windowFocused should be false while another window has focus")
    sys.exit(1)
# The boundary itself, asserted so nobody later mistakes silence for capture: the
# alert added NOTHING to the tree. Stated by SHAPE (the node set is unchanged while
# a foreign window is on top), not by matching the alert's wording — the alert is
# localized, so a text check would assert nothing on a non-English simulator.
if len(after["nodes"]) != len(before["nodes"]):
    print("FAIL: the node set changed while the out-of-process alert was up "
          f"({len(before['nodes'])} -> {len(after['nodes'])}); an in-process capture "
          "must neither see that window nor lose its own")
    sys.exit(1)
PYEOF
# Answer the alert with a coordinate tap (deny), derived from the screen size.
DENY_PT="$(/usr/bin/python3 -c 'import json,sys
s = json.load(open(sys.argv[1]))["screen"]["size"]
print("%d,%d" % (s["width"] * 0.32, s["height"] * 0.568))' "$TMP/permission/snapshot.json")"
ANSWERED=0
for _ in 1 2 3; do
  R act tap --package "$LINKED_ID" --point "$DENY_PT" || true
  sleep 2
  if ! R ui compact --live --package "$LINKED_ID" | grep -q "UNFOCUSED"; then
    ANSWERED=1; break
  fi
done
[ "$ANSWERED" = 1 ] \
  || { echo "FAIL: could not answer the permission alert at $DENY_PT — focus evidence never cleared"; exit 1; }
# ...and the app's own state proves the tap ANSWERED the alert rather than the alert
# merely going away: the authorization callback ran with granted=false.
R ui report --package "$LINKED_ID" --output "$TMP/permission-answered"
R ui compact "$TMP/permission-answered/snapshot.json" \
  | grep "permission.status" | grep -q "Prompt dismissed" \
  || { echo "FAIL: the deny tap did not reach the alert (permission.status never settled)"; exit 1; }
R debug logs --package "$LINKED_ID" | grep -q "permission_result" \
  || { echo "FAIL: expected permission_result in the app log bridge"; exit 1; }
kill "$HOLD" 2>/dev/null || true

echo "== OK: artifacts in $TMP =="
