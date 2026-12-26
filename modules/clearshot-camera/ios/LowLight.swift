import CoreImage
import Vision

/// Blends several full-quality photos into one, so grain averages away and real detail stays.
enum LowLight {
  static func merge(_ reference: CIImage, _ others: [Data]) -> (CIImage, Int) {
    let extent = reference.extent
    let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    let unit = Double(min(extent.width, extent.height)) / 1931
    let half = CGAffineTransform(scaleX: 0.5, y: 0.5)
    let target = reference.transformed(by: half)
    var result = reference
    var used = 1
    for data in others {
      autoreleasepool {
        guard let next = CIImage(data: data, options: [.applyOrientationProperty: true]), next.extent == extent else { return }
        let request = VNTranslationalImageRegistrationRequest(targetedCIImage: next.transformed(by: half), options: [:])
        guard (try? VNImageRequestHandler(ciImage: target, options: [:]).perform([request])) != nil,
              let shift = (request.results?.first as? VNImageTranslationAlignmentObservation)?.alignmentTransform else { return }
        let dx = shift.tx * 2, dy = shift.ty * 2
        guard abs(dx) < extent.width * 0.08, abs(dy) < extent.height * 0.08 else { return }
        let lined = next.clampedToExtent().transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: extent)
        let average = lined.applyingFilter("CIMix", parameters: [kCIInputBackgroundImageKey: result, "inputAmount": 1.0 / Double(used + 1)])
        let mixed = average.applyingFilter("CIBlendWithMask", parameters: [
          kCIInputBackgroundImageKey: result, kCIInputMaskImageKey: same(reference, lined, unit)]).cropped(to: extent)
        // Settle each step, so memory stays flat however many photos there are.
        guard let done = Polish.context.createCGImage(mixed, from: extent, format: .RGBAh, colorSpace: space) else { return }
        result = CIImage(cgImage: done).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        used += 1
      }
    }
    return (result, used)
  }

  /// White where two photos agree, black where something moved. Stops ghosts.
  private static func same(_ a: CIImage, _ b: CIImage, _ unit: Double) -> CIImage {
    func soft(_ i: CIImage) -> CIImage {
      i.clampedToExtent().applyingFilter("CILinearToSRGBToneCurve").applyingGaussianBlur(sigma: 4 * unit)
    }
    let g = CGFloat(-5)
    let v = CIVector(x: g, y: g, z: g, w: 0)
    return soft(a).applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: soft(b)])
      .applyingFilter("CIColorMatrix", parameters: ["inputRVector": v, "inputGVector": v, "inputBVector": v, "inputBiasVector": CIVector(x: 1.35, y: 1.35, z: 1.35, w: 0)])
      .applyingFilter("CIColorClamp")
  }

  /// Opens up shadows and holds back lamps, while still looking like night.
  static func lift(_ image: CIImage) -> CIImage {
    image.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputShadowAmount": 0.45, "inputHighlightAmount": 0.75])
      .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.35]).cropped(to: image.extent)
  }
}
