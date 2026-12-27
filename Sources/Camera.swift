import AppKit
import AVFoundation
import CoreImage
import SwiftUI

/// Receives video from the S1, detects "page turned, then still", and captures automatically
final class Camera: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
  enum Phase: Equatable { case noCamera, denied, idle, moving, settling(Double), captured, same, noPage
    var text: String { switch self {
      case .noCamera: "S1 not found. Check the USB connection"
      case .denied: "Camera access is not allowed (System Settings → Privacy & Security → Camera)"
      case .idle: "Waiting"
      case .moving: "Moving…"
      case .settling: "Hold still…"
      case .captured: "Captured. Turn to the next page"
      case .same: "Same page. Turn to the next page"
      case .noPage: "No book or document found"
    } }
    var color: Color { switch self { case .captured: .green; case .settling: .orange; case .noCamera, .denied, .noPage: .red; default: .gray } }
  }
  @Published var phase: Phase = .noCamera
  @Published var motion: Double = 0

  let session = AVCaptureSession()
  /// Delivers the captured image (called on the capture queue)
  var onCapture: ((CGImage, _ auto: Bool) -> Void)?

  /// Shutter sound built into macOS
  private static let shutter = NSSound(contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Shutter.aif", byReference: true) ?? NSSound(named: "Tink")

  private let q = DispatchQueue(label: "s1.camera")
  private var device: AVCaptureDevice?
  // Everything below is only accessed on q
  private var auto = false, still = 1.0, sensitivity = 1.0
  private var manual = false, sawMotion = true, lastMove = Date.distantPast
  private var prev = [Float](), lastShot = [Float]()
  private var frame = 0

  func start() {
    AVCaptureDevice.requestAccess(for: .video) { ok in
      if ok { self.q.async { self.connect() } } else { self.set(.denied) }
    }
    let nc = NotificationCenter.default
    nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { _ in self.q.async { self.connect() } }
    nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { n in
      let id = (n.object as? AVCaptureDevice)?.uniqueID
      self.q.async { if id == self.device?.uniqueID { self.session.stopRunning(); self.device = nil; self.set(.noCamera) } }
    }
  }
  func configure(auto: Bool, still: Double, sensitivity: Double) {
    q.async {
      if auto && !self.auto { self.sawMotion = true; self.lastMove = Date() }
      self.auto = auto; self.still = still; self.sensitivity = sensitivity
    }
  }
  func shoot() { q.async { self.manual = true } }
  /// Allow a page that was undone to be captured again
  func forgetLast() { q.async { self.lastShot = [] } }

  private func set(_ p: Phase) { DispatchQueue.main.async { if self.phase != p { self.phase = p } } }

  private func connect() {
    guard device == nil else { return }
    let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
    guard let d = all.first(where: { $0.modelID.contains("VendorID_3141 ProductID_2064") }) ?? all.first(where: { $0.localizedName.contains("Document Scanner") }),
          let input = try? AVCaptureDeviceInput(device: d) else { set(.noCamera); return }
    func area(_ f: AVCaptureDevice.Format) -> Int { let s = CMVideoFormatDescriptionGetDimensions(f.formatDescription); return Int(s.width) * Int(s.height) }
    func fps(_ f: AVCaptureDevice.Format) -> Double { f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0 }
    guard let best = d.formats.max(by: { (area($0), fps($0)) < (area($1), fps($1)) }) else { return }
    session.beginConfiguration()
    session.inputs.forEach(session.removeInput); session.outputs.forEach(session.removeOutput)
    if session.canAddInput(input) { session.addInput(input) }
    let out = AVCaptureVideoDataOutput(), s = CMVideoFormatDescriptionGetDimensions(best.formatDescription)
    out.alwaysDiscardsLateVideoFrames = true
    if session.canAddOutput(out) { session.addOutput(out) }
    out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Int(s.width), kCVPixelBufferHeightKey as String: Int(s.height)]
    out.setSampleBufferDelegate(self, queue: q)
    session.commitConfiguration()
    do { try d.lockForConfiguration() } catch { return }
    d.activeFormat = best
    session.startRunning()
    d.unlockForConfiguration()
    device = d; prev = []; sawMotion = true; lastMove = Date()
    set(.idle)
  }

  /// Reduce the frame to a 96x72 brightness grid
  private func signature(_ b: CVPixelBuffer) -> [Float] {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else { return [] }
    let W = CVPixelBufferGetWidth(b), H = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b)
    let gw = 96, gh = 72, cw = W / gw, ch = H / gh
    var out = [Float](repeating: 0, count: gw * gh)
    for j in 0..<gh { for i in 0..<gw {
      var s = 0, n = 0
      for y in stride(from: j * ch, to: (j + 1) * ch, by: 4) { for x in stride(from: i * cw, to: (i + 1) * cw, by: 4) { s += Int(base[y * row + x * 4 + 1]); n += 1 } }
      out[j * gw + i] = Float(s) / Float(max(1, n))
    } }
    return out
  }
  /// Share of cells that changed, after subtracting overall brightness changes from auto exposure
  private func change(_ a: [Float], _ b: [Float], over t: Float) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 1 }
    let d = zip(a, b).map { $0 - $1 }, med = d.sorted()[d.count / 2]
    return Double(d.filter { abs($0 - med) > t }.count) / Double(d.count)
  }

  func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
    guard let b = CMSampleBufferGetImageBuffer(sb) else { return }
    frame += 1
    let sig = signature(b), now = Date()
    let m = change(sig, prev, over: 8)
    prev = sig
    if frame % 3 == 0 { DispatchQueue.main.async { self.motion = m } }
    if manual { manual = false; take(b, sig, auto: false); return }
    guard auto else { set(.idle); return }
    if m > 0.004 / sensitivity { lastMove = now; sawMotion = true; set(.moving); return }
    guard sawMotion else { return }
    let t = now.timeIntervalSince(lastMove)
    if t < still { set(.settling(min(1, (t / still * 10).rounded() / 10))); return }
    sawMotion = false
    if !lastShot.isEmpty, change(sig, lastShot, over: 8) < 0.02 { set(.same); return }
    take(b, sig, auto: true)
  }
  private func take(_ b: CVPixelBuffer, _ sig: [Float], auto: Bool) {
    guard let cg = Core.render(CIImage(cvPixelBuffer: b)) else { return }
    if auto && !PageFinder(cg).found { set(.noPage); return }
    lastShot = sig; sawMotion = false
    set(.captured)
    DispatchQueue.main.async { Self.shutter?.stop(); Self.shutter?.play() }
    onCapture?(cg, auto)
  }
}

struct Preview: NSViewRepresentable {
  let session: AVCaptureSession
  func makeNSView(context: Context) -> NSView {
    let v = NSView(); v.wantsLayer = true
    let l = AVCaptureVideoPreviewLayer(session: session); l.videoGravity = .resizeAspect; l.backgroundColor = NSColor.black.cgColor
    v.layer = l
    return v
  }
  func updateNSView(_ v: NSView, context: Context) {}
}
