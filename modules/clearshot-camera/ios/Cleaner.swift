import AVFoundation
import CoreImage
import Metal
import QuartzCore
import UIKit

/// Live clean-up. Every method runs on the camera's video queue unless noted.
final class Cleaner {
  struct Look { var lo: Float = 0; var hi: Float = 1; var gamma: Float = 1 }

  private let device: MTLDevice
  private let commands: MTLCommandQueue
  private var cache: CVMetalTextureCache?
  private let stackPipe: MTLRenderPipelineState
  private let finishPipe: MTLRenderPipelineState
  private let rawPipe: MTLRenderPipelineState
  private let depthPipe: MTLRenderPipelineState
  private typealias Pass = (pipe: MTLRenderPipelineState, textures: [MTLTexture], values: [SIMD4<Float>])
  private var lastView: Pass?
  private var lastRaw: Pass?
  private var held: [Any] = []
  private var night = 0
  private let inflight = DispatchSemaphore(value: 2)
  private weak var layer: CAMetalLayer?

  private var history: [MTLTexture] = []
  private var current = 0
  private var width = 0, height = 0

  private static let grid = 64
  private static let reach = 8
  private var previousGray: [Float] = []
  private var grayZoom: CGFloat = -1
  private var previousCrop: (c: SIMD2<Float>, z: SIMD2<Float>)?
  private var offset = SIMD2<Float>(0, 0)
  private var look = Look()

  private(set) var frames = 0
  private(set) var shake: Float = 0

  init?(layer: CAMetalLayer) {
    guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue(),
          let library = Cleaner.library(device) else { return nil }
    func pipe(_ fragment: String, _ format: MTLPixelFormat) -> MTLRenderPipelineState? {
      let d = MTLRenderPipelineDescriptor()
      d.vertexFunction = library.makeFunction(name: "cs_vertex")
      d.fragmentFunction = library.makeFunction(name: fragment)
      d.colorAttachments[0].pixelFormat = format
      return try? device.makeRenderPipelineState(descriptor: d)
    }
    guard let a = pipe("cs_stack", .rgba16Float), let b = pipe("cs_finish", .bgra8Unorm), let c = pipe("cs_raw", .bgra8Unorm), let e = pipe("cs_depth", .bgra8Unorm) else { return nil }
    self.device = device
    self.commands = commands
    stackPipe = a; finishPipe = b; rawPipe = c; depthPipe = e
    self.layer = layer
    layer.device = device
    layer.pixelFormat = .bgra8Unorm
    layer.framebufferOnly = true
    layer.maximumDrawableCount = 3
    guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess else { return nil }
  }

  private static func library(_ device: MTLDevice) -> MTLLibrary? {
    for host in [Bundle(for: Cleaner.self), Bundle.main] {
      if let url = host.url(forResource: "ClearshotShaders", withExtension: "bundle"), let bundle = Bundle(url: url),
         let library = try? device.makeDefaultLibrary(bundle: bundle) { return library }
    }
    return nil
  }

  func reset() {
    lastView = nil
    lastRaw = nil
    held = []
    previousCrop = nil
    previousGray = []
    offset = SIMD2<Float>(0, 0)
    frames = 0
  }

