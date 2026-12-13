import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private lazy var engine = FlutterEngine(name: "typesync")

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // On ProMotion displays Flutter initializes a second vsync client in
    // viewDidLoad. Its platform task runner must already exist at that point.
    let window = UIWindow(frame: UIScreen.main.bounds)
    self.window = window
    guard engine.run() else {
      NSLog("TypeSync could not start the Flutter engine")
      let fallback = UIViewController()
      let message = UILabel()
      message.backgroundColor = .systemBackground
      message.textAlignment = .center
      message.numberOfLines = 0
      message.text = "TypeSync couldn’t start. Please close and reopen the app."
      fallback.view = message
      window.rootViewController = fallback
      window.makeKeyAndVisible()
      return false
    }

    let controller = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    window.rootViewController = controller
    GeneratedPluginRegistrant.register(with: engine)
    window.makeKeyAndVisible()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
