import Foundation

/// `doctor`'s per-device checkup for one online Android device: what it is (maker,
/// model, Android version, vendor ROM) and the findings Reticle can stand behind,
/// each with the repair for THAT ROM.
///
/// A finding needs evidence: measured on a device, or stated by Pinky's docs
/// (github.com/DIYgod/pinky — the design reference for per-brand checkups). A ROM
/// with no measured quirk gets the generic repair, never a guessed menu path.
/// The helper only reads (`deviceFacts`); everything here is interpretation.
struct AndroidDeviceCheckup: Equatable {
    struct Finding: Equatable {
        var id: String
        /// `observed`: read off the device. `unchecked`: a requirement of this ROM
        /// that adb cannot read, so doctor can only name it.
        var kind: String
        var evidence: String
        var fix: String

        var jsonObject: [String: Any] { ["id": id, "kind": kind, "evidence": evidence, "fix": fix] }
    }

    static let props = [
        "ro.product.manufacturer", "ro.product.model",
        "ro.build.version.release", "ro.build.version.sdk",
        // ColorOS (measured on ColorOS 15: `V15.0.2`).
        "ro.build.version.oplusrom",
        // HyperOS / MIUI — how Pinky tells them apart from AOSP builds on Xiaomi hardware.
        "ro.mi.os.version.name", "ro.miui.ui.version.name",
    ]

    var manufacturer: String
    var model: String
    var android: String
    var sdk: String
    var rom: String?
    var findings: [Finding] = []

    var summary: String {
        "\(manufacturer) \(model) · Android \(android) (SDK \(sdk))" + (rom.map { " · \($0)" } ?? "")
    }

    var jsonObject: [String: Any] {
        var o: [String: Any] = ["manufacturer": manufacturer, "model": model, "android": android, "sdk": sdk,
                                "findings": findings.map(\.jsonObject)]
        if let rom { o["rom"] = rom }
        return o
    }

    init(props p: [String: String], httpProxy: String, connectivity: String) {
        func v(_ k: String) -> String? { p[k].map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 } }
        manufacturer = v("ro.product.manufacturer") ?? "?"
        model = v("ro.product.model") ?? "?"
        android = v("ro.build.version.release") ?? "?"
        sdk = v("ro.build.version.sdk") ?? "?"
        let colorOS = v("ro.build.version.oplusrom")
        let xiaomi = v("ro.mi.os.version.name").map { "HyperOS \($0)" } ?? v("ro.miui.ui.version.name").map { "MIUI \($0)" }
        rom = colorOS.map { "ColorOS \($0)" } ?? xiaomi

        let global = httpProxy.trimmingCharacters(in: .whitespacesAndNewlines)
        if !["", "null", ":0"].contains(global) {
            findings.append(Finding(
                id: "global-proxy", kind: "observed",
                evidence: "global http_proxy is \(global): every app's HTTP goes there",
                fix: "`reticle serve --proxy-device` sets this and restores it on exit (the next serve also "
                    + "clears one a crashed serve left). With no serve running: adb shell settings put global http_proxy :0"
            ))
        }

        // Measured on ColorOS 15: `settings put global http_proxy` (what `serve
        // --proxy-device` does) is copied into the connected Wi-Fi network's own
        // config, where neither clearing the global setting nor toggling Wi-Fi
        // reaches it. Only the network's proxy screen clears it.
        for n in Self.networkProxies(connectivity) {
            var fix = "adb cannot clear a network's own proxy; clear it in that network's proxy setting on the device, "
                + "then force-stop the app (OkHttp reads the proxy once, at start)"
            if colorOS != nil {
                fix = "ColorOS copies a proxy set with `settings put global http_proxy` (what `serve --proxy-device` "
                    + "does) into the connected Wi-Fi network. Settings › WLAN › <network> › Proxy › None "
                    + "(设置 › WLAN › 代理 › 无), then force-stop the app (OkHttp reads the proxy once, at start)"
            }
            findings.append(Finding(
                id: "network-proxy", kind: "observed",
                evidence: "network \(n.network) (\(n.transport)\(n.isDefault ? ", default" : "")) carries its own "
                    + "HTTP proxy \(n.proxy)",
                fix: fix
            ))
        }

        // Pinky's README: on Xiaomi/Redmi/POCO, adb taps and typing need this switch,
        // and it takes a restart. No property exposes it, so it is named, not checked.
        // ponytail: unchecked; turn into an observed finding if an `act` input failure
        // on a Xiaomi device is ever captured and its signature recorded.
        if let xiaomi {
            findings.append(Finding(
                id: "xiaomi-input-switch", kind: "unchecked",
                evidence: "\(xiaomi): adb input (every `act` gesture and `type`) needs a switch adb cannot read",
                fix: "Developer options › USB debugging (Security settings) on, then restart the phone "
                    + "(the switch may ask for a SIM card)"
            ))
        }
    }

    /// Every network agent in `dumpsys connectivity` whose link properties carry an
    /// `HttpProxy` (AOSP `ProxyInfo`: `[host] port`, or `PAC Script: <url>`).
    static func networkProxies(_ dumpsys: String) -> [(network: String, transport: String, proxy: String, isDefault: Bool)] {
        let lines = dumpsys.split(separator: "\n").map(String.init)
        let defaultNet = lines.lazy.compactMap { $0.firstMatch(of: /Active default network: (\d+)/)?.1 }.first.map(String.init)
        return lines.compactMap { line in
            guard line.contains("NetworkAgentInfo"),
                  let net = line.firstMatch(of: /network\{(\d+)\}/)?.1,
                  let proxy = line.firstMatch(of: /HttpProxy: (?:\[([^\]]*)\] (\d+)|PAC Script: (\S+))/)
            else { return nil }
            let shown = proxy.3.map { "PAC \($0)" } ?? "\(proxy.1 ?? ""):\(proxy.2 ?? "")"
            let transport = line.firstMatch(of: /ni\{(\w+)/)?.1 ?? "?"
            return (String(net), String(transport), shown, String(net) == defaultNet)
        }
    }
}
