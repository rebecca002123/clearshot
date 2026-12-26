import CoreImage
import ExpoModulesCore

public class ClearshotCameraModule: Module {
  public func definition() -> ModuleDefinition {
    Name("ClearshotCamera")

    AsyncFunction("cleanPhoto") { (uri: URL, promise: Promise) in
      Polish.queue.async {
        guard let image = CIImage(contentsOf: uri, options: [.applyOrientationProperty: true]) else {
          promise.reject("ERR_OPEN", "That photo couldn't be opened")
          return
        }
        do {
          let out = Polish.clean(image, iso: 800, amount: 0.8)
          promise.resolve(try Polish.write(clean: out, before: image, zoom: 1, space: image.colorSpace))
        } catch {
          promise.reject("ERR_CLEAN", error.localizedDescription)
        }
      }
    }

    View(ClearshotCameraView.self) {
      Events("onReady", "onZoom", "onStatus", "onPhoto", "onFail")
      Prop("facing") { (view: ClearshotCameraView, value: String) in view.setFacing(value) }
      Prop("torch") { (view: ClearshotCameraView, value: Bool) in view.setTorch(value) }
      Prop("raw") { (view: ClearshotCameraView, value: Bool) in view.setRaw(value) }
      Prop("distance") { (view: ClearshotCameraView, value: Bool) in view.setDistance(value) }
      Prop("night") { (view: ClearshotCameraView, value: String) in view.setNight(value) }
      Prop("active") { (view: ClearshotCameraView, value: Bool) in view.setActive(value) }
      AsyncFunction("setZoom") { (view: ClearshotCameraView, value: Double, smooth: Bool) in view.setZoom(CGFloat(value), smooth: smooth) }
      AsyncFunction("capture") { (view: ClearshotCameraView) in view.capture() }
    }
  }
}
