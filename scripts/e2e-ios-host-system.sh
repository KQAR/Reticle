#!/usr/bin/env bash
# Round trip for the iOS SYSTEM CHANNEL's host backend on a REAL DEVICE: nothing
# installed on the phone; `reticle-device` keeps one resident CoreDevice session.
# (`e2e-ios-system.sh` is the same surface through the XCUITest runner.)
#
#   scripts/e2e-ios-host-system.sh [<device-udid>] [<bundle-id>]
#
# Needs: the device on USB, unlocked, trusted, developer mode on; the sample app
# installed (scripts/e2e-ios-device.sh installs it); `reticle-device` built
# (cargo build --release --manifest-path reticle-device/Cargo.toml).
#
# It sends the app under test to the background (Home) and brings it back, pages the
# home screen and back, pulls down Notification Center, opens one icon's menu, steps
# the volume up and back down, and (RETICLE_E2E_LOCK=1 only) locks and unlocks. It
# dismisses nothing it did not raise: if a system modal is already up, the run
# stops and says so, because tapping someone else's alert is not this script's call.
# One exception: the Apple Account verification prompt iOS keeps raising on a test
# phone is answered "Not Now", since it carries no state anyone else waits on.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOST="${RETICLE_HOST:-$ROOT/reticle-host/.build/debug/ReticleHost}"
UDID="${1:-$(idevice_id -l 2>/dev/null | head -1)}"
BUNDLE="${2:-dev.reticle.sampleios}"
[ -x "$HOST" ] || { echo "build the host first: swift build --package-path reticle-host"; exit 1; }
[ -n "$UDID" ] || { echo "no device found (idevice_id -l empty)"; exit 1; }
SYS=("$HOST" system --target ios --serial "$UDID")
TMP="$(mktemp -d)"

fail() { echo "FAIL: $*" >&2; exit 1; }
expect() { # haystack needle label
  case "$1" in *"$2"*) echo "  ok: $3" ;; *) fail "$3 — expected '$2' in: $1" ;; esac
}

echo "== STATUS =="
OUT="$("${SYS[@]}" status)"; echo "$OUT"
expect "$OUT" "system: ready channel=host" "the tunnel and every service the channel needs are there"

echo "== OVERLAY (precondition) =="
OUT="$("${SYS[@]}" overlay)"; echo "$OUT"
case "$OUT" in
  *"Apple账户验证"*|*"Apple Account Verification"*)
    case "$OUT" in *'"以后"'*) LATER="以后" ;; *) LATER="Not Now" ;; esac
    for _ in 1 2 3; do # a first touch on the alert is sometimes only highlighted
      "${SYS[@]}" tap --label "$LATER"; sleep 1
      OUT="$("${SYS[@]}" overlay)"; echo "$OUT"
      case "$OUT" in *"overlay: none"*) break ;; esac
    done ;;
esac
case "$OUT" in
  *"overlay: none"*) echo "  ok: nothing is covering the screen" ;;
  *) fail "a system modal is already up; answer it on the phone (or with \`system tap --label\`) and rerun" ;;
esac

echo "== HOME =="
OUT="$("${SYS[@]}" home)"; echo "$OUT"
expect "$OUT" "dispatched via=home" "Home is dispatched"
# Home on a later home-screen page scrolls back to the first, which reads as a
# SpringBoard with no icons until it lands: wait for it rather than a fixed second.
for _ in 1 2 3 4 5; do sleep 1; OUT="$("${SYS[@]}" tree home 2>&1)" && break; done
echo "$OUT" | head -5
expect "$OUT" "process=com.apple.springboard" "SpringBoard is in front after Home"
expect "$OUT" "unrecognized:44" "the home screen reads as icons"
expect "$OUT" "read=walk" "the tree is walked on the session's subscription, not read from a new one's dumps"

icons() { "${SYS[@]}" tree home | grep 'unrecognized:44' | sed -E 's/ @\[.*//' | sort; }
size() { "${SYS[@]}" tree home | sed -nE '1,3s/.*@\[0,0 ([0-9]+)x([0-9]+)\].*/\1 \2/p' | head -1; }
read -r W H <<<"$(size)"
[ -n "${W:-}" ] || fail "the home screen reported no screen frame"

echo "== SWIPE =="
# Page the home screen and come back: the icons on screen change, then match again.
# A phone on its last page pages the other way.
PAGE="$(icons)"
OUT="$("${SYS[@]}" swipe --from "$((W * 9 / 10)),$((H / 2))" --to "$((W / 10)),$((H / 2))")"; echo "$OUT"
expect "$OUT" "dispatched via=swipe:" "a swipe is dispatched"
BACK=("$((W / 10)),$((H / 2))" "$((W * 9 / 10)),$((H / 2))")
if [ "$(icons)" = "$PAGE" ]; then
  "${SYS[@]}" swipe --from "$((W / 10)),$((H / 2))" --to "$((W * 9 / 10)),$((H / 2))" >/dev/null
  BACK=("$((W * 9 / 10)),$((H / 2))" "$((W / 10)),$((H / 2))")
