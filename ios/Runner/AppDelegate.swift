import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private lazy var engine = FlutterEngine(name: "typesync")
  fileprivate private(set) var rootController: UIViewController?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Start the engine before the ProMotion vsync client is created in
    // viewDidLoad. Keep one controller across single-scene reconnections.
    guard engine.run() else {
      NSLog("TypeSync could not start the Flutter engine")
      let fallback = UIViewController()
      let message = UILabel()
      message.backgroundColor = .systemBackground
      message.textAlignment = .center
      message.numberOfLines = 0
      message.text = "TypeSync couldn’t start. Please close and reopen the app."
      fallback.view = message
      rootController = fallback
      return false
    }

    rootController = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    GeneratedPluginRegistrant.register(with: engine)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene,
          let delegate = UIApplication.shared.delegate as? AppDelegate else { return }
    let window = UIWindow(windowScene: windowScene)
    self.window = window
    // Flutter 3.27 still looks up the root controller on the app delegate.
    delegate.window = window
    window.rootViewController = delegate.rootController
    window.makeKeyAndVisible()

    self.scene(scene, openURLContexts: connectionOptions.urlContexts)
    for activity in connectionOptions.userActivities {
      self.scene(scene, continue: activity)
    }
  }

  func sceneDidDisconnect(_ scene: UIScene) {
    if let delegate = UIApplication.shared.delegate as? AppDelegate, delegate.window === window {
      delegate.window = nil
    }
    window?.rootViewController = nil
    window = nil
  }

  func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
    guard let delegate = UIApplication.shared.delegate as? AppDelegate else { return }
    for context in contexts {
      var options: [UIApplication.OpenURLOptionsKey: Any] = [
        .openInPlace: context.options.openInPlace
      ]
      options[.sourceApplication] = context.options.sourceApplication
      options[.annotation] = context.options.annotation
      _ = delegate.application(UIApplication.shared, open: context.url, options: options)
    }
  }

  func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    guard let delegate = UIApplication.shared.delegate as? AppDelegate else { return }
    _ = delegate.application(UIApplication.shared, continue: userActivity, restorationHandler: { _ in })
  }
}
