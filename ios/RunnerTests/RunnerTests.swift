import Flutter
import UIKit
import XCTest

final class RunnerTests: XCTestCase {
  @MainActor
  func testFirstFlutterFrame() throws {
    let delegate = try XCTUnwrap(UIApplication.shared.delegate as? FlutterAppDelegate)
    let controller = try XCTUnwrap(delegate.window?.rootViewController as? FlutterViewController)
    let scene = try XCTUnwrap(delegate.window?.windowScene)
    XCTAssertTrue(scene.windows.contains { $0.rootViewController === controller })
    XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "UIMainStoryboardFile"))
    let engine = try XCTUnwrap(controller.engine)
    XCTAssertTrue(engine.viewController === controller)
    let firstFrame = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in controller.isDisplayingFlutterUI },
      object: nil
    )
    wait(for: [firstFrame], timeout: 60)
  }
}
