import Combine
import Foundation

@MainActor
final class USBMirroring: ObservableObject {
    enum State: Equatable {
        case idle, checking, authorizing, running, stopping
        case failed(String)
    }

    @Published private(set) var state = State.idle
    private let contents: URL
    private var session: Task<Void, Never>?
    private var child: Process?

    init(contents: URL = Bundle.main.bundleURL.appendingPathComponent("Contents")) {
        self.contents = contents
    }

    var isActive: Bool { session != nil }

    func start(serial: String?) {
        guard !isActive else { return }
        // Samsung USB serials cannot be emulator names or ADB network addresses.
        guard let serial, !serial.isEmpty, serial.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            state = .failed("갤럭시의 USB 기기 번호를 확인할 수 없습니다. 케이블을 다시 연결하세요.")
            return
        }
        state = .checking
        session = Task {
            defer {
                session = nil
                if Task.isCancelled { state = .idle }
            }
            do {
                guard try await authorize(serial) else { return }
                try Task.checkCancellation()
                let mirror = command("scrcpy", [
                    "--serial=\(serial)", "--window-title=갤럭시 · 유선 미러링",
                    "--mouse=sdk", "--keyboard=uhid", "--no-clipboard-autosync",
                    "--no-audio", "--no-power-on", "--max-fps=60"
                ])
                state = .running
                let status = try await run(mirror)
                try Task.checkCancellation()
                // scrcpy exits with status 2 on USB disconnection.
                state = status == 0 || status == 2 ? .idle : .failed("화면을 열 수 없습니다. 갤럭시의 잠금을 풀고 다시 시도하세요.")
            } catch {
                if !Task.isCancelled {
                    state = .failed("미러링 도구를 실행할 수 없습니다. 앱을 다시 빌드하세요.")
                }
            }
        }
    }

    func stop() {
        guard let session else {
            state = .idle
            return
        }
        state = .stopping
        session.cancel()
        if let child, child.isRunning { child.terminate() }
    }

    private func authorize(_ serial: String) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(60)
        repeat {
            try Task.checkCancellation()
            let probe = command("adb", ["-d", "get-serialno"])
            let output = Pipe()
            let errors = Pipe()
            probe.standardOutput = output
            probe.standardError = errors
            let timeout = Task {
                try await Task.sleep(for: .seconds(8))
                if probe.isRunning { probe.terminate() }
            }
            defer { timeout.cancel() }
            let status = try await run(probe)
            try Task.checkCancellation()
            if probe.terminationReason == .uncaughtSignal {
                state = .failed("USB 연결 확인 시간이 초과됐습니다. 케이블을 다시 연결하세요.")
                return false
            }
            let pipe = status == 0 ? output : errors
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            let result = String(decoding: data, as: UTF8.self)
            if status == 0 {
                guard result.trimmingCharacters(in: .whitespacesAndNewlines) == serial else {
                    state = .failed("USB로 연결한 갤럭시와 미러링 대상이 다릅니다. 기기 한 대만 연결하세요.")
                    return false
                }
                return true
            }
            if result.contains("more than one") {
                state = .failed("미러링할 Android 기기 한 대만 USB로 연결하세요.")
                return false
            }
            guard result.contains("unauthorized") || result.contains("offline") else {
                state = .failed("갤럭시 설정 → 개발자 옵션에서 USB 디버깅을 켠 뒤 다시 시도하세요.")
                return false
            }
            state = .authorizing
            try await Task.sleep(for: .seconds(1))
        } while ContinuousClock.now < deadline
        state = .failed("USB 디버깅 승인 시간이 지났습니다. 케이블을 다시 연결하고 시도하세요.")
        return false
    }

    private func command(_ tool: String, _ arguments: [String]) -> Process {
        let helpers = contents.appendingPathComponent("Helpers")
        let resources = contents.appendingPathComponent("Resources/scrcpy")
        let process = Process()
        process.executableURL = helpers.appendingPathComponent(tool)
        process.arguments = arguments
        process.environment = [
            "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": NSTemporaryDirectory(),
            "ADB": contents.appendingPathComponent("Resources/mirror-adb.sh").path,
            "SCRCPY_SERVER_PATH": resources.appendingPathComponent("scrcpy-server").path,
            "SCRCPY_ICON_DIR": resources.path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    private func run(_ process: Process) async throws -> Int32 {
        child = process
        defer { child = nil }
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }
}
