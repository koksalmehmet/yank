// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

import Accessibility
import PhotosUI
import SwiftUI
import Vision

/// What a photo of a QR code says, read with Vision.
enum IOSQRCodeDetector {
    static func payload(inPhoto data: Data) async throws -> String? {
        try await Task.detached(priority: .userInitiated) {
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            try VNImageRequestHandler(data: data).perform([request])
            return request.results?.compactMap(\.payloadStringValue).first { !$0.isEmpty }
        }.value
    }
}

/// Read QR code: the camera, or a photo of a code. What the code holds goes to `read`.
struct IOSQRCodeReader: View {
    let read: (String) -> Void
    let close: () -> Void
    @State private var cameraAllowed: Bool?
    @State private var photo: PhotosPickerItem?
    @State private var message: String?
    @State private var finished = false

    private static let viewportSize: CGFloat = 280
    private static let viewportRadius: CGFloat = 28
    private static let viewportBorder: CGFloat = 4
    private static let buttonFill = Color(white: 0.165)
    private static let cameraBlockedMessage = "Allow the camera in Settings to scan, or choose a photo."
    private static let noCodeMessage = "No QR code found."
    private static let unreadablePhotoMessage = "Yank couldn’t read that photo."

    var body: some View {
        VStack(spacing: Space.xxxl) {
            IOSAddDeviceHeader(title: "Read QR code", close: close)
            Spacer(minLength: 0)
            viewport
            if let message {
                Text(message)
                    .font(.yank(.subheadline))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, Space.xl)
                    .onAppear { AccessibilityNotification.Announcement(message).post() }
            }
            Spacer(minLength: 0)
            PhotosPicker(selection: $photo, matching: .images) {
                Text("Choose photo")
                    .font(.yank(.body, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: IOSMetric.primaryButtonHeight)
                    .background(Self.buttonFill, in: RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous))
            }
            .padding(.horizontal, Space.xxxl)
            .padding(.bottom, Space.xl)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .tint(.white)
        .preferredColorScheme(.dark)
        .task { cameraAllowed = await IOSPairingCamera.requestAccess() }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task { await readPhoto(item) }
        }
    }

    private var viewport: some View {
        let shape = RoundedRectangle(cornerRadius: Self.viewportRadius, style: .continuous)
        return ZStack {
            if cameraAllowed == true {
                PairingCameraView(recognized: recognize, unavailable: cameraUnavailable)
            }
        }
        .frame(width: Self.viewportSize, height: Self.viewportSize)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white, lineWidth: Self.viewportBorder))
        .accessibilityLabel("Camera")
        .onChange(of: cameraAllowed) { _, allowed in
            if allowed == false { cameraUnavailable() }
        }
    }

    private func recognize(_ payload: String?) {
        guard !finished, let payload, !payload.isEmpty else { return }
        finished = true
        read(payload)
    }

    private func cameraUnavailable() {
        message = Self.cameraBlockedMessage
    }

    private func readPhoto(_ item: PhotosPickerItem) async {
        defer { photo = nil }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                message = Self.unreadablePhotoMessage
                return
            }
            guard let payload = try await IOSQRCodeDetector.payload(inPhoto: data) else {
                message = Self.noCodeMessage
                return
            }
            recognize(payload)
        } catch {
            clipStoreLog.error("Could not read a photo for a QR code.")
            message = Self.unreadablePhotoMessage
        }
    }
}