  private func texture(_ buffer: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
    guard let cache = cache else { return nil }
    var out: CVMetalTexture?
    CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format,
      CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &out)
    return out
  }

  private func allocate(_ w: Int, _ h: Int) {
    width = w; height = h
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
    d.usage = [.renderTarget, .shaderRead]
    d.storageMode = .private
    history = (0..<2).compactMap { _ in device.makeTexture(descriptor: d) }
    layer?.drawableSize = CGSize(width: w, height: h)
    reset()
  }

  /// Returns the scene's movement since the last frame, as a fraction of the frame.
  private func motion(_ buffer: CVPixelBuffer, zoom: CGFloat) -> SIMD2<Float> {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return SIMD2<Float>(0, 0) }
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
    let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let n = Cleaner.grid, r = Cleaner.reach, cell = min(w, h) / n
    guard cell >= 4 else { return SIMD2<Float>(0, 0) }
    let x0 = (w - cell * n) / 2, y0 = (h - cell * n) / 2, step = cell / 4
    var gray = [Float](repeating: 0, count: n * n)
    var bins = [Int](repeating: 0, count: 256)
    var mean: Float = 0
    for gy in 0..<n {
      for gx in 0..<n {
        var sum = 0
        for j in 0..<4 {
          let line = (y0 + gy * cell + j * step) * row + x0 + gx * cell
          for i in 0..<4 { sum += Int(bytes[line + i * step]) }
        }
        let v = Float(sum) / 16
        gray[gy * n + gx] = v
        bins[min(255, sum / 16)] += 1
        mean += v
      }
    }
    mean /= Float(n * n)
    light(bins, total: n * n, mean: mean)
    for i in 0..<gray.count { gray[i] -= mean }

    let old = previousGray
    previousGray = gray
    guard old.count == gray.count, abs(zoom - grayZoom) < 0.001 else { grayZoom = zoom; return SIMD2<Float>(0, 0) }

    let k = 2 * r + 1
    var cost = [Float](repeating: 0, count: k * k)
    var best = 0
    var average: Float = 0
    gray.withUnsafeBufferPointer { g in
      old.withUnsafeBufferPointer { p in
        for dy in -r...r {
          for dx in -r...r {
            var s: Float = 0
            var y = r
            while y < n - r {
              var x = r
              let a = (y + dy) * n + dx, b = y * n
              while x < n - r { s += abs(g[a + x] - p[b + x]); x += 2 }
              y += 2
            }
            let i = (dy + r) * k + dx + r
            cost[i] = s
            average += s
            if s < cost[best] { best = i }
          }
        }
      }
    }
    average /= Float(k * k)
    let centre = r * k + r
    if cost[best] > average * 0.8 || average < (night > 0 ? 90 : 700) { return SIMD2<Float>(0, 0) }
    if cost[centre] <= cost[best] * 1.02 { best = centre }
    let bx = best % k, by = best / k
    func sub(_ a: Float, _ b: Float, _ c: Float) -> Float {
      let q = a - 2 * b + c
      return q > 0 ? max(-0.5, min(0.5, 0.5 * (a - c) / q)) : 0
    }
    let fx: Float = bx > 0 && bx < k - 1 ? sub(cost[best - 1], cost[best], cost[best + 1]) : 0
    let fy: Float = by > 0 && by < k - 1 ? sub(cost[best - k], cost[best], cost[best + k]) : 0
    return SIMD2<Float>((Float(bx - r) + fx) * Float(cell) / Float(w), (Float(by - r) + fy) * Float(cell) / Float(h))
  }

  private func light(_ bins: [Int], total: Int, mean: Float) {
    func point(_ q: Float) -> Float {
      var a = 0
      let goal = Int(q * Float(total))
      for i in 0..<256 { a += bins[i]; if a >= goal { return Float(i) / 255 } }
      return 1
    }
    let lo = min(point(0.01), 0.08) * 0.8
    let hi = max(min(1, point(0.995) * 1.05), 0.75)
    if night > 0 {
      // Stretch whatever light there is across the whole range.
      let black = min(point(0.01) * 0.85, 0.08), white = max(black + 0.03, min(1, point(0.997) * 1.1))
      let middle = max(0.03, min(0.95, (mean / 255 - black) / (white - black)))
      let k: Float = frames < 2 ? 1 : 0.12
      look.lo += (black - look.lo) * k
      look.hi += (white - look.hi) * k
      look.gamma += (max(0.45, min(1.1, log(Float(0.4)) / log(middle))) - look.gamma) * k
      return
    }
    let m = max(0.05, min(0.95, (mean / 255 - lo) / (hi - lo)))
    let gamma = max(0.8, min(1.04, log(Float(0.42)) / log(m)))
    let k: Float = frames < 2 ? 1 : 0.08
    look.lo += (lo - look.lo) * k
    look.hi += (hi - look.hi) * k
    look.gamma += (gamma - look.gamma) * k
  }

  private func draw(_ command: MTLCommandBuffer, _ pipe: MTLRenderPipelineState, to target: MTLTexture, _ textures: [MTLTexture], _ values: [SIMD4<Float>]) {
    let d = MTLRenderPassDescriptor()
    d.colorAttachments[0].texture = target
    d.colorAttachments[0].loadAction = .dontCare
    d.colorAttachments[0].storeAction = .store
    guard let e = command.makeRenderCommandEncoder(descriptor: d) else { return }
    e.setRenderPipelineState(pipe)
    for (i, t) in textures.enumerated() { e.setFragmentTexture(t, index: i) }
    values.withUnsafeBytes { e.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
    e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    e.endEncoding()
  }

  /// hardware: the lens zoom of this frame. digital: extra enlargement done here. detail: output pixels per real pixel.
  func process(_ buffer: CVPixelBuffer, hardware: CGFloat, digital: CGFloat, zoom: CGFloat, detail: Float, iso: Float, raw: Bool, night mode: Int) -> Bool {
    if mode != night { night = mode; reset() }
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
    let limit = min(1, 1440 / Float(min(w, h)))
    let tw = Int(Float(w) * limit), th = Int(Float(h) * limit)
    if tw != width || th != height { allocate(tw, th) }
    guard history.count == 2, inflight.wait(timeout: .now()) == .success else { return false }
    guard let ly = texture(buffer, 0, .r8Unorm), let lc = texture(buffer, 1, .rg8Unorm),
          let y = CVMetalTextureGetTexture(ly), let c = CVMetalTextureGetTexture(lc),
          let command = commands.makeCommandBuffer() else { inflight.signal(); return false }

    let moved = motion(buffer, zoom: hardware)
    let side = Float(1 / max(1, digital))
    let size = SIMD2<Float>(side, side), room = (1 - side) / 2
    shake = shake * 0.8 + 0.2 * (abs(moved.x) + abs(moved.y)) / side
    offset = (offset + moved) * 0.92
    offset.x = max(-room, min(room, offset.x))
    offset.y = max(-room, min(room, offset.y))
    let centre = SIMD2<Float>(0.5, 0.5) + offset
    let last = previousCrop
    let depth: Float = night > 0 ? 32 : zoom >= 15 ? 28 : zoom >= 5 ? 14 : zoom >= 2 ? 6 : 4
    let is709 = (CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String) == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)
    let oc = last?.c ?? centre, oz = last?.z ?? size
    let values: [SIMD4<Float>] = [
      SIMD4<Float>(centre.x, centre.y, size.x, size.y), SIMD4<Float>(moved.x, moved.y, oc.x, oc.y),
      SIMD4<Float>(oz.x, oz.y, depth, last == nil ? 1 : 0), SIMD4<Float>(Float(w), Float(h), is709 ? 1 : 0, night > 0 ? 0.5 : 1)]
    let next = 1 - current
    draw(command, stackPipe, to: history[next], [y, c, history[current]], values)
    current = next
    previousCrop = (centre, size)
    frames = min(Int(depth), frames + 1)

    let noise = max(0.12, min(1, log2(max(iso, 50) / 50) / 6))
    let far = Float(min(1, max(0, (zoom - 5) / 25)))
    let finish = night > 0 ? [SIMD4<Float>(max(3, min(5, detail * 1.6)), 1.1, 0.7, 0.8), SIMD4<Float>(look.lo, look.hi, look.gamma, night == 2 ? 1 : 0)] : [SIMD4<Float>(max(1.3, min(3.5, detail * 1.2)), 0.12 + noise * 0.3, 0.6 + far * 0.5, 1.06), SIMD4<Float>(look.lo, look.hi, look.gamma, 0)]

    lastView = (finishPipe, [history[current]], finish)
    lastRaw = (rawPipe, [y, c], values)
    held = [ly, lc, buffer]

    let gate = inflight
    command.addCompletedHandler { _ in withExtendedLifetime((ly, lc, buffer)) { _ = gate.signal() } }
    guard let drawable = layer?.nextDrawable() else { command.commit(); return false }
    if raw { draw(command, rawPipe, to: drawable.texture, [y, c], values) } else { draw(command, finishPipe, to: drawable.texture, [history[current]], finish) }
    command.present(drawable)
    command.commit()
    return true
  }

  /// LiDAR view. Works with no light at all.
  func show(depth buffer: CVPixelBuffer, zoom: CGFloat) -> Bool {
    if width != 1080 || height != 1440 { allocate(1080, 1440) }
    guard inflight.wait(timeout: .now()) == .success else { return false }
    guard let link = texture(buffer, 0, .r16Float), let t = CVMetalTextureGetTexture(link), let command = commands.makeCommandBuffer() else { inflight.signal(); return false }
    let turned: Float = CVPixelBufferGetWidth(buffer) > CVPixelBufferGetHeight(buffer) ? 1 : 0
    let values = [SIMD4<Float>(Float(max(1, zoom)), turned, 0, 0)]
    lastView = (depthPipe, [t], values)
    lastRaw = nil
    held = [link, buffer]
    let gate = inflight
    command.addCompletedHandler { _ in withExtendedLifetime((link, buffer)) { _ = gate.signal() } }
    guard let drawable = layer?.nextDrawable() else { command.commit(); return false }
    draw(command, depthPipe, to: drawable.texture, [t], values)
    command.present(drawable)
    command.commit()
    return true
  }

  /// The view exactly as shown, plus the untouched frame when there is one.
  func snapshot(space: CGColorSpace) -> (view: CGImage, before: CGImage)? {
    guard let view = lastView, let a = picture(view, space) else { return nil }
    return (a, lastRaw.flatMap { picture($0, space) } ?? a)
  }

  private func picture(_ pass: Pass, _ space: CGColorSpace) -> CGImage? {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    d.usage = [.renderTarget, .shaderRead]
    d.storageMode = .shared
    guard let t = device.makeTexture(descriptor: d), let command = commands.makeCommandBuffer() else { return nil }
    draw(command, pass.pipe, to: t, pass.textures, pass.values)
    command.commit()
    command.waitUntilCompleted()
    let row = t.width * 4
    var data = Data(count: row * t.height)
    data.withUnsafeMutableBytes { t.getBytes($0.baseAddress!, bytesPerRow: row, from: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0) }
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
    return CGImage(width: t.width, height: t.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                   bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}
