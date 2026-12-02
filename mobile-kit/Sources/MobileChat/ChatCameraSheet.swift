#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit

@MainActor
public struct ChatCameraSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var authorized: Bool?
    private let unavailableMessage: String
    private let settingsLabel: String
    private let closeLabel: String
    private let identifierPrefix: String
    private let onCapture: (UIImage) -> Void

    public init(unavailableMessage: String, settingsLabel: String, closeLabel: String,
                identifierPrefix: String, onCapture: @escaping (UIImage) -> Void) {
        self.unavailableMessage = unavailableMessage
        self.settingsLabel = settingsLabel
        self.closeLabel = closeLabel
        self.identifierPrefix = identifierPrefix
        self.onCapture = onCapture
    }

    public var body: some View {
        Group {
            if authorized == true {
                CameraCapture { image in
                    dismiss()
                    if let image { onCapture(image) }
                }
                .ignoresSafeArea()
            } else if authorized == false {
                unavailable
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await requestCamera() }
    }

    private var unavailable: some View {
        VStack(spacing: 20) {
            Image(systemName: "camera").font(.system(size: 40)).accessibilityHidden(true)
            Text(unavailableMessage).multilineTextAlignment(.center)
            if AVCaptureDevice.authorizationStatus(for: .video) == .denied,
               let url = URL(string: UIApplication.openSettingsURLString) {
                Button(settingsLabel) { openURL(url) }
            }
            Button(closeLabel) { dismiss() }
                .accessibilityIdentifier("\(identifierPrefix).camera.close")
        }
        .padding(28)
    }

    private func requestCamera() async {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            authorized = false
            return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            authorized = await AVCaptureDevice.requestAccess(for: .video)
        } else {
            authorized = status == .authorized
        }
    }
}

@MainActor
private struct CameraCapture: UIViewControllerRepresentable {
    let completion: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let completion: (UIImage?) -> Void

        init(completion: @escaping (UIImage?) -> Void) { self.completion = completion }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            completion(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { completion(nil) }
    }
}
#endif
