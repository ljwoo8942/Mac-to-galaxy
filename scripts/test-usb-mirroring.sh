#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$(mktemp -d -t MacToGalaxyMirror)"
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/Helpers" "$fixture/Resources"
install -m 755 "$repo_dir/Resources/mirror-adb.sh" "$fixture/Resources/mirror-adb.sh"

cat > "$fixture/Helpers/adb" <<'SH'
#!/bin/bash
set -eu
cd "$(dirname "$0")"
mode="$(cat scenario)"
case "$1" in
    devices)
        [[ "$*" == 'devices -l' ]] || exit 1
        echo 'List of devices attached'
        if [[ "$mode" == wifi && ! -f discovered ]]; then touch discovered; exit 0; fi
        echo 'GALAXY1 device usb:1-1'
        echo 'emulator-5554 device'
        echo '192.168.1.2:5555 device'
        echo 'adb-OFF._adb-tls-connect._tcp offline'
        echo 'adb-UNAUTH._adb-tls-connect._tcp unauthorized'
        echo 'adb-OTHER._adb-tls-connect._tcp device model:Other'
        echo 'adb-GALAXY1-X1._adb-tls-connect._tcp device model:Galaxy_Z'
        echo '192.168.1.2:38765 device'
        exit 0 ;;
    mdns)
        [[ "$*" == 'mdns services' ]] || exit 1
        if [[ "$mode" == cancel-scan ]]; then touch scanning; exec sleep 15; fi
        echo 'studio-other _adb-tls-pairing._tcp 192.168.1.1:32123'
        echo "$(cat qrname) _adb-tls-connect._tcp 192.168.1.2:38765"
        echo "$(cat qrname) _adb-tls-pairing._tcp 192.168.1.2:32123"
        exit 0 ;;
    pair)
        [[ "$#" == 2 && "$2" == 192.168.1.2:32123 ]] || exit 1
        IFS= read -r secret
        if [[ "$secret" == 012345 || "$secret" =~ ^[0-9A-F]{32}$ ]]; then
            echo "Enter pairing code: Successfully paired to $2 [guid=adb-GALAXY1-X1]"
        else
            echo "Failed to pair"
        fi
        exit 0 ;;
    connect)
        if [[ "$2" == 192.168.1.2:38765 ]]; then echo "connected to $2"; else echo "failed to connect to $2"; fi
        exit 0 ;;
esac
if [[ "$1" == -s && "$3" == shell ]]; then
    if [[ "$4" == getprop && "$5" == ro.product.manufacturer ]]; then
        if [[ "$mode" == other ]]; then echo example; else echo samsung; fi
    elif [[ "$4" == 'dumpsys adb | sed '* ]]; then
        if [[ "$mode" == wrong-port ]]; then echo 38766; else echo 38765; fi
    else
        exit 1
    fi
    exit 0
fi
if [[ "$1" == -s ]]; then
    echo "$3" >> forwarded
    exit 0
fi
[[ "$*" == "-d get-serialno" ]] || exit 1
case "$mode" in
    wait) echo 'error: device unauthorized.' >&2; exit 1 ;;
    multiple) echo 'error: more than one device' >&2; exit 1 ;;
    missing) echo 'error: no devices/emulators found' >&2; exit 1 ;;
    mismatch) echo 'OTHER9' ;;
    *) echo '* daemon started successfully' >&2; echo 'GALAXY1' ;;
esac
SH

cat > "$fixture/Helpers/scrcpy" <<'SH'
#!/bin/bash
set -eu
cd "$(dirname "$0")"
[[ "$ADB" == */Resources/mirror-adb.sh && "$SCRCPY_SERVER_PATH" == */Resources/scrcpy/scrcpy-server ]] || exit 1
[[ "$#" == 8 ]] || exit 1
[[ "$3" == --mouse=sdk && "$4" == --keyboard=uhid && "$5" == --no-clipboard-autosync ]] || exit 1
[[ "$6" == --no-audio && "$7" == --no-power-on && "$8" == --max-fps=60 ]] || exit 1
echo "$1 $2" >> launches
case "$(cat scenario)" in
    wifi) touch wifi-running; exec sleep 15 ;;
    manual) exit 2 ;;
    run)
        "$ADB" -s GALAXY1 push "$SCRCPY_SERVER_PATH" /data/local/tmp/scrcpy-server.jar
        if "$ADB" -s GALAXY1 install -r "/tmp/drop.apk"; then exit 1; fi
        if "$ADB" -s GALAXY1 push "/tmp/drop.txt" /sdcard/Download/; then exit 1; fi
        if "$ADB" -s GALAXY1 push "$SCRCPY_SERVER_PATH" /sdcard/Download/; then exit 1; fi
        [[ "$(cat forwarded)" == push ]] || exit 1
        touch running
        exec sleep 15
        ;;
    closed) exit 0 ;;
    unplugged) exit 2 ;;
    *) exit 1 ;;
esac
SH
chmod +x "$fixture/Helpers/"{adb,scrcpy}

cat > "$fixture/Checks.swift" <<'SWIFT'
import Foundation