fi
sleep 1
[ "$(icons)" != "$PAGE" ] && echo "  ok: the home screen paged" || fail "the icons did not change after a swipe either way"
"${SYS[@]}" swipe --from "${BACK[0]}" --to "${BACK[1]}" >/dev/null; sleep 1
[ "$(icons)" = "$PAGE" ] && echo "  ok: paging back shows the same icons" || fail "paging back did not return to the first page"
# From the top edge left of the notch: Notification Center, which Home puts away.
OUT="$("${SYS[@]}" swipe --from "$((W / 4)),0" --to "$((W / 4)),$((H * 2 / 3))")"; echo "$OUT"
sleep 1
OUT="$("${SYS[@]}" overlay)"; echo "$OUT" | head -4
case "$OUT" in *"overlay: none"*) fail "Notification Center did not come down" ;; *) echo "  ok: a top-edge swipe pulled a system layer over the screen" ;; esac
"${SYS[@]}" home >/dev/null; sleep 1
expect "$("${SYS[@]}" overlay)" "overlay: none" "Home put it away"
OUT="$("${SYS[@]}" swipe --from 5,5 --to "$((W + 50)),5" || true)"; echo "$OUT"
expect "$OUT" "outside the" "a swipe that leaves the screen is refused"

echo "== DRAG =="
# A hold is what a swipe lacks: held on an icon, the finger opens the icon's menu
# (a SpringBoard layer with no icons). It moves a few points only, so nothing is
# picked up and the layout is untouched; Home closes the menu.
read -r IX IY IW IH <<<"$("${SYS[@]}" tree home | grep -m1 'unrecognized:44.*@\[' | sed -E 's/.*@\[([0-9]+),([0-9]+) ([0-9]+)x([0-9]+)\].*/\1 \2 \3 \4/')"
CX=$((IX + IW / 2)); CY=$((IY + IH / 3))
OUT="$("${SYS[@]}" drag --from "$CX,$CY" --to "$CX,$((CY + 8))" --hold 700 --duration 100)"; echo "$OUT"
expect "$OUT" "dispatched via=drag:" "a drag is dispatched"
sleep 1
OUT="$("${SYS[@]}" overlay)"; echo "$OUT" | head -6
case "$OUT" in *"overlay: none"*) fail "holding on an icon opened nothing" ;; *) echo "  ok: the hold reached the icon as a long press" ;; esac
"${SYS[@]}" home >/dev/null; sleep 1
expect "$("${SYS[@]}" overlay)" "overlay: none" "Home closed the menu"

echo "== BUTTONS =="
# The volume HUD is a SpringBoard element whose value is the level: up, then down,
# lands back where it was.
vol() { "${SYS[@]}" tree home | sed -nE 's/.*value=([0-9]+%).*/\1/p' | head -1; }
OUT="$("${SYS[@]}" button volume-up)"; echo "$OUT"
expect "$OUT" "dispatched via=button:volume-up" "volume-up is dispatched"
UP="$(vol)"
"${SYS[@]}" button volume-down >/dev/null
DOWN="$(vol)"; echo "volume: $UP after up, $DOWN after down"
[ -n "$UP" ] && [ -n "$DOWN" ] && [ "$UP" != "$DOWN" ] && echo "  ok: the volume keys move the HUD's level" \
  || fail "the volume HUD did not show two different levels ($UP / $DOWN)"
OUT="$("${SYS[@]}" button reticle-no-such-button)"; echo "$OUT"
expect "$OUT" "refused via=button:reticle-no-such-button" "an unknown button is refused"
expect "$OUT" "volume-up" "the refusal lists the buttons that exist"

echo "== REFUSALS =="
OUT="$("${SYS[@]}" tap --label "reticle-no-such-control")"; echo "$OUT"
expect "$OUT" "refused via=label:reticle-no-such-control" "a missing label is refused, not dispatched"
OUT="$("${SYS[@]}" tree "$BUNDLE" 2>&1 || true)"; echo "$OUT"
expect "$OUT" "is not in front" "an app that is not in front is refused with what is"

echo "== ACTIVATE =="
OUT="$("${SYS[@]}" activate --package "$BUNDLE")"; echo "$OUT"
expect "$OUT" "dispatched via=activate process=$BUNDLE changed=yes" "the app comes back to the front"
OUT="$("${SYS[@]}" tree "$BUNDLE")"; echo "$OUT" | head -5
expect "$OUT" "channel=system-host process=$BUNDLE" "the app's own tree is read by name"

