//
//  Dream_Of_SpringUITestsLaunchTests.swift
//  Dream Of SpringUITests
//
//  Created by David Powers on 5/9/26.
//

import XCTest

final class Dream_Of_SpringUITestsLaunchTests: XCTestCase {

    override class var runsForEachTargetApplicationUIConfiguration: Bool {
        true
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--disable-sleep-enforcement"]
        app.launch()

        // The app has no launch window. Capture its visible status item.
        let item = app.statusItems["Dream Of Spring"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        XCTAssertTrue(item.isHittable)
        let attachment = XCTAttachment(screenshot: item.screenshot())
        attachment.name = "Menu bar icon"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
