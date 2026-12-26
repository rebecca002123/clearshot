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

  static func clean(_ image: CIImage, iso: Double, amount: Double, zoom: Double = 1) -> CIImage {
    let extent = image.extent
    var out = image
    let noise = max(0, min(1, log2(max(iso, 50) / 50) / 6))
    if noise > 0.25 && zoom < 8 {
      out = out.clampedToExtent().applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.012 * noise, "inputSharpness": 0.4]).cropped(to: extent)
    }
    var toned = out
    for filter in out.autoAdjustmentFilters(options: [.redEye: false]) {
      filter.setValue(toned, forKey: kCIInputImageKey)
      if let next = filter.outputImage { toned = next }
    }
    out = toned.applyingFilter("CIMix", parameters: [kCIInputBackgroundImageKey: out, "inputAmount": amount])
    out = out.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.35, kCIInputRadiusKey: 1.4])
    // Enlarged shots have wider texture, so they need a wider sharpen to bring it out.
    let far = max(0, min(1, (zoom - 8) / 20))
    if far > 0 {
      out = out.cropped(to: extent).clampedToExtent().applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 2 + 5 * far, kCIInputIntensityKey: 0.65 * far])
    }
    return out.cropped(to: extent)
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
