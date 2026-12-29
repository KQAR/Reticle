package dev.reticle.cli

import dev.reticle.cli.platform.DeviceController
import dev.reticle.core.PortMap
import dev.reticle.core.RuntimeInfo
import kotlinx.serialization.json.JsonObject

/**
 * Session-scoped record of the `adb forward`s the helper set up, so they can be
 * torn down when the helper exits. Forwards live on the (persistent) adb server,
 * which outlives the helper process, so without this they leak — one per distinct
 * package driven — and pile up across sessions. Idempotent per host port (the
 * port is derived deterministically from the package, so re-driving the same app
 * reuses one forward).
 *
 * The registry is also a cache: forwards live on the adb server, so once one is
 * recorded, later [runtimeClientFor] calls for the same (serial, hostPort ->
 * devicePort) skip the `adb forward` fork entirely. That fork is on the hot
 * path — the tap-confirm settle loop and the type read-back each build a fresh
 * client per poll — so one `act type` used to pay it 6-8 times. A recorded
 * forward that was killed externally is not fatal: [RuntimeClient] re-runs
 * [RuntimeClient.setUpForward] once when a connection is refused.
 *
 * Cleanup runs both after the RPC loop and from a JVM shutdown hook (its own
 * thread), so access is synchronized and cleanup is idempotent — the second
 * call finds an empty registry and does nothing.
 */
internal object ForwardRegistry {
    private data class Key(val serial: String?, val hostPort: Int)

    private data class Entry(val device: DeviceController, val devicePort: Int)

    private val forwards = LinkedHashMap<Key, Entry>()

    /** Whether hostPort -> devicePort is already forwarded on [device]'s serial. */
    @Synchronized
    fun has(device: DeviceController, hostPort: Int, devicePort: Int): Boolean =
        forwards[Key(device.serialOrNull, hostPort)]?.devicePort == devicePort

    @Synchronized
    fun record(device: DeviceController, hostPort: Int, devicePort: Int) {
        forwards[Key(device.serialOrNull, hostPort)] = Entry(device, devicePort)
    }

    /** Best-effort removal of every forward set up this session. */
    @Synchronized
    fun cleanup() {
        for ((key, entry) in forwards) {
            runCatching { entry.device.removeForward(key.hostPort) }
        }
        forwards.clear()
    }
}

/**
 * The HOST side of the forward, per (serial, package) rather than equal to the
 * device port.
 *
 * The device port has to be the package's (the agent binds it), but the host
 * port is one namespace shared by every session on this machine. When it was the
 * device port, two sessions driving the same app on two devices both forwarded
 * `tcp:P`, and adb silently rebound it to whichever came last — the first
 * session then read the OTHER device while `/runtime` still answered healthy for
 * the right package. Its own range, too: an iOS simulator's agent binds the
 * host's loopback inside [PortMap]'s range.
 */
internal fun hostPortFor(serial: String?, pkg: String): Int =
    HOST_PORT_BASE + (PortMap.derivePort("${serial.orEmpty()}/$pkg") - PortMap.BASE_PORT)

/** Base of the host-side forward range, [HOST_PORT_BASE, HOST_PORT_BASE + PortMap.RANGE). */
internal const val HOST_PORT_BASE = 18765

/**
 * Whether the runtime that answered is the one running on the device this call
 * targets.
 *
 * The package check alone cannot tell: two sessions driving the SAME package on
 * two devices answer with the same name, and a host port forwarded to one device
 * can end up reaching the other (`adb forward` rebinds a host port to whichever
 * device asked last). Every reading then comes from the wrong phone while the
 * runtime reads healthy. The pid can tell: the process that answered must be the
 * one `pidof` finds on THIS device.
 *
 * Verified once per (serial, host port) and re-checked only when the answering
 * pid changes, so the steady state costs no adb call — a rebound forward always
 * shows up as a different pid.
 */
internal object RuntimeIdentity {
    private val verified = java.util.concurrent.ConcurrentHashMap<Pair<String?, Int>, Int>()

