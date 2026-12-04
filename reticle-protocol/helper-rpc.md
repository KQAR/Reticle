# Helper RPC contract

The contract between a **non-JVM host** (the Swift host) and the **Kotlin Android
helper** (`reticle helper`). The helper is today's Android host layer (adb + JDWP
injector + input) kept in Kotlin and driven across a process boundary; see
`docs/roadmap.md` → Decisions of record, "Swift host + per-platform helpers".

This lives in `reticle-protocol/` because it is a cross-language contract, exactly
like the wire protocol (`snapshot.schema.json`). The payloads that carry UI trees
(`snapshot` / `semantics` / `compact`) are the same shapes that schema defines.

The daemon event bus is a separate contract: `reticle serve` exposes localhost
REST/SSE and persists `events.jsonl` session timelines. See `events.md` for that
surface. When `serve --helper-broker` is enabled, the daemon also exposes a
thin HTTP wrapper around this same helper RPC; that wrapper does not add helper
methods or change the JSONL stdio contract below.

The helper ships as the no-JDK native `reticle-helper` (GraalVM native-image).
**Build note:** the helper talks to the in-app loopback server over HTTP
(`java.net.URL`), and native-image disables URL protocols by default — the build
must pass `--enable-url-protocols=http` or every device call fails with "URL
protocol http … not enabled" (the `:reticle-helper:nativeHelper` task does this).

## Where this contract sits in the host

The Swift host does **not** call these method names from its command code. It calls
the typed `HostBackend` interface (one method per capability), and `AndroidBackend`
is the single adapter that turns a typed request into the envelope below and the
reply back into a typed result. So this document describes one backend's transport,
not the host's internal interface — a distinction worth keeping, because the iOS
backend implements the same capabilities with no wire at all, and used to have to
speak this one to be callable.

## Transport

- The host spawns `reticle helper` **once** and keeps it alive for the session
  (it is a resident RPC service, not fork-per-call — high-frequency calls like
  forward/screencap/input must not pay process-startup cost).
- **Framing: newline-delimited JSON (JSONL).** One request object per line on the
  helper's stdin; one response object per line on its stdout.
- **stdout is protocol-only.** All diagnostics go to stderr. The host can parse
  stdout as a clean JSONL stream.
- Closing the helper's stdin ends its loop (clean shutdown).
- **Default hot path: the per-device helper daemon.** One-shot commands connect
  to `~/.reticle/helperd/<serial|default>.sock` (a Unix-domain socket carrying
  this same JSONL envelope, one frame per line), fork-execing
  `reticle helper-daemon` on first use and waiting ≤5s for the socket. The
  daemon keeps one resident helper alive, answers two control methods itself —
  `helperd/info` (version + helper path/mtime, used to restart a stale daemon
  after a CLI upgrade or helper rebuild) and `helperd/shutdown` — and exits
  after 600s idle (override: `RETICLE_HELPERD_IDLE`), unlinking its socket.
  Opt out with `--no-daemon` / `RETICLE_NO_DAEMON=1`; any bring-up failure
  falls back to a command-owned helper spawn.
- The Swift daemon can also broker the same calls through `POST /helper/rpc`
  when `reticle serve --helper-broker` is enabled; one-shot commands opt in
  with `--use-daemon` or `RETICLE_USE_DAEMON=1` (this takes precedence over
  the socket hot path). The broker forwards ONLY the methods in the table below
  — it is the one place a caller-supplied string reaches the helper process, so
  anything else is refused with a 400 naming it rather than handed on. The Swift
  side of that gate is `HelperMethod`, which a contract test checks against this
  very table.

## Envelope

Request:

```json
{ "id": 1, "method": "inject", "params": { "package": "com.example.app" } }
```

Response (success):

```json
{ "id": 1, "ok": true, "result": { ... } }
```

Response (failure):

```json
{ "id": 1, "ok": false, "error": "human-readable message" }
```

- `id` is an integer the host chooses; the helper echoes it so responses can be
  correlated. A malformed request line is answered with `id: -1`.
- An unknown method, missing params, or any thrown error becomes an `ok: false`
  response — **the loop never dies on a bad call** (verified: a bad call between
  two good ones does not disturb them).
- Selector misses are returned as ordinary `ok: false` responses, but the
  `error` string includes same-kind candidates from the current snapshot when
  available (test ids, resource ids, DOM CSS selectors, or refs).

The user-facing Swift host also exposes a CLI-level `--json` mode for
helper-backed commands. That mode is a separate stdout envelope designed for
scripts and agents: success is `{ "ok": true, "data": ... }`, failure is
`{ "ok": false, "error": ... }`. It wraps the helper result after the RPC call;
it does not change this helper stdio contract.

## Methods

