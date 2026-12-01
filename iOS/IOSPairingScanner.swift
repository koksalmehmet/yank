// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import AVFoundation
import SwiftUI
import VisionKit

@MainActor
enum IOSPairingCamera {
    static let unavailableMessage = "Allow the camera in Settings to scan, or type the code."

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

struct IOSPairingScanner: View {
    let preview: Bool
    let initiallyInvalid: Bool
    let cancel: () -> Void
    let unavailable: () -> Void
    let scanned: (SyncServerAddress, String) -> Void
    @State private var invalid = false
    @State private var finished = false

    private static let invalidMessage = "That is not a Yank pairing code."

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                if preview {
                    Color.black.ignoresSafeArea()
                } else {
                    PairingCameraView(recognized: recognize, unavailable: cameraUnavailable)
                        .ignoresSafeArea(edges: .bottom)
                }
                if initiallyInvalid || invalid {
                    Text(Self.invalidMessage)
                        .font(.yank(.body))
                        .multilineTextAlignment(.center)
                        .padding(Space.lg)
                        .background(Color.yankRaised, in: RoundedRectangle(cornerRadius: Radius.md))
                        .padding(Space.xl)
                        .onAppear { AccessibilityNotification.Announcement(Self.invalidMessage).post() }
                }
            }
            .navigationTitle("Scan QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel)
                }
            }
        }
    }

    private func recognize(_ payload: String?) {
        guard !finished else { return }
        let prefix = "yank-pair:"
        if let payload, payload.hasPrefix(prefix) {
            let parts = payload.dropFirst(prefix.count).split(separator: "#", omittingEmptySubsequences: false)
            if parts.count == 2,
               let address = try? SyncServerAddress(String(parts[0])),
               !parts[1].contains(where: { $0.isWhitespace || $0 == "-" }),
               (try? YankSync(primitives: AppleSyncPrimitives()).readPairingCode(String(parts[1]))) != nil {
                finished = true
                scanned(address, YankSyncPresentation.groupedCode(String(parts[1])))
                return
            }
        }
        invalid = true
    }

    private func cameraUnavailable() {
        guard !finished else { return }
        finished = true
        unavailable()
    }
}

private struct PairingCameraView: UIViewControllerRepresentable {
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
