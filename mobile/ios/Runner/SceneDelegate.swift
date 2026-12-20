import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  private var avcTexture: AvcTextureIOS?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    guard let controller = window?.rootViewController as? FullscreenFlutterViewController else { return }
    let channel = FlutterMethodChannel(name: "remotedesk/ui", binaryMessenger: controller.binaryMessenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "immersive", let enabled = call.arguments as? Bool else {
        result(FlutterMethodNotImplemented)
        return
      }
      DispatchQueue.main.async {
        controller.immersiveSession = enabled
        result(nil)
      }
    }

    let avcChannel = FlutterMethodChannel(name: "remotedesk/avc", binaryMessenger: controller.binaryMessenger)
    avcChannel.setMethodCallHandler { [weak self, weak controller] call, result in
      guard let self, let controller else {
        result(FlutterError(code: "NO_CONTROLLER", message: "Flutter controller unavailable", details: nil))
        return
      }
      switch call.method {
      case "open":
        self.avcTexture?.close()
        let texture = AvcTextureIOS(registry: controller, channel: avcChannel)
        self.avcTexture = texture
        result(texture.id)
      case "frame":
        guard
          let args = call.arguments as? [String: Any],
          let id = (args["id"] as? NSNumber)?.int64Value,
          let typed = args["packet"] as? FlutterStandardTypedData,
          let texture = self.avcTexture,
          texture.id == id
        else {
          result(FlutterError(code: "INVALID_FRAME", message: "Invalid AVC frame", details: nil))
          return
        }
        texture.submit(typed.data)
        result(nil)
      case "close":
        if let id = (call.arguments as? NSNumber)?.int64Value,
           let texture = self.avcTexture,
           texture.id == id {
          texture.close()
          self.avcTexture = nil
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

}
