import AVFoundation
import SwiftUI

/// The camera, looking for a server's QR code. It says what it read once, and then stops looking.
struct QRScanner: UIViewControllerRepresentable {
  let found: (String) -> Void

  func makeUIViewController(context: Context) -> ScannerController { ScannerController(found: found) }
  func updateUIViewController(_ controller: ScannerController, context: Context) {}
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  /// The capture session is used on its own queue only, which is what makes handing it there safe.
  private final class Capture: @unchecked Sendable {
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "Swirl.scanner", qos: .userInitiated)

    func start() { queue.async { [self] in if !session.isRunning { session.startRunning() } } }
    func stop() { queue.async { [self] in if session.isRunning { session.stopRunning() } } }
  }

  private let capture = Capture()
  private let found: (String) -> Void
  private var preview: AVCaptureVideoPreviewLayer?
  private var hasFound = false

  init(found: @escaping (String) -> Void) {
    self.found = found
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    let session = capture.session
    guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
    session.addInput(input)
    let output = AVCaptureMetadataOutput()
    guard session.canAddOutput(output) else { return }
    session.addOutput(output)
    output.setMetadataObjectsDelegate(self, queue: .main)
    output.metadataObjectTypes = output.availableMetadataObjectTypes.contains(.qr) ? [.qr] : []
    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    view.layer.addSublayer(layer)
    preview = layer
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    preview?.frame = view.bounds
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    capture.start()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    capture.stop()
  }

  nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
    let codes = metadataObjects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
    // The delegate's queue is the main one, as set above.
    MainActor.assumeIsolated {
      guard !hasFound, let code = codes.first else { return }
      hasFound = true
      capture.stop()
      found(code)
    }
  }
}
