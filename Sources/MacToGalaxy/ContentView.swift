import AppKit
import GalaxyCore
import QuickLook
import SwiftUI

@MainActor
struct ContentView: View {
    @ObservedObject var model: GalaxyModel
    @StateObject private var mirroring = ScreenMirroring()
    @ViewState private var showWireless = false
    private let accent = Color(red: 0.09, green: 0.53, blue: 0.47)

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 238)
            Divider()
            browser
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .tint(accent)
        .onChange(of: model.device) { _, _ in mirroring.usbChanged() }
        .sheet(isPresented: $showWireless) {
            WirelessSetup(mirroring: mirroring)
        }
        .onDisappear { mirroring.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            mirroring.stop()
        }
        .quickLookPreview($model.previewURL)
        .onChange(of: model.previewURL) { old, new in
            if let old, old != new { model.removePreview(old) }
        }
        .alert("Mac-to-galaxy", isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(model.alertMessage ?? "")
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "iphone")
                        .font(.title2)
                        .foregroundStyle(accent)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.device?.name ?? "갤럭시")
                            .font(.headline)
                            .lineLimit(2)
                        statusText(deviceStatus, active: model.device != nil)
                    }
                }

                Divider()

                mirroringControl

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Button(action: model.updateApp) {
                        Label("앱 업데이트", systemImage: "arrow.down.circle")
                    }
                    .disabled(!model.canUpdate || mirroring.isActive)
                    .help("GitHub의 최신 버전을 확인하고 설치합니다.")
                    if model.isUpdating {
                        ProgressView("업데이트 준비 중…")
                            .controlSize(.small)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private var deviceStatus: String {
        if case .multipleDevices = model.fileStatus { return "여러 기기 연결됨" }
        return model.device == nil ? "USB 연결 대기" : "USB 연결됨"
    }

    private var mirroringControl: some View {
        VStack(alignment: .leading, spacing: 9) {
            if mirroring.isActive {
                Button(action: mirroring.stop) {
                    Label("미러링 중지", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .disabled(mirroring.state == .stopping)
                .help("갤럭시 화면 표시와 입력 전송을 중지합니다.")
            } else {
                Button {
                    if let device = model.device {
                        mirroring.start(serial: SystemUSB.serialNumber(for: device))
                    }
                } label: {
                    Label("유선 미러링", systemImage: "rectangle.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.device == nil || model.isUpdating)
                .help("USB로 연결한 갤럭시를 조작합니다.")

                Button { showWireless = true } label: {
                    Label("무선 미러링", systemImage: "wifi")
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.isUpdating)
                .help("같은 Wi-Fi에 있는 갤럭시를 케이블 없이 조작합니다.")
            }

            Group {
                switch mirroring.state {
                case .idle:
                    Text("갤럭시 개발자 옵션에서 연결 방식에 맞는 디버깅을 켜세요.")
                case .checking:
                    Text(mirroring.isWireless ? "무선 연결 확인 중…" : "USB 연결 확인 중…")
                case .authorizing:
                    Text("갤럭시에서 이 Mac의 USB 디버깅을 허용하세요.")
                case .running:
                    statusText(mirroring.isWireless ? "무선 미러링 중" : "유선 미러링 중", active: true)
                    Text("클릭으로 탭하고 드래그로 넘기세요.\n우클릭은 뒤로 가기입니다.\n키보드 설정은 왼쪽 ⌥ + K를 누르세요.")
                case .stopping:
                    Text("미러링 종료 중…")
                case let .failed(message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.primary)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private var browser: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: model.goBack) {
                    Image(systemName: "chevron.left")
                }
                .disabled(!model.canBrowse || model.folderPath.isEmpty)
                .help("상위 폴더")
                .accessibilityLabel("상위 폴더")

                VStack(alignment: .leading, spacing: 3) {
                    Text(model.folderPath.last?.name ?? "파일")
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                    if !model.folderPath.isEmpty {
                        Text((["저장소"] + model.folderPath.map(\.name)).joined(separator: " / "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 12)
                browserActions
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            Divider()

            fileContents
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let transfer = model.transfer {
                Divider()
                transferBar(transfer)
            } else if let summary = model.transferSummary {
                Divider()
                Text(summary)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
            }
        }
    }

    @ViewBuilder
    private var browserActions: some View {
        if let entry = model.selectedEntry, entry.kind != .file {
            Button("열기") { model.activate(entry) }
                .disabled(!model.canBrowse)
        } else {
            Button("미리보기", action: model.previewSelected)
                .disabled(!model.canBrowse || !model.canPreview)
                .help("선택한 파일 미리보기 · 스페이스바")
            Button(model.selection.count > 1 ? "Mac에 저장 (\(model.selection.count))" : "Mac에 저장",
                   action: model.saveSelected)
                .disabled(!model.canSave)
        }
        Button("Mac에서 보내기", action: model.sendFromMac)
            .disabled(!model.canSend)
            .help("Mac에서 선택한 파일을 현재 갤럭시 폴더에 복사합니다.")
        Button(action: model.refreshFiles) {
            Image(systemName: "arrow.clockwise")
        }
        .disabled(model.device == nil || model.loadingFolder || model.transfer != nil || model.isUpdating)
        .help("파일 새로고침")
        .accessibilityLabel("파일 새로고침")
    }

    @ViewBuilder
    private var fileContents: some View {
        switch model.fileStatus {
        case .disconnected:
            emptyState("USB 파일 전송", icon: "cable.connector", text: "파일을 보려면 USB 케이블을 연결한 뒤 갤럭시에서 ‘파일 전송’을 선택하세요.")
        case .multipleDevices:
            emptyState("여러 기기가 연결됨", icon: "iphone", text: "파일을 탐색할 갤럭시 한 대만 연결하세요.")
        case .opening:
            ProgressView("갤럭시 저장소 확인 중")
        case let .unavailable(message):
            emptyState("파일 연결 대기", icon: "folder", text: message)
        case .ready:
            if model.loadingFolder {
                ProgressView("파일을 불러오는 중")
            } else if model.entries.isEmpty {
                emptyState("빈 폴더", icon: "folder", text: "이 폴더에 표시할 파일이 없습니다.")
            } else {
                fileList
            }
        }
    }

    private var fileList: some View {
        List(model.entries, selection: $model.selection) { entry in
            HStack(spacing: 10) {
                Image(systemName: icon(for: entry.kind))
                    .frame(width: 18)
                    .foregroundStyle(entry.kind == .file ? Color.secondary : accent)
                    .accessibilityHidden(true)
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 12)
                if entry.kind == .file {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: entry.size), countStyle: .file))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .tag(entry.id)
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: GalaxyEntry.ID.self) { _ in
            EmptyView()
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first,
                  let entry = model.entries.first(where: { $0.id == id }) else { return }
            model.activate(entry)
        }
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.isEmpty, model.canBrowse, model.canPreview, model.previewURL == nil else {
                return .ignored
            }
            model.previewSelected()
            return .handled
        }
        .onKeyPress(.return) {
            if model.selection.count > 1, model.canSave {
                model.saveSelected()
                return .handled
            }
            guard let entry = model.selectedEntry, model.canBrowse else { return .ignored }
            model.activate(entry)
            return .handled
        }
    }

    private func transferBar(_ transfer: GalaxyModel.Transfer) -> some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            let snapshot = transfer.control.snapshot
            let status = snapshot.cancelled ? "전송 취소 중" : snapshot.finalizing ? "전송 마무리 중" : transfer.name
            let progress = transfer.fileCount == 1 ? snapshot.fraction :
                (Double(transfer.fileNumber - 1) + (snapshot.fraction ?? 0)) / Double(transfer.fileCount)
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(transfer.fileCount > 1 ? "\(transfer.fileNumber)/\(transfer.fileCount) · \(status)" : status)
                        .font(.caption)
                        .lineLimit(1)
                    if let progress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
                Spacer()
                Button("취소", action: model.cancelTransfer)
                    .disabled(snapshot.cancelled || (snapshot.finalizing && transfer.fileNumber == transfer.fileCount))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
    }

    private func emptyState(_ title: String, icon: String, text: String) -> some View {
        ContentUnavailableView(title, systemImage: icon, description: Text(text))
    }

    private func statusText(_ title: String, active: Bool) -> some View {
        Label {
            Text(title).font(.caption.weight(.medium))
        } icon: {
            Circle()
                .fill(active ? accent : Color.secondary)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
        }
    }

    private func icon(for kind: GalaxyEntry.Kind) -> String {
        switch kind {
        case .storage: return "externaldrive"
        case .folder: return "folder"
        case .file: return "doc"
        }
    }
}
