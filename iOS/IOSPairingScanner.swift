// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import AVFoundation
import SwiftUI
import VisionKit

@MainActor
enum IOSPairingCamera {
    static let unavailableMessage = "Allow the camera in Settings to scan, or paste the link."

    static func requestAccess() async -> Bool {
        guard DataScannerViewController.isSupported else { return false }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return false }
        default:
            return false
        }
        return DataScannerViewController.isAvailable
    }
}

/// What a scanned or pasted link asks for: join with a pairing code, or set up the first device with an invite.
enum IOSScannedLink {
    case pairing(address: SyncServerAddress, code: String)
    case invite(SyncInviteLink)
    case cloudflare

    private static let legacyPairingPrefix = "yank-pair:"

    /// Accepts `<server>/pair#<code>`, `<server>/invite#<invite>` and the `yank-pair:<server>#<code>` older builds show.
    init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let link = SyncPairingLink(parsing: trimmed), Self.isPairingCode(link.code) {
            self = .pairing(address: link.address, code: YankSyncPresentation.groupedCode(link.code))
        } else if let invite = SyncInviteLink(parsing: trimmed) {
            self = .invite(invite)
        } else if trimmed.hasPrefix(Self.legacyPairingPrefix) {
            let parts = trimmed.dropFirst(Self.legacyPairingPrefix.count).split(separator: "#", omittingEmptySubsequences: false)
            guard parts.count == 2, let address = try? SyncServerAddress(String(parts[0])),
                  Self.isPairingCode(String(parts[1])) else { return nil }
            self = .pairing(address: address, code: YankSyncPresentation.groupedCode(String(parts[1])))
        } else {
            return nil
        }
    }

    private static func isPairingCode(_ code: String) -> Bool {
        !code.contains(where: { $0.isWhitespace || $0 == "-" })
            && (try? YankSync(primitives: AppleSyncPrimitives()).readPairingCode(code)) != nil
    }
}

/// The title row of the Add device screens: the name on the left, a close button on the right.
struct IOSAddDeviceHeader: View {
    var title = "Add device"
    let close: () -> Void

    var body: some View {
        HStack {
            Text(title)
                .font(.yank(.title3, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: ControlTarget.touch, height: ControlTarget.touch)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close")
        }
        .padding(.leading, Space.xl)
        .padding(.trailing, Space.md)
    }
}

struct IOSPairingScanner: View {
    let preview: Bool
    let initiallyInvalid: Bool
    var notice: String? = nil
    let cancel: () -> Void
    let unavailable: () -> Void
    let scanned: (IOSScannedLink) -> Void
    var network: SyncNetwork? = nil
    @State private var invalid = false
    @State private var finished = false
    @State private var scanChoice: SyncNetworkChoice?

    private static let invalidMessage = "That is not a Yank pairing code."
    private static let viewportSize: CGFloat = 280
    private static let viewportRadius: CGFloat = 28
    private static let viewportBorder: CGFloat = 4
    private static let pasteButtonFill = Color(white: 0.165)

    private var message: String? {
        if let notice { return notice }
        return initiallyInvalid || invalid ? Self.invalidMessage : nil
    }

    var body: some View {
        VStack(spacing: Space.xl) {
            IOSAddDeviceHeader(close: cancel)
            ScrollView {
                VStack(spacing: Space.xl) {
                    if let network {
                        SyncNetworkPicker(network: network, scanChoice: $scanChoice).padding(.horizontal, Space.xl)
                    }
                    Text("Scan the code on your other device")
                        .font(.yank(.title3))
                        .multilineTextAlignment(.center)
                    viewport
                    if let message {
                        Text(message)
                            .font(.yank(.subheadline))
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.horizontal, Space.xl)
                            .onAppear { AccessibilityNotification.Announcement(message).post() }
                    }
                    if network != nil && (scanChoice == nil || scanChoice == .cloudflare) {
                        VStack(spacing: Space.sm) {
                            Button("Set up with Cloudflare") {
                                guard !finished else { return }
                                finished = true
                                network?.choice = .cloudflare
                                scanned(.cloudflare)
                            }
                            .font(.yank(.body, weight: .semibold))
                            Text("Find your first invitation with read access to Workers KV in your Cloudflare account.")
                                .font(.yank(.footnote))
                                .foregroundStyle(.white.opacity(0.75))
                                .multilineTextAlignment(.center)
                        }
                        .padding(.horizontal, Space.xl)
                    }
                    Button { recognize(UIPasteboard.general.string) } label: {
                        Text("Paste link")
                            .font(.yank(.body, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: IOSMetric.primaryButtonHeight)
                            .background(Self.pasteButtonFill, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
                    }
                    .padding(.horizontal, Space.xxxl)
                    .padding(.bottom, Space.xl)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .tint(.white)
        .preferredColorScheme(.dark)
    }

    private var viewport: some View {
        let shape = RoundedRectangle(cornerRadius: Self.viewportRadius, style: .continuous)
        return ZStack {
            if !preview {
                PairingCameraView(recognized: recognize, unavailable: cameraUnavailable)
            }
        }
        .frame(width: Self.viewportSize, height: Self.viewportSize)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white, lineWidth: Self.viewportBorder))
        .accessibilityLabel("Camera")
    }

    private func recognize(_ payload: String?) {
        guard !finished else { return }
        guard let link = payload.flatMap(IOSScannedLink.init(parsing:)) else {
            invalid = true
            return
        }
        if let network {
            if let scanChoice {
                network.choice = scanChoice
            } else {
                network.choice = .direct
                switch link {
                case .pairing(let address, _): network.select(for: address)
                case .invite(let invite): network.select(for: invite.address, hint: invite.network)
                case .cloudflare: break
                }
            }
        }
        finished = true
        scanned(link)
    }

    private func cameraUnavailable() {
        guard !finished else { return }
        finished = true
        unavailable()
    }
}

struct PairingCameraView: UIViewControllerRepresentable {
    let recognized: (String?) -> Void
    let unavailable: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(recognized: recognized, unavailable: unavailable)
    }

    func makeUIViewController(context: Context) -> ScannerHost {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        return ScannerHost(scanner: scanner, unavailable: unavailable)
    }

    func updateUIViewController(_ host: ScannerHost, context: Context) {}

    static func dismantleUIViewController(_ host: ScannerHost, coordinator: Coordinator) {
        host.scanner.stopScanning()
        host.scanner.delegate = nil
    }

    final class ScannerHost: UIViewController {
        let scanner: DataScannerViewController
        let unavailable: () -> Void

        init(scanner: DataScannerViewController, unavailable: @escaping () -> Void) {
            self.scanner = scanner
            self.unavailable = unavailable
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(scanner)
            scanner.view.frame = view.bounds
            scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(scanner.view)
            scanner.didMove(toParent: self)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !scanner.isScanning else { return }
            do {
                try scanner.startScanning()
            } catch {
                unavailable()
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            scanner.stopScanning()
            super.viewWillDisappear(animated)
        }
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let recognized: (String?) -> Void
        let unavailable: () -> Void

        init(recognized: @escaping (String?) -> Void, unavailable: @escaping () -> Void) {
            self.recognized = recognized
            self.unavailable = unavailable
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            read(items)
        }

        func dataScanner(_ scanner: DataScannerViewController, didUpdate items: [RecognizedItem], allItems: [RecognizedItem]) {
            read(items)
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            unavailable()
        }

        private func read(_ items: [RecognizedItem]) {
            for item in items {
                if case .barcode(let code) = item { recognized(code.payloadStringValue) }
            }
        }
    }
}
