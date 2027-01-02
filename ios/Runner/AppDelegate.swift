import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // Push notifications: the key the notification service extension opens
    // them with stays in the shared keychain; Dart only gets the public key.
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PushKey") {
      let channel = FlutterMethodChannel(name: "net.webtrees.webtreesmobile/push", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        switch call.method {
        case "publicKey":
          result(PushKey.publicKey())
        case "deleteKey":
          PushKey.delete()
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
  }
}
