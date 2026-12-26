import AVFoundation
import AVKit
import ExpoModulesCore
import UIKit

final class MetalHost: UIView {
  override class var layerClass: AnyClass { CAMetalLayer.self }
  var metal: CAMetalLayer { layer as! CAMetalLayer }
}

public final class ClearshotCameraView: ExpoView, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate {
  let onReady = EventDispatcher()
  let onZoom = EventDispatcher()
  let onStatus = EventDispatcher()
  let onPhoto = EventDispatcher()
  let onFail = EventDispatcher()

  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "clearshot.session")
  private let videoQueue = DispatchQueue(label: "clearshot.video", qos: .userInteractive)
  private let photoOutput = AVCapturePhotoOutput()
  private let videoOutput = AVCaptureVideoDataOutput()
  private let host = MetalHost()
  private let preview = AVCaptureVideoPreviewLayer()
  private let ring = UIView(frame: CGRect(x: 0, y: 0, width: 76, height: 76))
  private let tick = UIImpactFeedbackGenerator(style: .medium)

  // Session queue
  private var input: AVCaptureDeviceInput?
  private var configured = false
  private var wantsRunning = true
  private var facing = "back"
  private var torch = false

  // Video queue
  private var cleaner: Cleaner?
  private var camera: AVCaptureDevice?
  private var base: CGFloat = 1
  private var lenses: [CGFloat] = [1]
  private var maxHardware: CGFloat = 1
  private var zoom: CGFloat = 1
  private var target: CGFloat = 1
  private var hardware: CGFloat = 1
  private var raw = false
  private var space = CGColorSpace(name: CGColorSpace.sRGB)!
  private var count = 0
  private var shown = false

  // Main thread
  private var pinchStart: CGFloat = 1
  private var shownZoom: CGFloat = 1
  private var pending: [Int64: (zoom: CGFloat, digital: CGFloat)] = [:]
  private let pendingLock = NSLock()

  public required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    clipsToBounds = true
    backgroundColor = .black
    preview.session = session
    preview.videoGravity = .resizeAspectFill
    layer.addSublayer(preview)
    host.isHidden = true
    host.isUserInteractionEnabled = false
    host.metal.contentsGravity = .resizeAspectFill
    addSubview(host)
    ring.layer.borderColor = UIColor(red: 1, green: 0.33, blue: 0.44, alpha: 1).cgColor
    ring.layer.borderWidth = 2
    ring.layer.cornerRadius = 38
    ring.alpha = 0
    ring.isUserInteractionEnabled = false
    addSubview(ring)
    addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
    addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
    if #available(iOS 17.2, *) {
      let interaction = AVCaptureEventInteraction { [weak self] event in
        if event.phase == .ended { self?.capture() }
      }
      interaction.isEnabled = true
      addInteraction(interaction)
    }
    cleaner = Cleaner(layer: host.metal)
    NotificationCenter.default.addObserver(self, selector: #selector(failed(_:)), name: .AVCaptureSessionRuntimeError, object: session)
    AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
      guard let self = self else { return }
      if ok { self.sessionQueue.async { self.configure() } } else { self.fail("denied") }
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    let s = session
    sessionQueue.async { if s.isRunning { s.stopRunning() } }
  }

  public override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    preview.frame = bounds
    host.frame = bounds
    CATransaction.commit()
  }

  private func fail(_ reason: String) { DispatchQueue.main.async { self.onFail(["reason": reason]) } }

  @objc private func failed(_ note: Notification) {
    sessionQueue.async { if self.wantsRunning, self.configured, !self.session.isRunning { self.session.startRunning() } }
  }

  // MARK: Session

  private func pick() -> AVCaptureDevice? {
    if facing == "front" { return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) }
    for type in [AVCaptureDevice.DeviceType.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera] {
      if let d = AVCaptureDevice.default(type, for: .video, position: .back) { return d }
    }
    return nil
  }

  private func upright(_ connection: AVCaptureConnection?) {
    guard let c = connection else { return }
    if #available(iOS 17.0, *) {
      if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
    } else if c.isVideoOrientationSupported { c.videoOrientation = .portrait }
  }

  private func configure() {
    guard let device = pick(), let next = try? AVCaptureDeviceInput(device: device) else { fail("none"); return }
    session.beginConfiguration()
    session.sessionPreset = .photo
    if let old = input { session.removeInput(old) }
    guard session.canAddInput(next) else { session.commitConfiguration(); fail("busy"); return }
    session.addInput(next)
    input = next
    if !configured {
      videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)]
      videoOutput.alwaysDiscardsLateVideoFrames = true
      videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
      if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
      if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
      configured = true
    }
    photoOutput.maxPhotoQualityPrioritization = .quality
    upright(videoOutput.connection(with: .video))
    upright(photoOutput.connection(with: .video))
    let front = facing == "front"
    if let c = videoOutput.connection(with: .video), c.isVideoMirroringSupported {
      c.automaticallyAdjustsVideoMirroring = false
      c.isVideoMirrored = front
    }
    session.commitConfiguration()
    if #available(iOS 16.0, *) {
      let sizes = device.activeFormat.supportedMaxPhotoDimensions
      let fits = sizes.filter { Int($0.width) * Int($0.height) <= 26_000_000 }
      if let best = (fits.isEmpty ? sizes : fits).max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
        photoOutput.maxPhotoDimensions = best
      }
    }

    let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
    let ultra = device.constituentDevices.first?.deviceType == .builtInUltraWideCamera
    let unit = ultra ? (switches.first ?? 1) : 1
    let steps = ([1] + switches).map { $0 / unit }
    let limit = min(device.activeFormat.videoMaxZoomFactor, device.maxAvailableVideoZoomFactor)
    if (try? device.lockForConfiguration()) != nil {
      device.videoZoomFactor = max(device.minAvailableVideoZoomFactor, min(limit, unit))
      if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
      if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
      if device.isSmoothAutoFocusSupported { device.isSmoothAutoFocusEnabled = false }
      if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 60 && $0.minFrameRate <= 30 }) {
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 60)
      }
      device.unlockForConfiguration()
    }
    let colors = CGColorSpace(name: device.activeColorSpace == .P3_D65 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
    videoQueue.async {
      self.camera = device
      self.base = unit
      self.lenses = steps
      self.maxHardware = limit
      self.zoom = 1; self.target = 1; self.hardware = unit
      self.space = colors
      self.cleaner?.reset()
    }
    if wantsRunning && !session.isRunning { session.startRunning() }
    applyTorch()
    let hasTorch = device.hasTorch
    DispatchQueue.main.async {
      self.host.metal.colorspace = colors
      self.shownZoom = 1
      self.onReady(["minZoom": Double(steps.first ?? 1), "lenses": steps.map { Double($0) }, "torch": hasTorch])
      self.onZoom(["zoom": 1.0])
    }
  }

  func setFacing(_ value: String) {
    sessionQueue.async {
      guard value != self.facing else { return }
      self.facing = value
      if self.configured { self.configure() }
    }
  }

  func setActive(_ value: Bool) {
    sessionQueue.async {
      self.wantsRunning = value
      guard self.configured else { return }
      if value && !self.session.isRunning { self.session.startRunning(); self.applyTorch() }
      if !value && self.session.isRunning { self.session.stopRunning() }
      if value { self.videoQueue.async { self.cleaner?.reset() } }
    }
  }

  func setTorch(_ value: Bool) { sessionQueue.async { self.torch = value; self.applyTorch() } }
  func setRaw(_ value: Bool) { videoQueue.async { self.raw = value } }

  private func applyTorch() {
    guard let d = input?.device, d.hasTorch, d.isTorchAvailable, (try? d.lockForConfiguration()) != nil else { return }
    d.torchMode = torch ? .on : .off
    d.unlockForConfiguration()
  }

  // MARK: Zoom and focus

  func setZoom(_ value: CGFloat, smooth: Bool) {
    videoQueue.async {
      self.target = max(self.lenses.first ?? 1, min(100, value))
      if !smooth { self.zoom = self.target }
    }
    DispatchQueue.main.async { self.shownZoom = max(0.5, min(100, value)) }
  }

  @objc private func pinched(_ g: UIPinchGestureRecognizer) {
    if g.state == .began { pinchStart = shownZoom }
    guard g.state == .began || g.state == .changed else { return }
    videoQueue.async {
      let low = self.lenses.first ?? 1
      DispatchQueue.main.async {
        let z = max(low, min(100, self.pinchStart * g.scale))
        self.setZoom(z, smooth: false)
        self.onZoom(["zoom": Double(z)])
      }
    }
  }

  @objc private func tapped(_ g: UITapGestureRecognizer) {
    let p = g.location(in: self)
    ring.center = p
    ring.alpha = 1
    ring.transform = CGAffineTransform(scaleX: 1.35, y: 1.35)
    UIView.animate(withDuration: 0.2, animations: { self.ring.transform = .identity }) { _ in
      UIView.animate(withDuration: 0.4, delay: 0.7, options: [], animations: { self.ring.alpha = 0 }, completion: nil)
    }
    let spot = preview.captureDevicePointConverted(fromLayerPoint: p)
    sessionQueue.async {
      guard let d = self.input?.device, (try? d.lockForConfiguration()) != nil else { return }
      if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = spot }
      if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
      if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = spot }
      if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
      d.unlockForConfiguration()
    }
  }

  /// Spare picture around the edge, so high zoom can be held steady.
  private func margin(_ z: CGFloat) -> CGFloat { 1 + 0.25 * max(0, min(1, (z - 4) / 8)) }

  private func applyZoom() {
    guard let d = camera else { return }
    zoom = abs(log(target / zoom)) < 0.003 ? target : zoom * pow(target / zoom, 0.3)
    let want = max(d.minAvailableVideoZoomFactor, min(maxHardware, zoom * base / margin(zoom)))
    guard abs(want / hardware - 1) > 0.0005, (try? d.lockForConfiguration()) != nil else { return }
    d.videoZoomFactor = want
    d.unlockForConfiguration()
    hardware = want
  }

  public func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard let buffer = CMSampleBufferGetImageBuffer(sample), let d = camera else { return }
    applyZoom()
    let lens = lenses.last(where: { $0 <= zoom * 1.001 }) ?? 1
    let real = 3024 / max(1, zoom / lens)
    let detail = Float(max(1, CGFloat(min(CVPixelBufferGetWidth(buffer), 1440)) / real))
    let drawn = cleaner?.process(buffer, hardware: hardware, digital: zoom * base / hardware, zoom: zoom, detail: detail, iso: d.iso, raw: raw) ?? false
    if drawn && !shown {
      shown = true
      DispatchQueue.main.async {
        self.host.isHidden = false
        self.preview.connection?.isEnabled = false
      }
    }
    count += 1
    if count % 12 == 0, let c = cleaner {
      let goal = zoom >= 15 ? 28 : zoom >= 5 ? 14 : 4
      let state = zoom >= 5 && c.shake > 0.05 ? "shaky" : c.frames >= goal * 3 / 4 ? "clean" : "cleaning"
      DispatchQueue.main.async { self.onStatus(["state": state]) }
    }
  }

  // MARK: Taking the photo

  func capture() {
    DispatchQueue.main.async {
      self.tick.impactOccurred()
      UIView.animate(withDuration: 0.06, animations: { self.host.alpha = 0.15 }) { _ in UIView.animate(withDuration: 0.16) { self.host.alpha = 1 } }
    }
    videoQueue.async {
      let z = self.zoom, digital = self.zoom * self.base / self.hardware
      // Far zoom: the stacked view holds more real detail than a single photo.
      if z >= 25, let c = self.cleaner, c.frames > 6, let shot = c.snapshot(space: self.space) {
        let colors = self.space
        Polish.queue.async { self.finish(clean: CIImage(cgImage: shot.clean), before: CIImage(cgImage: shot.before), zoom: z, space: colors) }
        return
      }
      self.sessionQueue.async { self.takePhoto(zoom: z, digital: digital) }
    }
  }

  private func takePhoto(zoom: CGFloat, digital: CGFloat) {
    guard session.isRunning, let link = photoOutput.connection(with: .video), link.isActive else { fail("shot"); return }
    let settings = photoOutput.availablePhotoCodecTypes.contains(.hevc)
      ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc]) : AVCapturePhotoSettings()
    settings.photoQualityPrioritization = .quality
    if #available(iOS 16.0, *) { settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions }
    pendingLock.lock()
    pending[settings.uniqueID] = (zoom, digital)
    pendingLock.unlock()
    photoOutput.capturePhoto(with: settings, delegate: self)
  }

  public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
    pendingLock.lock()
    let info = pending.removeValue(forKey: photo.resolvedSettings.uniqueID)
    pendingLock.unlock()
    guard error == nil, let info = info, let data = photo.fileDataRepresentation() else { fail("shot"); return }
    Polish.queue.async {
      guard var image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { self.fail("shot"); return }
      let colors = image.colorSpace
      var details = image.properties
      details[kCGImagePropertyOrientation as String] = 1
      if info.digital > 1.01 {
        let e = image.extent, w = (e.width / info.digital).rounded(), h = (e.height / info.digital).rounded()
        let box = CGRect(x: (e.midX - w / 2).rounded(), y: (e.midY - h / 2).rounded(), width: w, height: h)
        image = image.cropped(to: box).transformed(by: CGAffineTransform(translationX: -box.minX, y: -box.minY))
      }
      let exif = details[kCGImagePropertyExifDictionary as String] as? [String: Any]
      let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? 100
      let clean = Polish.clean(image, iso: iso, amount: 0.5).settingProperties(details)
      self.finish(clean: clean, before: image, zoom: info.zoom, space: colors)
    }
  }

  private func finish(clean: CIImage, before: CIImage, zoom: CGFloat, space: CGColorSpace?) {
    do {
      let result = try Polish.write(clean: clean, before: before, zoom: Double(zoom), space: space)
      DispatchQueue.main.async { self.onPhoto(result) }
    } catch { fail("shot") }
  }
}