@main @MainActor
struct Checks {
    static func wait(line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            precondition(ContinuousClock.now < deadline, "Mirroring state transition timed out", line: line)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let mirror = ScreenMirroring(contents: root)
        let scenario = root.appendingPathComponent("Helpers/scenario")
        func set(_ value: String) throws { try Data(value.utf8).write(to: scenario, options: .atomic) }
        for serial in [nil, "emulator-5554", "192.0.2.1:5555"] {
            mirror.start(serial: serial)
            precondition(!mirror.isActive)
        }
        for mode in ["multiple", "missing", "mismatch"] {
            try set(mode)
            mirror.start(serial: "GALAXY1")
            try await wait { !mirror.isActive }
            guard case .failed = mirror.state else { fatalError(mode) }
        }
        try set("wait")
        mirror.start(serial: "GALAXY1")
        try await wait { mirror.state == .authorizing }
        mirror.stop()
        try await wait { mirror.state == .idle && !mirror.isActive }
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Helpers/launches").path))

        mirror.start(serial: "GALAXY1")
        try await wait { mirror.state == .authorizing }
        try set("run")
        try await wait { FileManager.default.fileExists(atPath: root.appendingPathComponent("Helpers/running").path) }
        mirror.start(serial: "GALAXY1")
        precondition(mirror.state == .running)
        mirror.stop()
        try await wait { !mirror.isActive && mirror.state == .idle }
        for mode in ["closed", "unplugged", "failed"] {
            try set(mode)
            mirror.start(serial: "GALAXY1")
            try await wait { !mirror.isActive }
            if mode == "failed" {
                guard case .failed = mirror.state else { fatalError(mode) }
            } else {
                precondition(mirror.state == .idle)
            }
        }
        // Process may pass decomposed Hangul on macOS. Compare the titles with Swift string equality.
        let log = root.appendingPathComponent("Helpers/launches")
        let launches = try String(contentsOf: log, encoding: .utf8)
        precondition(launches == String(repeating: "--serial=GALAXY1 --window-title=갤럭시 · 유선 미러링\n", count: 4))
        print("USB mirroring checks passed")

        for invalid in ["127.0.0.1:32123", "8.8.8.8:32123", "172.32.0.1:32123", "10.0.0.1:5555",
                        "10.0.0.1:80", "10.0.0.1:65536", "10.0.0.1:1234\n", "example.com:32123", "-d"] {
            precondition(!WirelessDevice.validEndpoint(invalid))
        }
        precondition(WirelessDevice.validEndpoint("172.31.1.2:34567"))
        precondition(!WirelessDevice.validCode("12345") && !WirelessDevice.validCode("12345A"))
        try set("wifi")
        let found = try await mirror.findWirelessDevices()
        precondition(found.map(\.model) == ["Other", "Galaxy Z"])
        try set("cancel-scan")
        let scan = Task { try await mirror.waitForScan(WirelessQR()) }
        try await wait { FileManager.default.fileExists(atPath: root.appendingPathComponent("Helpers/scanning").path) }
        let cancelled = ContinuousClock.now
        scan.cancel()
        do {
            _ = try await scan.value
            fatalError("Cancelled scan completed")
        } catch is CancellationError {}
        precondition(ContinuousClock.now - cancelled < .seconds(5))
        try set("wifi")
        let qr = WirelessQR()
        precondition(qr.payload.hasPrefix("WIFI:T:ADB;S:studio-") && qr.payload.hasSuffix(";P:\(qr.password);;"))
        try Data(qr.name.utf8).write(to: root.appendingPathComponent("Helpers/qrname"))
        let pairingAddress = try await mirror.waitForScan(qr)
        precondition(pairingAddress == "192.168.1.2:32123")
        do {
            _ = try await mirror.pairWireless(pairingAddress, password: "999999")
            fatalError("Rejected code accepted")
        } catch is WirelessError {}
        for secret in ["012345", qr.password] {
            let selected = try await mirror.pairWireless(pairingAddress, password: secret)
            precondition(selected == found[1])
        }
        try set("other")
        do {
            try await mirror.startWireless(found[0])
            fatalError("Unexpected manufacturer accepted")
        } catch is WirelessError {}
        try set("wifi")
        try await mirror.startWireless(found[1])
        try await wait { FileManager.default.fileExists(atPath: root.appendingPathComponent("Helpers/wifi-running").path) }
        mirror.usbChanged()
        precondition(mirror.state == .running && mirror.isWireless)
        mirror.stop()
        try await wait { !mirror.isActive && mirror.state == .idle }
        do {
            _ = try await mirror.connectWireless(pairingAddress)
            fatalError("Pairing port used as connection port")
        } catch is WirelessError {}
        let manual = try await mirror.connectWireless("192.168.1.2:38765")
        try set("wrong-port")
        do {
            try await mirror.startWireless(manual)
            fatalError("Mismatched wireless debugging port accepted")
        } catch is WirelessError {}
        try set("manual")
        try await mirror.startWireless(manual)
        try await wait { !mirror.isActive }
        precondition(mirror.lastEndpoint == manual.id)
        let all = try String(contentsOf: log, encoding: .utf8)
        precondition(all == launches + "--serial=\(found[1].id) --window-title=갤럭시 · 무선 미러링\n"
                     + "--serial=\(manual.id) --window-title=갤럭시 · 무선 미러링\n")
        guard case let .failed(reason) = mirror.state, reason.contains("무선 연결") else { fatalError("Wi-Fi loss") }
        print("Wireless mirroring checks passed")
    }
}
SWIFT

/usr/bin/swiftc -swift-version 5 -module-cache-path "$fixture/modules" \
    "$repo_dir/Sources/MacToGalaxy/ScreenMirroring.swift" "$repo_dir/Sources/MacToGalaxy/WirelessADB.swift" \
    "$fixture/Checks.swift" -o "$fixture/check"
"$fixture/check" "$fixture"
