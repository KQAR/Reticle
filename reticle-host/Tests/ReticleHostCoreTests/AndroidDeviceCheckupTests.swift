import Testing
@testable import ReticleHostCore

/// `doctor`'s Android checkup. The ColorOS props and the clean `dumpsys
/// connectivity` lines are as a ColorOS 15 phone printed them; the HttpProxy lines
/// follow AOSP `LinkProperties`/`ProxyInfo.toString` (`HttpProxy: [host] port`).
@Suite("android device checkup")
struct AndroidDeviceCheckupTests {
    static let colorOS = [
        "ro.product.manufacturer": "OPPO", "ro.product.model": "PJH110",
        "ro.build.version.release": "15", "ro.build.version.sdk": "35",
        "ro.build.version.oplusrom": "V15.0.2",
    ]
    static let wifi = "Active default network: 102\n"
        + "  NetworkAgentInfo{network{102}  handle{441492361229}  ni{WIFI CONNECTED extra: } created=x lp{{InterfaceName: wlan0 "

    @Test func cleanColorOSDeviceHasNoFindings() {
        let c = AndroidDeviceCheckup(props: Self.colorOS, httpProxy: ":0", connectivity: "Active default network: 102")
        #expect(c.summary == "OPPO PJH110 · Android 15 (SDK 35) · ColorOS V15.0.2")
        #expect(c.findings.isEmpty)
    }

    @Test func wifiProxyOnColorOSGetsTheMeasuredRepair() {
        let dump = Self.wifi + "MTU: 0 HttpProxy: [192.168.1.5] 8888 xl= }}}"
        let c = AndroidDeviceCheckup(props: Self.colorOS, httpProxy: "null", connectivity: dump)
        #expect(c.findings.map(\.id) == ["network-proxy"])
        #expect(c.findings[0].evidence == "network 102 (WIFI, default) carries its own HTTP proxy 192.168.1.5:8888")
        #expect(c.findings[0].fix.contains("Settings › WLAN"))
    }

    @Test func otherROMsGetOnlyTheGenericRepair() {
        var props = Self.colorOS
        props["ro.build.version.oplusrom"] = ""
        props["ro.product.manufacturer"] = "Google"
        let c = AndroidDeviceCheckup(props: props, httpProxy: "10.0.2.2:8080",
                                     connectivity: Self.wifi + "HttpProxy: PAC Script: http://x/p.pac }}}")
        #expect(c.rom == nil)
        #expect(c.findings.map(\.id) == ["global-proxy", "network-proxy"])
        #expect(c.findings[1].evidence.hasSuffix("PAC http://x/p.pac"))
        #expect(!c.findings[1].fix.contains("WLAN"))
    }

    @Test func xiaomiROMNamesTheUnreadableInputSwitch() {
        let c = AndroidDeviceCheckup(props: ["ro.product.manufacturer": "Xiaomi", "ro.mi.os.version.name": "OS2.0"],
                                     httpProxy: "", connectivity: "")
        #expect(c.rom == "HyperOS OS2.0")
        #expect(c.findings.map(\.kind) == ["unchecked"])
        #expect(c.findings[0].fix.contains("USB debugging (Security settings)"))
    }
}
