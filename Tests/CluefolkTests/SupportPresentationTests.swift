import UIKit
import XCTest

@testable import Cluefolk

final class SupportPresentationTests: XCTestCase {
  private final class GameController: UIViewController {
    var modal: UIViewController?
    override var presentedViewController: UIViewController? { modal }
  }

  @MainActor func testPresentationRequiresAnAttachedControllerWithoutAnotherModal() {
    let controller = GameController()
    XCTAssertFalse(SupportController.canPresent(from: controller))

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    window.addSubview(controller.view)
    XCTAssertTrue(SupportController.canPresent(from: controller))

    controller.modal = UIViewController()
    XCTAssertFalse(SupportController.canPresent(from: controller))

    controller.modal = nil
    controller.view.removeFromSuperview()
    XCTAssertFalse(SupportController.canPresent(from: controller))
  }
}