echo "== TAP LANDS =="
# The session's first touch, on a control whose effect can be read: the SwiftUI
# screen's "Sign In" bumps "Taps: N". A dispatched tap the app never received
# fails here. Skipped when the sample app is on another screen.
BUTTON="$("${SYS[@]}" tree "$BUNDLE" | grep 'id=login.signIn' || true)"
taps() { "${SYS[@]}" tree "$BUNDLE" | sed -nE 's/.*id=swiftui.status "Taps: ([0-9]+).*/\1/p'; }
if [ -z "$BUTTON" ] || [ -z "$(taps)" ]; then
  echo "  skip: login.signIn / swiftui.status is not on screen"
else
  read -r BX BY BW BH <<<"$(echo "$BUTTON" | sed -E 's/.*@\[([0-9]+),([0-9]+) ([0-9]+)x([0-9]+)\].*/\1 \2 \3 \4/')"
  BEFORE="$(taps)"
  OUT="$("${SYS[@]}" tap --point "$((BX + BW / 2)),$((BY + BH / 2))")"; echo "$OUT"
  sleep 1
  AFTER="$(taps)"; echo "Taps: $BEFORE -> $AFTER"
  [ "$AFTER" = "$((BEFORE + 1))" ] && echo "  ok: the tap reached the app exactly once" \
    || fail "Sign In counted $BEFORE -> $AFTER; the tap was dispatched but did not land once"
fi

echo "== POINT TAP =="
# The app's top-left corner holds no control in any scenario; the point is that a
# coordinate tap is dispatched and its before/after comparison is reported.
OUT="$("${SYS[@]}" tap --point 5,5)"; echo "$OUT"
expect "$OUT" "dispatched via=point:5,5" "a coordinate tap is dispatched"
OUT="$("${SYS[@]}" tap --point 5000,5 || true)"; echo "$OUT"
expect "$OUT" "outside the" "an off-screen coordinate is refused"

echo "== PASTE TYPE =="
# Needs the sample app's SwiftUI screen (it carries a text field); skipped otherwise.
FIELD="$("${SYS[@]}" tree "$BUNDLE" | grep 'id=swiftui.nickname' || true)"
if [ -z "$FIELD" ]; then
  echo "  skip: swiftui.nickname is not on screen"
else
  # Focus the field at its right edge, so the caret lands at the end.
  read -r FX FY FW FH <<<"$(echo "$FIELD" | sed -E 's/.*@\[([0-9]+),([0-9]+) ([0-9]+)x([0-9]+)\].*/\1 \2 \3 \4/')"
  "${SYS[@]}" tap --point "$((FX + FW - 8)),$((FY + FH / 2))" >/dev/null
  OUT="$("${SYS[@]}" type --text "e2e✓")"; echo "$OUT"
  expect "$OUT" "dispatched via=paste" "the text is pasted"
  expect "$OUT" "after=\"" "what landed is read back from the field"
  expect "$OUT" "e2e✓\"" "the pasted text is in the field"
  expect "$OUT" "pasteboard=restored" "the user's pasteboard is put back"
fi

echo "== SCREENSHOT =="
OUT="$("${SYS[@]}" screenshot --out "$TMP/shot.png")"; echo "$OUT"
expect "$OUT" "via=system-host:display" "the picture names its source"
file "$TMP/shot.png" | grep -q "PNG image" || fail "not a PNG"

echo "== LOCK =="
# Lock, wake, and swipe up to unlock. Opt-in (RETICLE_E2E_LOCK=1) on a phone you
# know has no passcode: one with a passcode is left locked, and unlocking it is not
# this script's call. Measured on iOS 27.0.1: lockdown's PasswordProtected read
# "false" on a phone whose next wake still asked for its 6-digit passcode, so the
# script cannot decide this for you.
if [ "${RETICLE_E2E_LOCK:-}" != "1" ]; then
  echo "  skip: set RETICLE_E2E_LOCK=1 on a phone with no passcode"
else
  "${SYS[@]}" home >/dev/null; sleep 1
  OUT="$("${SYS[@]}" button lock)"; echo "$OUT"
  expect "$OUT" "dispatched via=button:lock" "lock is dispatched"
  sleep 1.5
  OUT="$("${SYS[@]}" tree home 2>&1 || true)"; echo "$OUT" | head -3
  expect "$OUT" "system modal is covering" "the lock screen replaced the home screen"
  "${SYS[@]}" button lock >/dev/null; sleep 1.5
  "${SYS[@]}" swipe --from "$((W / 2)),$((H - 4))" --to "$((W / 2)),$((H / 3))" >/dev/null; sleep 1.5
  OUT="$("${SYS[@]}" tree home)"; echo "$OUT" | head -3
  expect "$OUT" "unrecognized:44" "woken and unlocked: the home screen is back"
fi

echo "== STOP =="
OUT="$("${SYS[@]}" stop)"; echo "$OUT"
expect "$OUT" "resident session for $UDID ended" "the commands above ran in one resident session"
OUT="$("${SYS[@]}" stop)"; echo "$OUT"
expect "$OUT" "nothing was running" "stopping twice is not an error"

echo "== OK =="
