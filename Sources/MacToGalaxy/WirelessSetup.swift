import CoreImage.CIFilterBuiltins
import SwiftUI

// Command Line Tools ship the State property wrapper without the newer SwiftUI macro plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

@MainActor
struct WirelessSetup: View {
    @ObservedObject var mirroring: ScreenMirroring
    @Environment(\.dismiss) private var dismiss

    private enum Step: Equatable {
        case search, choose, scan, pairForm, connectForm, pair, connect, open(WirelessDevice)
    }

    @ViewState private var step = Step.search
    @ViewState private var devices: [WirelessDevice] = []
    @ViewState private var qr: WirelessQR?
    @ViewState private var address = ""
    @ViewState private var code = ""
    @ViewState private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("무선 미러링", systemImage: "wifi")
                .font(.title2.weight(.semibold))
            Text("Mac과 갤럭시를 같은 Wi-Fi에 연결하고 갤럭시의 설정 → 개발자 옵션 → 무선 디버깅을 켜세요.")
                .fixedSize(horizontal: false, vertical: true)

            if !message.isEmpty {
                Text(message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch step {
            case .search:
                progress("연결된 기기 찾는 중…")
            case .choose:
                Text("미러링할 기기를 선택하세요.")
                ForEach(devices) { device in
                    Button("\(device.model)  ·  \(device.id)") { step = .open(device) }
                }
            case .scan:
                if let qr, let image = qrImage(qr) {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 200, height: 200)
                        .padding(20)
                        .background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("갤럭시 페어링용 QR 코드")
                } else if qr != nil {
                    Text("QR 코드를 표시할 수 없습니다. 다른 연결 방법에서 코드로 페어링을 선택하세요.")
                }
                Text("갤럭시에서 ‘QR 코드로 기기 페어링’을 눌러 스캔하세요. 이미 페어링했다면 ‘다른 연결 방법’에서 기기를 다시 찾으세요.")
                    .fixedSize(horizontal: false, vertical: true)
            case .pairForm, .connectForm:
                Text(step == .pairForm
                     ? "‘페어링 코드로 기기 페어링’ 창의 주소와 6자리 코드를 입력하세요."
                     : "무선 디버깅 기본 화면의 ‘IP 주소 및 포트’를 입력하세요. 페어링 창과 포트 번호가 다릅니다.")
                    .fixedSize(horizontal: false, vertical: true)
                TextField("IP 주소 및 포트", text: $address, prompt: Text("192.168.0.10:37123"))
                    .textFieldStyle(.roundedBorder)
                if step == .pairForm {
                    SecureField("6자리 페어링 코드", text: $code)
                        .textFieldStyle(.roundedBorder)
                }
            case .pair:
                progress("갤럭시와 페어링 중…")
            case .connect, .open:
                progress("갤럭시 연결 확인 중…")
            }
            if step == .scan || step == .pairForm {
                Text("페어링하면 이 Mac에서 갤럭시 명령을 실행할 수 있습니다. 신뢰하는 Mac과 Wi-Fi에서만 허용하세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if step == .scan || step == .choose || step == .pairForm || step == .connectForm {
                    Menu("다른 연결 방법") {
                        Button("연결된 기기 다시 찾기") { change(to: .search) }
                        Button("새 QR 코드") { change(to: .scan) }
                            .disabled(step == .scan)
                        Button("코드로 페어링") { change(to: .pairForm) }
                        Button("연결 주소 입력") { change(to: .connectForm) }
                    }
                    .fixedSize()
                }
                Spacer()
                Button("취소") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if step == .pairForm || step == .connectForm {
                    Button(step == .pairForm ? "페어링" : "연결") {
                        step = step == .pairForm ? .pair : .connect
                    }
                    .disabled(!WirelessDevice.validEndpoint(address) || (step == .pairForm && !WirelessDevice.validCode(code)))
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 450)
        .task(id: step) { await perform(step) }
    }

    private func progress(_ title: String) -> some View {
        ProgressView(title).controlSize(.small).frame(maxWidth: .infinity)
    }

    private func qrImage(_ qr: WirelessQR) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(qr.payload.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }

    private func change(to next: Step) {
        message = ""
        address = ""
        code = ""
        qr = nil
        step = next
    }

    private func perform(_ action: Step) async {
        do {
            switch action {
            case .search:
                let found = try await mirroring.findWirelessDevices()
                try Task.checkCancellation()
                devices = found
                if found.count == 1, let device = found.first {
                    step = .open(device)
                } else {
                    step = found.isEmpty ? .scan : .choose
                }
            case .scan:
                let fresh = WirelessQR()
                qr = fresh
                let endpoint = try await mirroring.waitForScan(fresh)
                try Task.checkCancellation()
                address = endpoint
                code = fresh.password
                qr = nil
                step = .pair
            case .pair:
                let password = code
                code = ""
                message = ""
                if let paired = try await mirroring.pairWireless(address, password: password) {
                    step = .open(paired)
                } else {
                    message = "페어링을 마쳤습니다. 연결 주소를 입력하면 미러링을 시작합니다."
                    address = ""
                    step = .connectForm
                }
            case .connect:
                let target = try await mirroring.connectWireless(address)
                step = .open(target)
            case let .open(device):
                try await mirroring.startWireless(device)
                dismiss()
            case .choose, .connectForm, .pairForm:
                break
            }
        } catch {
            guard !Task.isCancelled else { return }
            qr = nil
            message = (error as? WirelessError)?.errorDescription ?? "미러링 도구를 실행할 수 없습니다. 앱을 다시 빌드하세요."
            step = action == .pair || action == .scan ? .pairForm : .connectForm
        }
    }
}