Common optional params on device methods: `serial`, `port`, `hostPort` (the host
end of the forward; defaults to a port derived from serial + package, never the
device port). Selector
params (where noted): `testId`, `resourceId`, `css` (WebView DOM selector),
`ref`, `point` ("x,y"), `region`, `alias` + `aliasEntry`. The `@N` alias cache
is the HOST's (`ui outline` renders and writes it there). A `tap --alias` never
reaches the helper: the host re-finds the entry in a `snapshot` itself
(`AliasMatch`). For the helper-run gestures (`type`) the host sends the cached
entry as `aliasEntry` (the cache-entry object: `ref`, `role`, `label?`, `frame`,
`testId?`, `resourceId?`, `css?`, …); an `alias` arriving without one is refused.
Either side re-resolves the entry against the live tree before use (matched by
the entry's selector — `css` structurally, since the cache holds a shortened
handle — then label+role, nearest-to-cached-frame on ties) so a relayout between
`ui outline` and `act` does not land on stale coordinates; the cached frame is
used when the node is gone or the runtime is unreachable, and the result's
`source` says which path was taken (`outline:@N->live` vs cached frame).

**Who runs `act` (#326).** The host orchestrates every gesture and the envelope
around it — `--verify`, the action trace, the Toast Queue watch — over the
capture and input primitives below. `wait`, `tap`, `swipe`, `drag` and
`hide-keyboard` never reach the helper's `act`; `scroll-to`, `wheel` and `type`
still run there, and the host sends them WITHOUT any envelope key (`verify*`,
`trace*`, `noToastProbe`), so the helper's `act` returns the bare gesture result.

| Method | Params | Result |
| --- | --- | --- |
| `ping` | — | `{ "pong": true, "version": "<cli version>" }` |
| `decodeSnapshot` | `snapshot` (path) | `{ "nodeCount", "rootRef" }` — decodes a snapshot file with no device. CI's smoke for kotlinx-serialization under native-image; the host never calls it |
| `listDevices` | — | `{ "devices": [ { "serial", "state" }, ... ] }` |
| `deviceFacts` | `serial?`, `props` (system property names) | `{ "props": { "<name>": "<value or empty>" }, "httpProxy": "<raw global http_proxy>", "connectivity": "<raw dumpsys connectivity lines: the active default network, and every network agent whose link properties carry an HttpProxy>" }` — raw readings for `doctor`; the host interprets them |
| `status` | `package?` | `{ "devices": [...], ["package", "running", "pid", "runtime"] }` — `runtime` ∈ `healthy`/`conflict`/`unreachable`/`unresponsive`/`foreign` |
| `inject` | `package` (req), `payloadDex?`, `restartUnderDebugger?` (mark the app as being debugged so AMS relaxes the input-dispatch ANR during the JDWP suspension — **force-stops and relaunches the target**, so it is opt-in) | `{ "pid", "packageName", "port", "agentVersion", "reportedPort" }` |
| `launch` | `package` (req) | `{ "pid", "packageName", "port", "agentVersion" }` — monkey-launches a LINKED app and waits for its runtime |
| `uiReport` | `package` (req) | `{ "nodeCount", "compactItemCount", "semanticNodeCount", "snapshot": <Snapshot>, "semantics": <SemanticTree>, "compact": <CompactObservation> }` |
| `snapshot` | `package` (req), `probe?` (default `true`: the `/runtime` health + pid identity check `uiReport` does; a polling loop passes `false` after its first fetch), `screenshotPath?` (also fetch the agent's `/screenshot` and write it to this path — host and helper share a machine) | `{ "snapshot": <Snapshot> }`, plus `"screenshot": bool` when `screenshotPath` was given (false = no picture could be taken; the snapshot still stands) — the agent's `/snapshot` body forwarded as-is, not decoded by the helper. The host's own loops (`act wait`, a tap's settle confirm, `--verify`) poll this and judge in Swift; a trace side is one call with `screenshotPath` |
| `input` | `kind` (req): `tap` (`x`, `y`), `swipe` / `drag` (`from`, `to` as "x,y", `durationMs?` — 300 / 1000), `text` (`text`, `perCharDelayMs?`), `keyevent` (`keys`: array of key codes), `paste` | `{ "ok": bool, "stderr"? }` — one `adb shell input`, nothing decided. The ASCII check and shell escaping of `text` stay here (device I/O) |
| `toastWatch` | `op: "start"`, `package` → `{ "token" }`; `op: "stop"`, `token` → `{ "toasts": [ { "summary", "kind", "duration?" } ] }` | The Toast Queue watch an action is wrapped in (a text toast is in no window of the app). The sampling thread and dumpsys parsing stay in the helper. A token not stopped within 60s is reaped — the helper is shared across commands — and `stop` of an unknown token is an empty list |
| `hideKeyboard` | `package` (req) | `{ "gesture": "hideKeyboard", "via", "wasVisible"?, "keyboardVisible"? }` — agent IMM first; `KEYCODE_ESCAPE` when the agent is unreachable (`via` says so, and the state is then unknown) |
| `act` | `gesture` (`scroll-to` / `wheel` / `type` — every other gesture runs in the host), `package` (req); selector or `alias` + `aliasEntry`; scroll-to: `container?`, `direction?`, `maxSwipes?`; wheel: `to` (a value) or `toIndex`; type: `text`, `submit?` (perform the focused field's IME editor action after typing — agent `/editor-action` preferred, `KEYCODE_ENTER` fallback), `clear?`, `typeDelayMs?` | `{ "gesture", ... }` — the bare gesture result; the host adds `verify`, `trace` and any `toast*` fields. type with `submit` adds `"submit": { "via", "action?" }`. Host `act batch --file` hands each step to the same host orchestration; it is not a separate helper method — step keys are these protocol field names (so `resourceId`, `ref`, `point`, `alias`, `region` all work in steps). |
| `mutate` | `package` (req), `property`, `value`, selector | `{ "applied", "ref", "previousValue" }` |
| `logs` | `package` (req) | `{ "entries": [ { "level", "message" }, ... ] }` (app-authored runtime logs) |
| `logcat` | `serial?` | `{ "lines": [ "<agent logcat>", ... ] }` (process-wide; works without a runtime) |
| `screenshot` | `package?` | `{ "via", "pngBase64" }` — agent `/screenshot` if reachable, else `adb screencap` |
| `proxyStatus` | `serial?` | `{ "httpProxy": "<host:port>" }` or empty when unset |
| `proxySet` | `serial?`, either `host` + `port` or raw `value` | `{ "previous", "current" }` — configures Android global `http_proxy`; `127.0.0.1:<port>` also creates `adb reverse tcp:<port> tcp:<port>` |
| `proxyClear` | `serial?`, `port?` | `{ "previous", "current": "" }` — clears Android global `http_proxy` and removes the matching adb reverse when `port` is supplied |
| `proxyInstallCa` | `serial?`, `path`, `name?` | `{ "path", "name", "started", "message" }` — pushes a DER CA certificate to device Downloads and opens Android Security settings for user-confirmed installation |

### Notes that bit us in the spike

- **`payloadDex` must be explicit.** The helper resolves the injectable dex
  cwd-relative by default, which breaks when the host spawns it from another
  directory. Pass `payloadDex` (an absolute path) on `inject`; the helper applies
  it via the `reticle.payloadDex` system property, which
  `Injector.locatePayloadDex` honors first. (Env `RETICLE_PAYLOAD_DEX` also works
  but a spawned child may not inherit the intended value.)
- **`inject` waits for liveness.** It does not return when the JDWP invoke
  finishes — it forwards a port and polls `/runtime` until the agent answers
  healthy (or times out with a clear error). So a successful `inject` result means
  the runtime is actually up.
- **`uiReport` returns finished trees.** Current agents capture one `/report` and
  derive `SemanticTree` / `CompactObservation` from that exact snapshot; the
  helper forwards the finished JSON and the host writes it to `snapshot.json` /
  `semantics.json` / `compact.json`.
- **The action trace is the host's.** `--trace-output` (or the automatic session
  trace) is written by the host's `ActionTraceWriter` — the iOS writer — from two
  `snapshot` calls with `screenshotPath`, under `<traceOutput>/<actionId>/`. A tap
  reuses the pre-action capture as its first resolution, so tracing costs it no
  extra read. The helper never sees `traceOutput`.
- **`proxySet` is host-owned device configuration.** The helper only applies the
  Android setting and optional `adb reverse`; it does not inspect traffic. The
  Swift daemon owns the actual proxy listener and restores the prior value on
  shutdown.
- **`proxyInstallCa` cannot silently trust a CA.** Android 11+ requires CA
  certificates to be installed from Settings by the user. The helper only pushes
  the file and opens the official security settings screen.

## Coverage

The Swift host (`reticle-host/`) now reaches functional parity with the Kotlin
CLI's one-shot command surface through these methods: device control
(status/inject/launch), evidence (uiReport/screenshot/logs/logcat), and
action (act/mutate), plus the primitives the host orchestrates `act` over
(`snapshot`, `input`, `toastWatch`, `hideKeyboard`). `screenshot` crosses as
base64 (`pngBase64`); a trace's screenshots go to a file (`snapshot.screenshotPath`). There is
no render method: every `ui <view>` (including `outline` and its alias cache)
renders in the host from a snapshot file or a `uiReport` capture.

Not yet exposed (add a method + a `Helper.dispatch` branch when needed): a
streaming/long-poll `logs --follow`, and any future `act` gestures beyond
tap/swipe/drag/type (e.g. multi-touch pinch, still unimplemented in the backend).
