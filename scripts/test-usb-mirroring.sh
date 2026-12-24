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
if [[ "$1" == -s ]]; then
    echo "$3" >> forwarded
    exit 0
fi
[[ "$*" == "-d get-serialno" ]]
case "$(cat scenario)" in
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
echo start >> launches
[[ "$ADB" == */Resources/mirror-adb.sh && "$SCRCPY_SERVER_PATH" == */Resources/scrcpy/scrcpy-server ]]
[[ "$#" == 8 && "$1" == --serial=GALAXY1 && "$2" == '--window-title=갤럭시 · 유선 미러링' ]]
[[ "$3" == --mouse=sdk && "$4" == --keyboard=uhid && "$5" == --no-clipboard-autosync ]]
[[ "$6" == --no-audio && "$7" == --no-power-on && "$8" == --max-fps=60 ]]
case "$(cat scenario)" in
    run)
        "$ADB" -s GALAXY1 push "$SCRCPY_SERVER_PATH" /data/local/tmp/scrcpy-server.jar
        if "$ADB" -s GALAXY1 install -r "/tmp/drop.apk"; then exit 1; fi
        if "$ADB" -s GALAXY1 push "/tmp/drop.txt" /sdcard/Download/; then exit 1; fi
        if "$ADB" -s GALAXY1 push "$SCRCPY_SERVER_PATH" /sdcard/Download/; then exit 1; fi
        [[ "$(cat forwarded)" == push ]]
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
    static func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            precondition(ContinuousClock.now < deadline, "Mirroring state transition timed out")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let mirror = USBMirroring(contents: root)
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
        let launches = try String(contentsOf: root.appendingPathComponent("Helpers/launches"), encoding: .utf8)
        precondition(launches == String(repeating: "start\n", count: 4))
        print("USB mirroring checks passed")
    }
}
SWIFT

/usr/bin/swiftc -swift-version 5 -module-cache-path "$fixture/modules" \
    "$repo_dir/Sources/MacToGalaxy/USBMirroring.swift" "$fixture/Checks.swift" -o "$fixture/check"
"$fixture/check" "$fixture"
