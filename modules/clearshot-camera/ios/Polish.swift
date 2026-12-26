import CoreImage
import Foundation
import ImageIO

/// Finishing for full-resolution photos, and where shots are kept.
enum Polish {
  static let context = CIContext(options: [.cacheIntermediates: false])
  static let queue = DispatchQueue(label: "clearshot.polish", qos: .userInitiated)

  static func folder() throws -> URL {
    let base = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let url = base.appendingPathComponent("clearshot", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// dim: 0 in good light, 1 in poor light. distance: extra haze removal for far subjects.
  static func clean(_ image: CIImage, iso: Double, amount: Double, zoom: Double = 1, distance: Bool = false) -> CIImage {
    let extent = image.extent
    let unit = Double(min(extent.width, extent.height)) / 1931
    let dim = max(0, min(1, (iso - 200) / 800)), far = max(0, min(1, (zoom - 6) / 20))

    var toned = image
    for filter in image.autoAdjustmentFilters(options: [.redEye: false]) {
      filter.setValue(toned, forKey: kCIInputImageKey)
      if let next = filter.outputImage { toned = next }
    }
    var out = toned.applyingFilter("CIMix", parameters: [kCIInputBackgroundImageKey: image, "inputAmount": amount]).cropped(to: extent)
    if dim > 0 { out = balance(out, strength: 0.45 * dim) }
    if distance {
      out = out.clampedToExtent()
        .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 36 * unit, kCIInputIntensityKey: 0.22])
        .applyingFilter("CIVibrance", parameters: ["inputAmount": 0.18]).cropped(to: extent)
    }

    // Detail gets sharpened, plain areas such as sky and shadow get smoothed.
    var sharp = out.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.35 - 0.2 * dim, kCIInputRadiusKey: 1.4])
    if far > 0 {
      sharp = sharp.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: (1.2 + 1.8 * far) * unit, kCIInputIntensityKey: (0.65 - 0.35 * dim) * far])
    }
    let strength = max(dim, 0.6 * far)
    guard strength > 0.05 else { return sharp.cropped(to: extent) }
    let smooth = out.clampedToExtent().applyingGaussianBlur(sigma: (1.2 + 1.4 * strength) * unit)
    return sharp.applyingFilter("CIBlendWithMask", parameters: [
      kCIInputBackgroundImageKey: smooth, kCIInputMaskImageKey: detailMask(out, unit: unit)]).cropped(to: extent)
  }

  /// White where there is texture or an edge, black where the picture is plain.
  private static func detailMask(_ image: CIImage, unit: Double) -> CIImage {
    let l = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
    let gray = image.clampedToExtent().applyingFilter("CILinearToSRGBToneCurve")
      .applyingFilter("CIColorMatrix", parameters: ["inputRVector": l, "inputGVector": l, "inputBVector": l])
    let gain = CGFloat(22)
    return gray.applyingGaussianBlur(sigma: 1.6 * unit)
      .applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: gray.applyingGaussianBlur(sigma: 6 * unit)])
      .applyingGaussianBlur(sigma: 3 * unit)
      .applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0), "inputBiasVector": CIVector(x: -0.12, y: -0.12, z: -0.12, w: 0)])
      .applyingFilter("CIColorClamp")
  }

  /// Part-way correction of a strong colour cast, so warm rooms still look warm.
  private static func balance(_ image: CIImage, strength: Double) -> CIImage {
    let mean = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
    var px = [Float](repeating: 0, count: 4)
    guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return image }
    context.render(mean, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: space)
    let grey = Double(px[0] + px[1] + px[2]) / 3
    guard grey > 0.002, px[0] > 0, px[1] > 0, px[2] > 0 else { return image }
    var k = px.prefix(3).map { 1 + max(-0.3, min(0.45, grey / Double($0) - 1)) * strength }
    let y = k[0] * 0.2126 + k[1] * 0.7152 + k[2] * 0.0722
    k = k.map { $0 / y }
    return image.applyingFilter("CIColorMatrix", parameters: [
      "inputRVector": CIVector(x: k[0], y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: k[1], z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: k[2], w: 0)])
  }

  /// How crisp the middle of a shot is. Used to keep the sharpest of a burst.
  static func crispness(_ image: CIImage) -> Double {
    let e = image.extent, side = min(e.width, e.height) * 0.6, n = 900
    let scale = CGFloat(n) / side
    let part = image.transformed(by: CGAffineTransform(translationX: side / 2 - e.midX, y: side / 2 - e.midY))
      .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    var g = [UInt8](repeating: 0, count: n * n)
    context.render(part, toBitmap: &g, rowBytes: n, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .L8, colorSpace: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2))
    var total = 0.0
    for y in stride(from: 3, to: n - 3, by: 2) {
      for x in stride(from: 3, to: n - 3, by: 2) {
        let i = y * n + x
        let d = 4 * Int(g[i]) - Int(g[i - 3]) - Int(g[i + 3]) - Int(g[i - 3 * n]) - Int(g[i + 3 * n])
        total += Double(d * d)
      }
    }
    return total
  }

  static func write(clean: CIImage, before: CIImage, zoom: Double, space: CGColorSpace?) throws -> [String: Any] {
    let id = Int(Date().timeIntervalSince1970 * 1000)
    let dir = try folder(), name = "\(id)_\(Int((zoom * 10).rounded()))"
    let a = dir.appendingPathComponent(name + "_clean.jpg"), b = dir.appendingPathComponent(name + "_before.jpg")
    let colors = space ?? CGColorSpace(name: CGColorSpace.displayP3)!
    let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
    try context.writeJPEGRepresentation(of: clean, to: a, colorSpace: colors, options: [quality: 0.95])
    let scale = min(1, 2400 / max(before.extent.width, before.extent.height))
    let small = before.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    try context.writeJPEGRepresentation(of: small, to: b, colorSpace: colors, options: [quality: 0.88])
    return ["name": name, "uri": a.absoluteString, "before": b.absoluteString, "zoom": zoom]
  }
}
