package dev.reticle.cli

import dev.reticle.core.ReticleJson
import dev.reticle.core.Snapshot
import java.io.File
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put

/**
 * Long-lived stdio RPC server — the Kotlin Android helper a non-JVM host (the
 * planned Swift host) drives across a process boundary. See the roadmap section
 * "Direction: Swift host + per-platform helpers".
 *
 * Protocol: newline-delimited JSON (JSONL), one request per line on stdin, one
 * response per line on stdout. This is deliberately a LONG-LIVED loop, not
 * fork-per-call: the host spawns one helper and reuses it for the whole session,
 * which is what makes high-frequency calls (forward/screencap/input) affordable.
 *
 *   request : {"id": <int>, "method": "<name>", "params": { ... }}
 *   response: {"id": <int>, "ok": true,  "result": { ... }}
 *           | {"id": <int>, "ok": false, "error": "<message>"}
 *
 * Discipline: stdout carries ONLY protocol JSON (so the host can parse it as a
 * clean stream); everything diagnostic goes to stderr. A malformed or unknown
 * request is answered with an error response, never a crash — one bad call must
 * not take the helper down mid-session.
 *
 * This is the spike surface: ping (proves the pipe, no device), listDevices
 * (proves we reach real adb across the boundary), inject and uiReport (the real
 * high-value paths). It drives `Adb` / `Injector` / `RuntimeClient` directly —
 * the helper is the Android host layer behind an RPC seam, and Android is the
 * only platform it will ever serve (iOS is native in the Swift host).
 */
object Helper {

    fun serve() {
        val out = System.out.bufferedWriter()
        // The helper's lifecycle lines (ready / stdin closed) flow straight to the
        // host's stderr, so they print on EVERY command and bracket otherwise-clean
        // output. They're spawn diagnostics, not user-facing — gate them behind
        // RETICLE_DEBUG. Real errors still surface as `ok:false` RPC responses.
        val debug = System.getenv("RETICLE_DEBUG") == "1"
        if (debug) System.err.println("reticle-helper: ready (JSONL stdio RPC)")
        // The forwards must not leak when the exit is anything but a clean stdin
        // EOF — a SIGTERM from the host, or an IOException escaping the loop
        // (broken pipe on out.flush), skips the cleanup below and leaves every
        // forward of the session on the resident adb server. The hook covers
        // those paths; cleanup() is idempotent, so both may run.
        Runtime.getRuntime().addShutdownHook(Thread { ForwardRegistry.cleanup() })
        generateSequence(::readLine).forEach { line ->
            if (line.isBlank()) return@forEach
            val response = handleLine(line)
            synchronized(out) {
                out.write(response)
                out.write("\n")
                out.flush()
            }
        }
        // Tear down the adb forwards we set up this session; they otherwise
        // outlive the helper on the persistent adb server.
        ForwardRegistry.cleanup()
        if (debug) System.err.println("reticle-helper: stdin closed, exiting")
    }

    internal fun handleLine(line: String): String {
        // Parse the envelope defensively: a bad line gets an error response with
        // id=-1 rather than crashing the loop.
        val request = runCatching {
            ReticleJson.compact.parseToJsonElement(line).jsonObject
        }.getOrNull() ?: return errorResponse(-1, "malformed request JSON")

        // Field extraction must be as defensive as the parse: `.jsonPrimitive`/
        // `.int`/`.jsonObject` throw on type mismatches, and anything thrown here
        // would escape serve()'s loop and kill the long-lived process.
        val id = (request["id"] as? JsonPrimitive)?.intOrNull ?: -1
        val method = (request["method"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?: return errorResponse(id, "missing 'method'")
        val params = when (val p = request["params"]) {
            null -> JsonObject(emptyMap())
            is JsonObject -> p
            else -> return errorResponse(id, "'params' must be an object")
        }

        return try {
            okResponse(id, dispatch(method, params))
        } catch (e: Throwable) {
            errorResponse(id, e.message ?: e.javaClass.simpleName)
        }
    }

    /**
     * The implementation half of the wire contract in `reticle-protocol/helper-rpc.md`.
     *
     * That contract exists in three places: the markdown (the authority), the Swift
     * host's `HelperMethod` enum (the caller's view), and this `when` (what actually
     * answers). The first two check each other in `HelperMethodContractTests`; this
     * one was checked by nothing, so a method documented and declared but never
     * implemented here surfaced as `unknown method '<name>'` at runtime, on a device
     * — which CI does not have. `HelperRpcContractTest` reads the branches of this
     * `when` straight out of the source and compares them to the markdown, so the
     * gap now fails a build. Keep the branches one-per-line string literals; that is
     * what the test parses.
     */
    private fun dispatch(method: String, params: JsonObject): JsonElement = when (method) {
        "ping" -> buildJsonObject { put("pong", true); put("version", RETICLE_VERSION) }
        "decodeSnapshot" -> decodeSnapshot(params)
        "listDevices" -> HelperDeviceCommands.listDevices()
        "deviceFacts" -> HelperDeviceCommands.deviceFacts(params)
        "status" -> HelperDeviceCommands.status(params)
        "inject" -> HelperDeviceCommands.inject(params)
        "launch" -> HelperDeviceCommands.launch(params)
        "uiReport" -> HelperDeviceCommands.uiReport(params)
        "snapshot" -> HelperDeviceCommands.snapshot(params)
        "input" -> HelperDeviceCommands.input(params)
        "toastWatch" -> HelperDeviceCommands.toastWatch(params)
        "hideKeyboard" -> HelperDeviceCommands.hideKeyboard(params)
        "editorAction" -> HelperDeviceCommands.editorAction(params)
        "setClipboard" -> HelperDeviceCommands.setClipboard(params)
        "mutate" -> HelperDeviceCommands.mutate(params)
        "logs" -> HelperDeviceCommands.logs(params)
        "logcat" -> HelperDeviceCommands.logcat(params)
        "screenshot" -> HelperDeviceCommands.screenshot(params)
        "proxyStatus" -> HelperProxyCommands.status(params)
        "proxySet" -> HelperProxyCommands.set(params)
        "proxyClear" -> HelperProxyCommands.clear(params)
        "proxyInstallCa" -> HelperProxyCommands.installCa(params)
        else -> throw CliError("unknown method '$method'")
    }

    /**
     * CI's native-image smoke: decode a snapshot file with no device. Every other
     * method that deserializes (uiReport) needs adb, and kotlinx-serialization
     * under native-image (enums, the polymorphic MetadataValue) is the path most
     * likely to break in the native binary while the JVM tests stay green.
     */
    private fun decodeSnapshot(params: JsonObject): JsonElement {
        val path = params.str("snapshot") ?: throw CliError("decodeSnapshot needs `snapshot` (a file path)")
        val snapshot = ReticleJson.instance.decodeFromString(Snapshot.serializer(), File(path).readText())
        return buildJsonObject { put("nodeCount", snapshot.nodes.size); put("rootRef", snapshot.rootRef) }
    }
}
