import AVFoundation
import AVKit
import ExpoModulesCore
import UIKit

final class MetalHost: UIView {
  override class var layerClass: AnyClass { CAMetalLayer.self }
  var metal: CAMetalLayer { layer as! CAMetalLayer }
}

public final class ClearshotCameraView: ExpoView, AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate, AVCaptureDepthDataOutputDelegate {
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
  private let depthOutput = AVCaptureDepthDataOutput()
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
  private var turnerStore: AnyObject?
  private var sizeStore = CMVideoDimensions(width: 0, height: 0)
  private var blendSize = CMVideoDimensions(width: 0, height: 0)
  private var far = false
  private var quick = true
  private var night = "off"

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
  private var count = 0
  private var shown = false
  private var waiting: Date?
  private var distance = false
  private var nightLook = 0
  private var dim = false
  private var space = CGColorSpace(name: CGColorSpace.sRGB)!

  // Main thread
  private var pinchStart: CGFloat = 1
  private var shownZoom: CGFloat = 1
  private var pending: [Int64: Burst] = [:]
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

  private var lidarCamera: AVCaptureDevice? {
    guard #available(iOS 15.4, *) else { return nil }
    return AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
  }

  private func pick() -> AVCaptureDevice? {
    if night == "lidar", let d = lidarCamera { return d }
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
    linkDepth()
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
        sizeStore = best
        // Around 12MP is where the sensor gathers most light per pixel.
        blendSize = sizes.filter { Int($0.width) * Int($0.height) >= 11_000_000 }.min(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) ?? best
        photoOutput.maxPhotoDimensions = sizes.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) ?? best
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
      if night != "lidar", device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 60 && $0.minFrameRate <= 30 }) {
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
      self.waiting = nil
      self.cleaner?.reset()
    }
    if night == "lidar" { chooseDepth(device) }
    if wantsRunning && !session.isRunning { session.startRunning() }
    applyTorch()
    applyFocusRange()
    let hasTorch = device.hasTorch
    DispatchQueue.main.async {
      if #available(iOS 17.0, *) {
        let made = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: self.preview)
        self.sessionQueue.async { self.turnerStore = made }
      }
      self.host.metal.colorspace = colors
      self.shownZoom = 1
      self.onReady(["minZoom": Double(steps.first ?? 1), "lenses": steps.map { Double($0) }, "torch": hasTorch, "lidar": self.lidarCamera != nil])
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

  @available(iOS 17.0, *)
  private var turner: AVCaptureDevice.RotationCoordinator? { turnerStore as? AVCaptureDevice.RotationCoordinator }
  private var usualSize: CMVideoDimensions { sizeStore }

  /// Distance mode: focus only on far things, and use faster shutter speeds to stop hand shake.
  func setDistance(_ value: Bool) {
    videoQueue.async { self.distance = value }
    sessionQueue.async { self.far = value; self.quick = (self.input?.device.iso ?? 0) < 600; self.applyFocusRange() }
  }

  /// "off", "colour", "green" or "lidar".
  func setNight(_ value: String) {
    sessionQueue.async {
      guard value != self.night else { return }
      let swap = (value == "lidar") != (self.night == "lidar")
      self.night = value
      let look = value == "colour" ? 1 : value == "green" ? 2 : value == "lidar" ? 3 : 0
      self.videoQueue.async { self.nightLook = look }
      guard self.configured else { return }
      if swap { self.configure() } else { self.applyFocusRange() }
    }
  }

  private func applyFocusRange() {
    guard let d = input?.device, (try? d.lockForConfiguration()) != nil else { return }
    defer { d.unlockForConfiguration() }
    if d.isAutoFocusRangeRestrictionSupported { d.autoFocusRangeRestriction = far ? .far : .none }
    if night == "lidar" { return }
    let format = d.activeFormat, ranges = format.videoSupportedFrameRateRanges
    if d.isLowLightBoostSupported { d.automaticallyEnablesLowLightBoostWhenAvailable = night != "off" }
    if night != "off", let slowest = ranges.map({ $0.maxFrameDuration }).max(by: { CMTimeCompare($0, $1) < 0 }) {
      // Up to a sixth of a second of light in each frame, only when it's dark enough to need it.
      let frame = CMTimeMinimum(slowest, CMTime(value: 1, timescale: 6))
      d.activeVideoMaxFrameDuration = frame
      if ranges.contains(where: { $0.maxFrameRate >= 30 }) { d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30) }
      d.activeMaxExposureDuration = CMTimeMaximum(format.minExposureDuration, CMTimeMinimum(format.maxExposureDuration, frame))
      d.setExposureTargetBias(min(d.maxExposureTargetBias, 1.5), completionHandler: nil)
      return
    }
    d.activeVideoMaxFrameDuration = .invalid
    d.activeVideoMinFrameDuration = ranges.contains(where: { $0.maxFrameRate >= 60 && $0.minFrameRate <= 30 }) ? CMTime(value: 1, timescale: 60) : .invalid
    d.setExposureTargetBias(0, completionHandler: nil)
    if far && quick {
      d.activeMaxExposureDuration = CMTimeMaximum(format.minExposureDuration, CMTimeMinimum(format.maxExposureDuration, CMTime(value: 1, timescale: 120)))
    } else {
      d.activeMaxExposureDuration = .invalid
    }
  }

  // MARK: LiDAR

  /// Adds or removes the depth stream to match the current mode. Called while the session is being configured.
  private func linkDepth() {
    if night == "lidar" {
      depthOutput.isFilteringEnabled = true
      depthOutput.alwaysDiscardsLateDepthData = true
      depthOutput.setDelegate(self, callbackQueue: videoQueue)
      if !session.outputs.contains(depthOutput), session.canAddOutput(depthOutput) { session.addOutput(depthOutput) }
    } else if session.outputs.contains(depthOutput) {
      session.removeOutput(depthOutput)
    }
  }

  private func chooseDepth(_ device: AVCaptureDevice) {
    let half = device.activeFormat.supportedDepthDataFormats.filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat16 }
    let best = half.max { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }
    guard let format = best, (try? device.lockForConfiguration()) != nil else { return }
    device.activeDepthDataFormat = format
    device.unlockForConfiguration()
  }

  public func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depth: AVDepthData, timestamp: CMTime, connection: AVCaptureConnection) {
    guard nightLook == 3 else { return }
    zoom = abs(log(target / zoom)) < 0.003 ? target : zoom * pow(target / zoom, 0.3)
    let map = depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16).depthDataMap
    if cleaner?.show(depth: map, zoom: min(6, zoom)) == true { reveal() }
    if waiting != nil { release() }
    count += 1
    if count % 12 == 0 { DispatchQueue.main.async { self.onStatus(["state": "lidar"]) } }
  }

  private func reveal() {
    guard !shown else { return }
    shown = true
    DispatchQueue.main.async {
      self.host.isHidden = false
      self.preview.connection?.isEnabled = false
    }
  }

  /// In the dark a fast shutter only gives a black picture, so let it slow down again.
  private func matchShutterToLight() {
    guard far, night == "off", let d = input?.device else { return }
    let next = quick ? d.iso < 1200 : Double(d.iso) * d.exposureDuration.seconds * 120 < 500
    if next != quick { quick = next; applyFocusRange() }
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
    guard let buffer = CMSampleBufferGetImageBuffer(sample), let d = camera, nightLook != 3 else { return }
    applyZoom()
    let lens = lenses.last(where: { $0 <= zoom * 1.001 }) ?? 1
    let real = 3024 / max(1, zoom / lens)
    let detail = Float(max(1, CGFloat(min(CVPixelBufferGetWidth(buffer), 1440)) / real))
    let drawn = cleaner?.process(buffer, hardware: hardware, digital: zoom * base / hardware, zoom: zoom, detail: detail, iso: d.iso, raw: raw, night: nightLook) ?? false
    if drawn { reveal() }
    // Two thresholds, so it doesn't flicker on and off at the edge.
    dim = nightLook == 0 && d.torchMode != .on && d.iso > (dim ? 500 : 800)
    if let limit = waiting, Date() >= limit || ((cleaner?.shake ?? 0) < 0.012 && (nightLook == 0 || (cleaner?.frames ?? 0) >= 24)) { release() }
    count += 1
    if distance && count % 40 == 0 { sessionQueue.async { self.matchShutterToLight() } }
    if count % 12 == 0, let c = cleaner {
      let goal = nightLook > 0 ? 32 : zoom >= 15 ? 28 : zoom >= 5 ? 14 : 4
      let low = dim
      let state = zoom >= 5 && c.shake > 0.05 ? "shaky" : c.frames >= goal * 3 / 4 ? "clean" : "cleaning"
      DispatchQueue.main.async { self.onStatus(["state": state, "dim": low]) }
    }
  }

  // MARK: Taking the photo

  /// Zoomed in, waits up to 0.8s for the steadiest moment, then takes three and keeps the sharpest.
  func capture() {
    DispatchQueue.main.async { self.tick.impactOccurred() }
    videoQueue.async {
      guard self.waiting == nil else { self.fail("skip"); return }
      self.waiting = Date().addingTimeInterval(self.nightLook > 0 ? 2.5 : (self.zoom >= 6 || self.dim) && self.cleaner != nil ? 0.8 : 0)
      if !self.shown { self.release() }
    }
  }

  private func release() {
    waiting = nil
    let z = zoom, digital = zoom * base / hardware, far = distance
    let lens = lenses.last(where: { $0 <= z * 1.001 }) ?? 1
    let full = far && z / lens < 1.4 && (camera?.iso ?? 999) < 250
    DispatchQueue.main.async {
      UIView.animate(withDuration: 0.06, animations: { self.host.alpha = 0.15 }) { _ in UIView.animate(withDuration: 0.16) { self.host.alpha = 1 } }
    }
    // In the dark, the blended view has gathered far more light than one photo can.
    if nightLook > 0, let c = cleaner, let shot = c.snapshot(space: space) {
      let colors = space
      Polish.queue.async {
        do {
          let result = try Polish.write(clean: CIImage(cgImage: shot.view), before: CIImage(cgImage: shot.before), zoom: Double(z), space: colors)
          DispatchQueue.main.async { self.onPhoto(result) }
        } catch { self.fail("shot") }
      }
      return
    }
    let blend = dim
    sessionQueue.async { self.takePhotos(Burst(zoom: z, digital: digital, distance: far, blend: blend, count: blend ? 5 : z >= 6 ? 3 : 1), full: full && !blend) }
  }

  private func takePhotos(_ burst: Burst, full: Bool) {
    guard session.isRunning, let link = photoOutput.connection(with: .video), link.isActive else { fail("shot"); return }
    if #available(iOS 17.0, *), let angle = turner?.videoRotationAngleForHorizonLevelCapture, link.isVideoRotationAngleSupported(angle) {
      link.videoRotationAngle = angle
    }
    for _ in 0..<burst.count {
      let settings = photoOutput.availablePhotoCodecTypes.contains(.hevc)
        ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc]) : AVCapturePhotoSettings()
      settings.photoQualityPrioritization = .quality
      if #available(iOS 16.0, *) { settings.maxPhotoDimensions = full ? photoOutput.maxPhotoDimensions : burst.blend ? blendSize : usualSize }
      pendingLock.lock()
      pending[settings.uniqueID] = burst
      pendingLock.unlock()
      photoOutput.capturePhoto(with: settings, delegate: self)
    }
  }

  public func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolved: AVCaptureResolvedPhotoSettings, error: Error?) {
    pendingLock.lock()
    let burst = pending.removeValue(forKey: resolved.uniqueID)
    pendingLock.unlock()
    guard let b = burst else { return }
    Polish.queue.async {
      b.done += 1
      if b.done == b.count { self.develop(b) }
    }
  }

  public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
    pendingLock.lock()
    let burst = pending[photo.resolvedSettings.uniqueID]
    pendingLock.unlock()
    guard error == nil, let b = burst, let data = photo.fileDataRepresentation() else { return }
    Polish.queue.async {
      autoreleasepool {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return }
        let score = b.count > 1 ? Polish.crispness(image) : 1
        if b.blend { b.frames.append((score, data)) }
        if score > b.score { b.score = score; b.best = data }
      }
    }
  }

  private func develop(_ burst: Burst) {
    autoreleasepool {
      guard let data = burst.best, var image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { fail("shot"); return }
      burst.best = nil
      let single = image
      let colors = image.colorSpace
      var details = image.properties
      details[kCGImagePropertyOrientation as String] = 1
      var merged = 1
      if burst.blend, burst.frames.count > 1 {
        let others = burst.frames.filter { $0.data != data }.map { $0.data }
        (image, merged) = LowLight.merge(image, others)
      }
      burst.frames = []
      var before = single
      if burst.digital > 1.01 {
        let e = image.extent, w = (e.width / burst.digital).rounded(), h = (e.height / burst.digital).rounded()
        let box = CGRect(x: (e.midX - w / 2).rounded(), y: (e.midY - h / 2).rounded(), width: w, height: h)
        let move = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        image = image.cropped(to: box).transformed(by: move)
        before = single.cropped(to: box).transformed(by: move)
      }
      let exif = details[kCGImagePropertyExifDictionary as String] as? [String: Any]
      let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? 100
      let lifted = merged > 1 ? LowLight.lift(image) : image
      let clean = Polish.clean(lifted, iso: iso / Double(merged), amount: burst.distance || burst.blend ? 0.7 : 0.5, zoom: Double(burst.zoom), distance: burst.distance).settingProperties(details)
      do {
        let result = try Polish.write(clean: clean, before: before, zoom: Double(burst.zoom), space: colors)
        DispatchQueue.main.async { self.onPhoto(result) }
      } catch { fail("shot") }
    }
  }
}

/// One press of the shutter. Only touched on the polish queue once shooting starts.
final class Burst {
  let zoom: CGFloat, digital: CGFloat, distance: Bool, blend: Bool, count: Int
  var frames: [(score: Double, data: Data)] = []
  var done = 0
  var score = 0.0
  var best: Data?
  init(zoom: CGFloat, digital: CGFloat, distance: Bool, blend: Bool, count: Int) {
    self.zoom = zoom; self.digital = digital; self.distance = distance; self.blend = blend; self.count = count
  }
}
