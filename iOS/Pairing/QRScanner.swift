import AVFoundation
import SwiftUI

struct QRScanner: View {
    let receive: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var permission = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if failed || permission == .denied || permission == .restricted {
                    ContentUnavailableView("Camera unavailable", systemImage: "camera.fill",
                        description: Text("Enter the address and code manually, or check camera access in Settings."))
                } else if permission == .authorized {
                    VStack {
                        CameraPreview { value in
                            if let value {
                                receive(value)
                                dismiss()
                            } else {
                                failed = true
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .accessibilityHidden(true)
                        Text("Point the camera at the QR code shown in Conductor on your Mac.")
                            .multilineTextAlignment(.center).padding()
                    }.padding()
                } else {
                    ProgressView("Requesting camera access")
                }
            }
            .navigationTitle("Scan QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Enter Manually") { dismiss() }
                }
            }
        }
        .task {
            if permission == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                permission = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let receive: @MainActor (String?) -> Void

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeCoordinator() -> Scanner { Scanner(receive: receive) }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        let layer = view.layer as! AVCaptureVideoPreviewLayer
        layer.videoGravity = .resizeAspectFill
        layer.session = context.coordinator.session
        context.coordinator.start()
        return view
    }

    func updateUIView(_ uiView: Preview, context: Context) {}

    static func dismantleUIView(_ uiView: Preview, coordinator: Scanner) {
        coordinator.stop()
    }

    // Session setup and blocking start/stop calls are serialized off the main thread.
    final class Scanner: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "Conductor.QR")
        @MainActor private var receive: ((String?) -> Void)?

        @MainActor init(receive: @escaping @MainActor (String?) -> Void) {
            self.receive = receive
        }

        func start() {
            queue.async { [self] in
                let output = AVCaptureMetadataOutput()
                guard let camera = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: camera),
                      session.canAddInput(input) else { return finish(nil) }
                session.addInput(input)
                guard session.canAddOutput(output) else { return finish(nil) }
                session.addOutput(output)
                guard output.availableMetadataObjectTypes.contains(.qr) else { return finish(nil) }
                output.setMetadataObjectsDelegate(self, queue: queue)
                output.metadataObjectTypes = [.qr]
                session.startRunning()
                if !session.isRunning { finish(nil) }
            }
        }

        @MainActor func stop() {
            receive = nil
            queue.async { [self] in session.stopRunning() }
        }

        private func finish(_ value: String?) {
            DispatchQueue.main.async { [weak self] in
                let deliver = self?.receive
                self?.stop()
                deliver?(value)
            }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            if let value = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue {
                finish(value)
            }
        }
    }
}
