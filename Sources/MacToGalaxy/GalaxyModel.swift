import AppKit
import Foundation
import GalaxyCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class GalaxyModel: ObservableObject {
    enum FileStatus {
        case disconnected
        case multipleDevices
        case opening
        case unavailable(String)
        case ready
    }

    struct Transfer {
        let name: String
        let control: TransferControl
        var fileNumber = 1
        var fileCount = 1
    }

    @Published private(set) var device: GalaxyDevice?
    @Published private(set) var fileStatus: FileStatus = .disconnected
    @Published private(set) var entries: [GalaxyEntry] = []
    @Published private(set) var folderPath: [GalaxyEntry] = []
    @Published private(set) var loadingFolder = false
    @Published private(set) var transfer: Transfer?
    @Published private(set) var transferSummary: String?
    @Published private(set) var isUpdating = false
    @Published var selection: Set<UInt32> = []
    @Published var previewURL: URL?
    @Published var alertMessage: String?

    private let mtp = MTPClient()
    private var generation = UUID()
    private var nextConnectionAttempt: ContinuousClock.Instant?
    private var choosingDestination = false

    var selectedEntry: GalaxyEntry? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return entries.first { $0.id == id }
    }
    private var selectedFiles: [GalaxyEntry] { entries.filter { $0.kind == .file && selection.contains($0.id) } }
    var canBrowse: Bool {
        guard case .ready = fileStatus else { return false }
        return !loadingFolder && transfer == nil && !isUpdating
    }
    var canPreview: Bool {
        guard let selectedEntry else { return false }
        return supportsPreview(selectedEntry)
    }
    var canSend: Bool { canBrowse && !choosingDestination && !folderPath.isEmpty && previewURL == nil }
    var canSave: Bool { canBrowse && !choosingDestination && !selection.isEmpty && selectedFiles.count == selection.count }
    var canUpdate: Bool {
        !isUpdating && !loadingFolder && transfer == nil && !choosingDestination && previewURL == nil
    }

    func monitor() async {
        while !Task.isCancelled {
            refreshDevices()
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
        }
    }

    func refreshFiles() {
        guard transfer == nil, !loadingFolder, !isUpdating else { return }
        nextConnectionAttempt = nil
        refreshDevices()
        if canBrowse {
            load(folderPath)
        }
    }

    func activate(_ entry: GalaxyEntry) {
        guard canBrowse, entries.contains(entry) else { return }
        if entry.kind == .file {
            if supportsPreview(entry) {
                preview(entry)
            } else {
                save(entry)
            }
        } else {
            load(folderPath + [entry])
        }
    }

    func goBack() {
        guard canBrowse, !folderPath.isEmpty else { return }
        load(Array(folderPath.dropLast()))
    }

    func previewSelected() {
        guard let selectedEntry, supportsPreview(selectedEntry) else { return }
        preview(selectedEntry)
    }

    func saveSelected() {
        guard canSave else { return }
        let files = selectedFiles
        if files.count == 1 {
            save(files[0])
            return
        }

        let generation = generation
        choosingDestination = true
        let panel = NSOpenPanel()
        panel.title = "Mac에 저장할 폴더 선택"
        panel.message = "선택한 파일 \(files.count)개를 이 폴더에 저장합니다."
        panel.prompt = "저장"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.choosingDestination = false
                guard response == .OK, let folder = panel.url else { return }
                self.refreshDevices()
                guard self.generation == generation, self.canBrowse else {
                    self.alertMessage = "갤럭시 연결이 바뀌었습니다. 파일을 다시 선택해 주세요."
                    return
                }

                await self.transferFiles(files, named: \.localFilename) { entry, control in
                    let destination = folder.appendingPathComponent(entry.localFilename)
                    try await self.mtp.download(entry, to: destination, generation: generation, control: control)
                    return nil
                }
            }
        }
    }

    func sendFromMac() {
        guard canSend, let device else { return }
        let path = folderPath
        let generation = generation
        choosingDestination = true
        let panel = NSOpenPanel()
        panel.title = "갤럭시로 보낼 파일 선택"
        panel.message = "대상 폴더 · \(path.map(\.name).joined(separator: " / "))"
        panel.prompt = "보내기"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.choosingDestination = false
                let files = panel.urls
                guard response == .OK, !files.isEmpty else { return }
                self.refreshDevices()
                guard self.generation == generation, self.folderPath == path, self.canSend else {
                    self.alertMessage = "갤럭시 연결이나 대상 폴더가 바뀌었습니다. 폴더를 다시 열고 보내세요."
                    return
                }

                await self.transferFiles(files, named: { $0.lastPathComponent.precomposedStringWithCanonicalMapping },
                                         reloading: path) { url, control in
                    try await self.mtp.upload(url, to: path, on: device, generation: generation, control: control)
                }
            }
        }
    }

    private func transferFiles<File>(_ files: [File], named name: (File) -> String, reloading path: [GalaxyEntry]? = nil,
                                     copy: (File, TransferControl) async throws -> UInt32?) async {
        let generation = generation
        let control = TransferControl()
        let names = files.map(name)
        var completed = 0
        var lastUploadedID: UInt32?
        transferSummary = nil
        defer {
            if let path, self.generation == generation { load(path, selecting: lastUploadedID) }
            transfer = nil
            if files.count > 1 {
                transferSummary = completed == files.count
                    ? "파일 \(completed)개 전송 완료"
                    : "전송 중단 · \(files.count)개 중 \(completed)개 완료"
            }
        }

        do {
            for (index, file) in files.enumerated() {
                guard self.generation == generation else { throw MTPError.notConnected }
                guard control.beginFile() else { throw MTPError.cancelled }
                transfer = Transfer(name: names[index], control: control, fileNumber: index + 1, fileCount: files.count)
                lastUploadedID = try await copy(file, control)
                completed += 1
            }
        } catch MTPError.cancelled {
        } catch {
            alertMessage = files.count == 1 ? error.localizedDescription :
                "‘\(names[completed])’ 파일에서 전송을 중단했습니다. (\(files.count)개 중 \(completed)개 완료)\n\(error.localizedDescription)"
        }
    }

    func cancelTransfer() {
        transfer?.control.cancel()
    }

    func removePreview(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func updateApp() {
        guard canUpdate else { return }
        isUpdating = true
        let app = Bundle.main.bundleURL
        let revision = Bundle.main.object(forInfoDictionaryKey: AppUpdater.revisionKey) as? String
        Task {
            defer { isUpdating = false }
            do {
                guard let update = try await Task.detached(priority: .userInitiated, operation: {
                    try AppUpdater.prepare(appAt: app, runningRevision: revision)
                }).value else {
                    alertMessage = "이미 GitHub의 최신 버전입니다."
                    return
                }
                try await relaunch(with: update)
                NSApplication.shared.terminate(nil)
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    private func relaunch(with update: PreparedAppUpdate) async throws {
        var keepBackup = false
        defer { if !keepBackup { update.discardReplacement() } }
        try update.exchangeBundles()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: update.app, configuration: configuration)
        } catch {
            do {
                try update.exchangeBundles()
            } catch {
                keepBackup = true
                throw AppUpdateError("새 앱을 열지 못했습니다. 기존 앱은 다음 위치에 있습니다.\n\(update.replacement.path)")
            }
            throw AppUpdateError("새 앱을 열지 못해 기존 버전으로 복구했습니다.")
        }
    }

    private func refreshDevices() {
        let devices = SystemUSB.devices()
        let connected = devices.count == 1 ? devices.first : nil
        let deviceChanged = connected?.registryID != device?.registryID || connected?.productID != device?.productID
        let usbConfigurationChanged = deviceChanged || connected?.interfaceIDs != device?.interfaceIDs

        if connected != device { device = connected }

        if usbConfigurationChanged {
            resetFiles()
            fileStatus = connected == nil ? .disconnected : .unavailable("갤럭시의 파일 연결을 확인하는 중입니다.")
        }
        if let connected {
            connectIfNeeded(connected)
        } else if devices.count > 1 {
            if case .multipleDevices = fileStatus { return }
            fileStatus = .multipleDevices
        } else {
            if case .disconnected = fileStatus { return }
            fileStatus = .disconnected
        }
    }

    private func resetFiles() {
        transfer?.control.cancel()
        generation = UUID()
        mtp.reset(to: generation)
        entries = []
        selection = []
        folderPath = []
        transferSummary = nil
        loadingFolder = false
        nextConnectionAttempt = nil
    }

    private func connectIfNeeded(_ device: GalaxyDevice) {
        guard case .unavailable = fileStatus, transfer == nil,
              nextConnectionAttempt.map({ $0 <= ContinuousClock.now }) ?? true else { return }
        fileStatus = .opening
        let generation = generation
        Task {
            do {
                let storages = try await mtp.connect(to: device, generation: generation)
                guard self.generation == generation else { return }
                entries = storages
                fileStatus = .ready
            } catch {
                guard self.generation == generation else { return }
                nextConnectionAttempt = ContinuousClock.now + .seconds(8)
                fileStatus = .unavailable(error.localizedDescription)
            }
        }
    }

    private func load(_ path: [GalaxyEntry], selecting id: UInt32? = nil) {
        if path != folderPath { transferSummary = nil }
        loadingFolder = true
        let generation = generation
        Task {
            do {
                let contents: [GalaxyEntry]
                if let storage = path.first {
                    let parent = path.count > 1 ? path.last?.id : nil
                    contents = try await mtp.list(storage: storage.id, parent: parent, generation: generation)
                } else {
                    contents = try await mtp.storages(generation: generation)
                }
                guard self.generation == generation else { return }
                if let id, contents.contains(where: { $0.id == id }) {
                    selection = [id]
                } else {
                    selection = []
                }
                folderPath = path
                entries = contents
                loadingFolder = false
            } catch {
                guard self.generation == generation else { return }
                resetFiles()
                fileStatus = .unavailable(error.localizedDescription)
                nextConnectionAttempt = ContinuousClock.now + .seconds(8)
            }
        }
    }

    private func supportsPreview(_ entry: GalaxyEntry) -> Bool {
        guard entry.kind == .file else { return false }
        let fileExtension = (entry.localFilename as NSString).pathExtension
        if FileTextPreview.supports(fileExtension) { return true }
        guard let type = UTType(filenameExtension: fileExtension) else { return false }
        return [UTType.image, .movie, .audio, .pdf, .plainText].contains { type.conforms(to: $0) }
    }

    private func preview(_ entry: GalaxyEntry) {
        guard canBrowse, !choosingDestination else { return }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacToGalaxy-Preview-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            startTransfer(entry, to: folder.appendingPathComponent(entry.localFilename), isPreview: true)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func save(_ entry: GalaxyEntry) {
        guard canBrowse, !choosingDestination else { return }
        let generation = generation
        choosingDestination = true
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.localFilename
        panel.canCreateDirectories = true
        panel.prompt = "저장"
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                self.choosingDestination = false
                guard response == .OK, let url = panel.url, self.generation == generation, self.canBrowse else { return }
                self.startTransfer(entry, to: url, isPreview: false)
            }
        }
    }

    private func startTransfer(_ entry: GalaxyEntry, to url: URL, isPreview: Bool) {
        let control = TransferControl()
        let generation = generation
        transferSummary = nil
        transfer = Transfer(name: entry.name, control: control)
        Task {
            defer {
                transfer = nil
                if isPreview && previewURL?.deletingLastPathComponent() != url.deletingLastPathComponent() {
                    removePreview(url)
                }
            }
            do {
                try await mtp.download(entry, to: url, generation: generation, control: control)
                guard isPreview, self.generation == generation, !control.snapshot.cancelled else { return }
                let fileExtension = url.pathExtension
                if FileTextPreview.supports(fileExtension) || UTType(filenameExtension: fileExtension)?.conforms(to: .plainText) == true {
                    let prepared = try await Task.detached(priority: .userInitiated) {
                        try FileTextPreview.prepare(url)
                    }.value
                    guard self.generation == generation, !control.snapshot.cancelled else { return }
                    previewURL = prepared
                } else {
                    previewURL = url
                }
            } catch {
                guard self.generation == generation, !control.snapshot.cancelled else { return }
                alertMessage = error.localizedDescription
            }
        }
    }
}
