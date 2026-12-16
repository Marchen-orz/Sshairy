import Cocoa
import FlutterMacOS
import XCTest
@testable import Sshairy

class RunnerTests: XCTestCase {

  func testRendererProjectResolvesFlutterICUData() throws {
    let framework = Bundle(for: FlutterDartProject.self)
    let expected = try XCTUnwrap(framework.path(forResource: "icudtl", ofType: "dat"))
    for impeller in [false, true] {
      let project = RendererProject(impeller: impeller)
      // Exercise the Objective-C getter used by the engine, including the exact selector spelling.
      XCTAssertEqual(project.value(forKey: "ICUDataPath") as? String, expected)
      XCTAssertEqual(project.value(forKey: "enableImpeller") as? Bool, impeller)
    }
  }

}