    /** Null when [info] came from [device]'s own process; otherwise why not. */
    fun mismatch(device: DeviceController, hostPort: Int, info: RuntimeInfo): String? {
        val key = device.serialOrNull to hostPort
        if (verified[key] == info.pid) return null
        val local = device.pidOf(info.processName)
        if (local == info.pid) {
            verified[key] = info.pid
            return null
        }
        val target = device.serialOrNull?.let { "device $it" } ?: "the target device"
        val here = local?.let { "pid $it" } ?: "not running"
        return "port conflict: host port $hostPort is answered by '${info.processName}' pid ${info.pid}, " +
            "but on $target that process is $here. The forward reaches ANOTHER device's app " +
            "(is another session driving '${info.packageName}' on a different device?)"
    }

    /** Forget every verification; for tests, where the map is process-global. */
    fun clear() = verified.clear()
}

/** Runtime connection helpers shared by helper RPC command handlers. */
internal fun runtimeClientFor(
    device: DeviceController,
    pkg: String,
    params: JsonObject,
): RuntimeClient {
    val devicePort = params.intOrNull("port") ?: PortMap.derivePort(pkg)
    val hostPort = params.intOrNull("hostPort") ?: hostPortFor(device.serialOrNull, pkg)
    return RuntimeClient(device, hostPort, devicePort).also {
        // Consult the registry before forking `adb forward`: the forward is
        // already up when a client for the same mapping was built earlier in
        // this session. See [ForwardRegistry] for why this matters and how a
        // stale entry self-heals.
        if (!ForwardRegistry.has(device, hostPort, devicePort)) {
            it.setUpForward()
            ForwardRegistry.record(device, hostPort, devicePort)
        }
    }
}

internal fun assertHealthy(client: RuntimeClient, pkg: String) {
    when (val h = client.probe()) {
        is RuntimeHealth.Healthy -> {
            if (h.info.packageName != pkg) {
                throw CliError("port conflict: served by '${h.info.packageName}', not '$pkg'")
            }
            RuntimeIdentity.mismatch(client.adb, client.hostPort, h.info)?.let { throw CliError(it) }
        }
        is RuntimeHealth.Unreachable ->
            throw CliError("no Reticle runtime for '$pkg' (connection refused). Inject or launch first.")
        is RuntimeHealth.Unresponsive ->
            throw CliError("runtime for '$pkg' connected but did not respond (${h.detail})")
        is RuntimeHealth.Foreign ->
            throw CliError("port answered but not as a Reticle runtime (${h.sample})")
    }
}

/**
 * Poll /runtime until the agent for [pkg] answers healthy, else throw.
 *
 * The budget is a wall-clock deadline, not an attempt count: a probe against an
 * [RuntimeHealth.Unresponsive] port burns its whole read timeout per attempt,
 * so a fixed count of them stretched to minutes of wall clock while a healthy
 * port used the same count in ten seconds. The clock and sleep are injected so
 * the deadline is testable without waiting it out.
 */
internal fun awaitRuntime(
    client: RuntimeClient,
    pkg: String,
    timeoutMs: Long = 15_000L,
    nowMs: () -> Long = System::currentTimeMillis,
    sleep: (Long) -> Unit = { Thread.sleep(it) },
): RuntimeInfo {
    val deadline = nowMs() + timeoutMs
    var last: RuntimeHealth? = null
    while (nowMs() < deadline) {
        val health = client.probe()
        last = health
        if (health is RuntimeHealth.Healthy && health.info.packageName == pkg) return health.info
        sleep(250)
    }
    throw CliError(
        "timed out after ${timeoutMs}ms waiting for the runtime of '$pkg' to come up after inject" +
            " (last probe: ${describeHealth(last)})"
    )
}

/** The last-observed probe state, phrased for the awaitRuntime timeout error. */
private fun describeHealth(health: RuntimeHealth?): String = when (health) {
    null -> "never probed"
    is RuntimeHealth.Healthy -> "healthy, but serving '${health.info.packageName}'"
    is RuntimeHealth.Unreachable -> "unreachable (connection refused)"
    is RuntimeHealth.Unresponsive -> "unresponsive (${health.detail})"
    is RuntimeHealth.Foreign -> "foreign server (${health.sample})"
}
