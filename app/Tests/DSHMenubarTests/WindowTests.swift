import AppKit
import JavaScriptCore
import XCTest
@testable import DSHMenubar

final class WindowTests: XCTestCase {

    private var controller: QuickAskController!

    override func setUp() {
        _ = NSApplication.shared
        for key in ["windowFrame", "keepOnTop"] { UserDefaults.standard.removeObject(forKey: key) }
        controller = QuickAskController()
    }

    override func tearDown() {
        controller.close()
        controller = nil
    }

    func testEscapeAndCommandWDropTheDockIcon() {
        for close in [{ self.controller.panel.cancelOperation(nil) }, { self.controller.panel.performClose(nil) }] {
            controller.present()
            XCTAssertEqual(NSApp.activationPolicy(), .regular)
            close()
            XCTAssertFalse(controller.isShown)
            XCTAssertEqual(NSApp.activationPolicy(), .accessory)
        }
    }

    func testReopeningKeepsTheFrameTheUserLeft() {
        controller.present()
        let moved = controller.panel.frame.insetBy(dx: -20, dy: -20).offsetBy(dx: 40, dy: -40)
        controller.panel.setFrame(moved, display: false)
        controller.close()
        controller.panel.setFrameOrigin(.zero)
        controller.present()
        XCTAssertEqual(controller.panel.frame, moved)
    }

    func testAFrameOnAMissingDisplayIsIgnored() {
        UserDefaults.standard.set(NSStringFromRect(NSRect(x: 90_000, y: 90_000, width: 640, height: 580)),
                                  forKey: "windowFrame")
        controller.present()
        XCTAssertTrue(NSScreen.screens.contains { $0.frame.intersects(controller.panel.frame) })
    }

    func testKeepOnTopIsRememberedAndApplied() {
        XCTAssertEqual(controller.panel.level, .floating)
        controller.keepOnTop = false
        XCTAssertEqual(controller.panel.level, .normal)
        XCTAssertEqual(QuickAskController().panel.level, .normal)
    }

    func testAStandInWindowIsRetriedAndAnAppliedOneIsNot() {
        XCTAssertTrue(controller.wouldSwitch(to: true))
        controller.configure(wsURL: "ws://127.0.0.1:9/x", token: "t", workspacePath: "", appUrl: nil, embedded: true)
        XCTAssertTrue(controller.wouldSwitch(to: true))
        controller.configure(wsURL: "ws://127.0.0.1:9/x", token: "t", workspacePath: "", appUrl: "http://127.0.0.1:9/", embedded: true)
        XCTAssertFalse(controller.wouldSwitch(to: true))
        XCTAssertTrue(controller.wouldSwitch(to: false))
        XCTAssertFalse(controller.wouldSwitch(to: nil))
    }

    func testPastedTextSurvivesEscaping() throws {
        let text = "a\r\nb \"quoted\" \\ \u{2028} </script> 🐳\t"
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("var window = { dshInsertText: (t) => { got = t; return true } }; var got = null")
        context.evaluateScript(try XCTUnwrap(QuickAskController.insertScript(for: text)))
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.objectForKeyedSubscript("got")?.toString(), text)
    }

    func testPageOriginFollowsTheBridge() {
        XCTAssertEqual(QuickAskController.pageOrigin(of: "ws://127.0.0.1:3081/menubar/bridge")?.absoluteString,
                       "http://127.0.0.1:3081/")
    }
}
