import XCTest

@MainActor final class MapGestureUITests: XCTestCase {
    private var app: XCUIApplication!
    private var lastContactSerial = 0.0
    private var viewport: XCUIElement { app.descendants(matching: .any).matching(identifier: "map.viewport").firstMatch }
    override func setUp() { continueAfterFailure = false }
    override func tearDown() { app?.terminate() }

    private func launch(_ region: String = "Wuling", factor: String = "16", position: String = "edge", full: Bool = false) {
        app?.terminate()
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = ["--gesture-region=" + region, "--gesture-factor=" + factor, "--gesture-position=" + position]
        if full { app.launchArguments.append("--gesture-full") }
        app.launch()
        XCTAssertTrue(viewport.waitForExistence(timeout: 10))
        waitIdle()
    }
    private func value() -> [String: Any] {
        let string = viewport.value as? String ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(string.utf8))) as? [String: Any] ?? [:]
    }
    private func json(_ snapshot: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]), as: UTF8.self)
    }
    private func number(_ key: String) -> Double { (value()[key] as? NSNumber)?.doubleValue ?? -1 }
    private func waitIdle() {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
            self?.value()["phase"] as? String == "idle"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, "Camera did not settle: \(value())")
    }
    private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        viewport.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }
    private let positions = ["left", "right", "top", "bottom", "topLeft", "topRight", "bottomLeft", "bottomRight"]
    private func select(_ position: String) {
        app.buttons["pose." + position].tap()
        waitIdle()
    }
    private func outward(_ position: String, fast: Bool = false, blank: Bool = false) {
        let snapshot = value()
        lastContactSerial = (snapshot["contactSerial"] as? NSNumber)?.doubleValue ?? 0
        var dx = (snapshot["requestedX"] as? Double ?? 0) - (snapshot["x"] as? Double ?? 0)
        var dy = (snapshot["requestedY"] as? Double ?? 0) - (snapshot["y"] as? Double ?? 0)
        if hypot(dx, dy) < 0.01 {
            dx = position.lowercased().contains("left") || position == "edge" ? -1 : position.lowercased().contains("right") ? 1 : 0
            dy = position.lowercased().contains("top") ? -1 : position.lowercased().contains("bottom") ? 1 : 0
        }
        // A pure fast right swipe is reserved for the sidebar. A diagonal
        // outward flick exercises the left map edge without changing that intent.
        if fast && dx < 0 && abs(dx) >= 1.8 * abs(dy) { dy = (dy < 0 ? -1 : 1) * abs(dx) }
        let length = hypot(dx, dy)
        XCTAssertGreaterThan(length, 0, "Outward input needs a nonzero direction for " + position)
        guard length > 0 else { return }
        XCTAssertGreaterThan(viewport.frame.width, 0)
        XCTAssertGreaterThan(viewport.frame.height, 0)
        guard viewport.frame.width > 0 && viewport.frame.height > 0 else { return }
        let travel = min(viewport.frame.width, viewport.frame.height) * 0.35
        var start = CGPoint(x: 0.5, y: 0.5)
        if blank {
            let available = (snapshot["blankPoints"] as? [[NSNumber]] ?? []).map { CGPoint(x: $0[0].doubleValue, y: $0[1].doubleValue) }
            XCTAssertFalse(available.isEmpty, "Blank-start fixture has no empty input point: \(snapshot)")
            start = available.max { a, b in
                (a.x - 0.5) * CGFloat(dx) * viewport.frame.width + (a.y - 0.5) * CGFloat(dy) * viewport.frame.height
                    < (b.x - 0.5) * CGFloat(dx) * viewport.frame.width + (b.y - 0.5) * CGFloat(dy) * viewport.frame.height
            } ?? start
        }
        let to = point(max(0.12, min(0.88, start.x - CGFloat(dx / length) * travel / viewport.frame.width)),
                       max(0.20, min(0.80, start.y - CGFloat(dy / length) * travel / viewport.frame.height)))
        point(start.x, start.y).press(forDuration: 0.05, thenDragTo: to, withVelocity: fast ? .fast : .slow, thenHoldForDuration: 0)
    }
    private func checkReturn(expectBlank: Bool = false) {
        waitIdle()
        let snapshot = value()
        if expectBlank { XCTAssertEqual(snapshot["blankAtTouch"] as? Bool, true, "The actual native touch must start outside real tile coverage") }
        XCTAssertGreaterThan(number("contactSerial"), lastContactSerial, "This gesture must reach the native viewport; stale metrics cannot pass")
        XCTAssertLessThanOrEqual(number("distance"), 0.5, "\(snapshot)")
        if snapshot["fallback"] as? Bool != true { XCTAssertGreaterThanOrEqual(number("coverage") + 1e-5, number("targetVisible"), "\(snapshot)") }
        XCTAssertGreaterThan(number("returnDurationMs"), 0, "A real return was not observed: \(snapshot)")
        XCTAssertLessThan(number("returnMs"), 100, "\(snapshot)")
        XCTAssertLessThan(number("returnDurationMs"), 500, "\(snapshot)")
        XCTAssertGreaterThan(number("responseMs"), 0, "No presented motion after native touch: \(snapshot)")
        XCTAssertLessThan(number("responseMs"), 100, "\(snapshot)")
        print("[GestureAcceptance] " + json(snapshot))
    }

    func testSmoke() {
        launch()
        outward("edge")
        checkReturn()
    }
    func test01LightMatrix() {
        for region in ["Wuling", "Valley_4", "Dijiang"] {
            for factor in ["initial", "max"] {
                launch(region, factor: factor)
                let edges = positions + (region == "Wuling" ? ["bay"] : [])
                for position in edges {
                    for fast in [false, true] {
                        select(position)
                        print("[GestureCase] light " + region + " " + factor + " " + position + (fast ? " fast" : " slow"))
                        outward(position, fast: fast)
                        checkReturn()
                    }
                }
            }
        }
    }
    func test02InterruptionAndBlankReverse() {
        launch(position: "corner")
        for _ in 0..<4 {
            outward("topRight", fast: true)
            point(0.5, 0.8).press(forDuration: 0.05, thenDragTo: point(0.8, 0.25), withVelocity: .fast, thenHoldForDuration: 0)
        }
        waitIdle()
        XCTAssertGreaterThan(number("responseMs"), 0)
        XCTAssertGreaterThan(number("inertiaInterruptions"), 0)
        XCTAssertGreaterThan(number("returnInterruptions"), 0)
        XCTAssertGreaterThan(number("interruptions"), 0, "No real animation interruption was exercised: \(value())")
        XCTAssertLessThan(number("responseMs"), 100)
        XCTAssertLessThanOrEqual(number("distance"), 0.5)
        print("[GestureInterruption] " + json(value()))
    }
    func test03PinchAndDoubleTap() {
        launch(factor: "4", position: "edge")
        let original = number("factor")
        viewport.pinch(withScale: 1.6, velocity: 2)
        waitIdle()
        XCTAssertGreaterThan(number("factor"), original * 1.1)
        XCTAssertGreaterThan(number("responseMs"), 0)
        print("[PinchAcceptance] " + json(value()))
        XCTAssertLessThan(number("responseMs"), 100, "\(value())")
        XCTAssertEqual(number("factor"), number("pinchInputFactor"), accuracy: 0.01, "Native recognition handoff must not multiply pinch scale twice")
        let pinched = number("factor")
        point(0.5, 0.5).doubleTap()
        waitIdle()
        XCTAssertGreaterThan(number("factor"), pinched * 1.1)
        outward("edge")
        checkReturn()
    }
    func testLatencyCornerSmoke() {
        launch("Dijiang",factor:"initial",position:"topRight")
        outward("topRight")
        checkReturn()
    }
    func testDijiangTransparentEdge() {
        launch("Dijiang", factor: "max", position: "left", full: true)
        XCTAssertGreaterThan(number("visible"), 0.20, "Transparent file padding cannot count as visible imagery")
        outward("left", blank: true)
        checkReturn(expectBlank: true)
        XCTAssertGreaterThan(number("visible"), 0.20)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "Dijiang-max-left-alpha-rest"; image.lifetime = .keepAlways; add(image)
    }
    func testBlankSmoke() {
        launch("Wuling",factor:"max",position:"left",full:true)
        select("left")
        outward("left",blank:true)
        checkReturn(expectBlank:true)
    }
    func test08ZoomLimits() {
        launch("Wuling",factor:"max",position:"topRight")
        let maximum=number("factor")
        viewport.pinch(withScale:3,velocity:3)
        waitIdle()
        XCTAssertEqual(number("factor"),maximum,accuracy:0.01)
        XCTAssertLessThanOrEqual(number("distance"),0.5)
        print("[ScaleLimitAcceptance] " + json(value()))
    }
    func test07BlankStarts() {
        for region in ["Wuling", "Valley_4", "Dijiang"] {
            for factor in ["initial", "max"] {
                launch(region, factor: factor, full: true)
                for position in positions + (region == "Wuling" ? ["bay"] : []) {
                    select(position)
                    print("[GestureCase] blank " + region + " " + factor + " " + position + " slow")
                    outward(position, blank: true)
                    checkReturn(expectBlank: true)
                }
            }
        }
    }
    func testProductSmoke() {
        launch("Wuling", factor: "max", position: "top", full: true)
        outward("top", fast: true)
        checkReturn()
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); image.lifetime = .keepAlways; add(image)
    }
    func test06PinchThenImmediatePan() {
        launch("Wuling", factor: "4", position: "left")
        viewport.pinch(withScale: 1.3, velocity: 2)
        lastContactSerial = number("contactSerial")
        // Keep the reverse directed across the same left edge even if pinch
        // translation moved the camera tangentially along that edge.
        point(0.5, 0.5).press(forDuration: 0.05, thenDragTo: point(0.85, 0.35), withVelocity: .fast, thenHoldForDuration: 0)
        checkReturn()
    }
    func testQuickDrag() {
        launch(factor: "4", position: "left")
        let from = point(0.55, 0.62), to = point(0.55, 0.40)
        let original = number("factor")
        from.tap()
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0)
        waitIdle()
        print("[QuickDragAcceptance] " + json(value()))
        XCTAssertGreaterThan(number("factor"), original * 1.1)
    }
    func test04Sidebar() {
        launch(factor: "4")
        let x = number("x")
        point(0.30, 0.5).press(forDuration: 0.05, thenDragTo: point(0.80, 0.5), withVelocity: .slow, thenHoldForDuration: 0)
        waitIdle()
        XCTAssertFalse(app.staticTexts["fixture.sidebar"].exists)
        XCTAssertNotEqual(number("x"), x, "The slow swipe must move the map")

        viewport.swipeRight(velocity: XCUIGestureVelocity(rawValue: 550))
        waitIdle()
        XCTAssertFalse(app.staticTexts["fixture.sidebar"].exists)

        viewport.swipeRight(velocity: XCUIGestureVelocity(rawValue: 900))
        XCTAssertTrue(app.staticTexts["fixture.sidebar"].waitForExistence(timeout: 3))
    }

    func testSidebarEdge() {
        launch(factor: "4")
        point(0.025, 0.5).press(forDuration: 0.05, thenDragTo: point(0.9, 0.5), withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(app.staticTexts["fixture.sidebar"].waitForExistence(timeout: 3))
    }

    private func screenPoint(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func expandDrawerToFull(_ panel: XCUIElement) {
        let x = panel.frame.midX
        let bodyY = panel.frame.maxY + 110
        screenPoint(x, bodyY).press(forDuration: 0.05, thenDragTo: screenPoint(x, bodyY - 474),
                                   withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertEqual(panel.value as? String, "全屏")
    }

    func testSidebarCategoryReorder() {
        launch("Valley_4", factor: "4", full: true)
        let sidebar = app.staticTexts["筛选项"]
        let collection = app.buttons["category.header.collection"]
        let boss = app.buttons["category.header.boss"]
        let item = app.buttons["sidebar.selector.category:collection/crate_i"]
        let width = app.frame.width
        let pagedSidebar = app.buttons["筛选项"].exists
        if pagedSidebar {
            app.buttons["筛选项"].tap()
            XCTAssertTrue(sidebar.waitForExistence(timeout: 3))
        }
        XCTAssertTrue(collection.waitForExistence(timeout: 3))
        XCTAssertTrue(boss.isHittable)
        let topY = collection.frame.midY
        let bottomY = boss.frame.midY
        XCTAssertLessThan(topY, bottomY)

        XCTAssertFalse(item.exists)
        collection.tap()
        XCTAssertTrue(item.waitForExistence(timeout: 3))
        collection.tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 3))

        func dragCollection(to y: CGFloat, hold: TimeInterval = 0.32) {
            let x = collection.frame.midX
            screenPoint(x, collection.frame.midY).press(forDuration: hold, thenDragTo: screenPoint(x, y),
                                                      withVelocity: .slow, thenHoldForDuration: 0)
        }
        dragCollection(to: bottomY + 20)
        XCTAssertTrue(collection.isHittable, "The sidebar stays open and the card settles after a downward drag")
        XCTAssertGreaterThan(collection.frame.midY, boss.frame.midY)
        XCTAssertEqual(collection.frame.midY, bottomY, accuracy: 2)

        collection.tap()
        XCTAssertTrue(item.waitForExistence(timeout: 3))
        dragCollection(to: topY - 10)
        XCTAssertTrue(collection.isHittable)
        XCTAssertLessThan(collection.frame.midY, boss.frame.midY)
        XCTAssertEqual(collection.frame.midY, topY, accuracy: 2)
        XCTAssertTrue(item.waitForExistence(timeout: 3), "A category expanded before the lift reopens after the drop")
        collection.tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 3))

        if pagedSidebar {
            let y = collection.frame.midY
            screenPoint(width * 0.83, y).press(forDuration: 0.32,
                thenDragTo: screenPoint(width * 0.12, y), withVelocity: .fast, thenHoldForDuration: 0)
            XCTAssertTrue(sidebar.exists, "The pager must reject a left swipe after the reorder has lifted")
            XCTAssertEqual(collection.frame.midY, topY, accuracy: 2)
        }

        let selectAll = app.buttons["category.menu.selectAll"]
        let deselectAll = app.buttons["category.menu.deselectAll"]
        collection.press(forDuration: 0.75)
        XCTAssertTrue(deselectAll.waitForExistence(timeout: 3))
        deselectAll.tap()
        XCTAssertTrue(deselectAll.waitForNonExistence(timeout: 3))
        collection.tap()
        XCTAssertTrue(item.waitForExistence(timeout: 3))
        XCTAssertFalse(item.isSelected)

        collection.press(forDuration: 0.75)
        XCTAssertTrue(selectAll.waitForExistence(timeout: 3))
        XCTAssertTrue(deselectAll.exists)
        selectAll.tap()
        XCTAssertTrue(selectAll.waitForNonExistence(timeout: 3))
        XCTAssertTrue(item.waitForExistence(timeout: 3))
        XCTAssertTrue(item.isSelected)
        collection.tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 3))

        collection.press(forDuration: 0.75)
        XCTAssertTrue(selectAll.waitForExistence(timeout: 3))
        capture("sidebar-floating-menu-day")
        screenPoint(collection.frame.midX, collection.frame.minY - 4).tap()
        XCTAssertTrue(selectAll.waitForNonExistence(timeout: 3))
        XCTAssertFalse(item.exists)

        collection.press(forDuration: 0.75)
        XCTAssertTrue(selectAll.waitForExistence(timeout: 3))
        collection.tap()
        XCTAssertTrue(selectAll.waitForNonExistence(timeout: 3))
        XCTAssertTrue(item.waitForExistence(timeout: 3), "The same outside tap must also expand the category")
        collection.tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 3))

        dragCollection(to: bottomY + 20, hold: 0.75)
        XCTAssertTrue(selectAll.waitForNonExistence(timeout: 3))
        XCTAssertTrue(collection.isHittable)
        XCTAssertGreaterThan(collection.frame.midY, boss.frame.midY)
        XCTAssertEqual(collection.frame.midY, bottomY, accuracy: 2)
        capture("sidebar-menu-to-drag-day")

        if pagedSidebar {
            screenPoint(width * 0.83, collection.frame.midY).press(forDuration: 0.05,
                thenDragTo: screenPoint(width * 0.12, collection.frame.midY), withVelocity: .fast, thenHoldForDuration: 0)
            XCTAssertTrue(sidebar.waitForNonExistence(timeout: 3))
            XCTAssertTrue(viewport.waitForExistence(timeout: 3))
        }
    }

    func testDrawerSidebar() {
        launch("Valley_4", factor: "4", full: true)
        let panel = app.buttons["展开或收起地图面板"]
        let search = app.searchFields.firstMatch
        let sidebar = app.staticTexts["筛选项"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        let width = app.frame.width
        func openAndCloseSidebar(from y: CGFloat, area: String) {
            screenPoint(width * 0.16, y).press(forDuration: 0.05, thenDragTo: screenPoint(width * 0.9, y),
                                              withVelocity: .slow, thenHoldForDuration: 0)
            XCTAssertTrue(sidebar.waitForExistence(timeout: 3), area)
            app.buttons["关闭"].tap()
            XCTAssertTrue(panel.waitForExistence(timeout: 3))
        }
        openAndCloseSidebar(from: search.frame.midY, area: "Collapsed search")
        panel.tap()
        XCTAssertEqual(panel.value as? String, "半屏")
        openAndCloseSidebar(from: panel.frame.midY, area: "Expanded header")
        openAndCloseSidebar(from: panel.frame.maxY + 94, area: "Expanded body")
        capture("bottom-half")
        expandDrawerToFull(panel)
        capture("bottom-full")
    }

    func testDrawerFullDark() {
        launch("Valley_4", factor: "4", full: true)
        app.buttons["展开地图工具"].tap()
        app.buttons["切换到深色模式"].tap()
        app.buttons["收起地图工具"].tap()

        let panel = app.buttons["展开或收起地图面板"]
        panel.tap()
        XCTAssertEqual(panel.value as? String, "半屏")
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 3))
        expandDrawerToFull(panel)
        capture("bottom-full-dark")
    }

    func testDrawerVerticalAndRail() {
        launch("Valley_4", factor: "4", full: true)
        let panel = app.buttons["展开或收起地图面板"]
        XCTAssertTrue(panel.waitForExistence(timeout: 3))
        let x = panel.frame.midX
        let bottom = panel.frame.midY
        screenPoint(x, bottom).press(forDuration: 0.05, thenDragTo: screenPoint(x, bottom - 315),
                                    withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertEqual(panel.value as? String, "半屏")
        let bodyY = panel.frame.maxY + 110
        screenPoint(x, bodyY).press(forDuration: 0.05, thenDragTo: screenPoint(x, bodyY - 474),
                                   withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertEqual(panel.value as? String, "全屏")
        let top = panel.frame.midY
        screenPoint(x, top).press(forDuration: 0.05, thenDragTo: screenPoint(x, bottom),
                                 withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertEqual(panel.value as? String, "收起")

        let region = app.descendants(matching: .any).matching(identifier: "rail.Valley_4").firstMatch
        XCTAssertTrue(region.waitForExistence(timeout: 3))
        let origin = region.frame
        screenPoint(origin.midX, origin.midY).press(forDuration: 0.45,
            thenDragTo: screenPoint(origin.midX + 85, origin.midY), withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertFalse(app.staticTexts["筛选项"].exists, "The gearbox hold and scrub must own the gesture")
        app.descendants(matching: .any).matching(identifier: "rail.Wuling").firstMatch.tap()
        panel.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "武陵")).firstMatch.waitForExistence(timeout: 3))
    }
    func test05FullMap() {
        for region in ["Wuling", "Valley_4", "Dijiang"] {
            for factor in ["initial", "max"] {
                launch(region, factor: factor, full: true)
                let edges = positions + (region == "Wuling" ? ["bay"] : [])
                for position in edges {
                    select(position)
                    print("[GestureCase] full " + region + " " + factor + " " + position + " fast")
                    outward(position, fast: true)
                    checkReturn()
                    let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                    image.name = region + "-" + factor + "-" + position + "-rest"
                    image.lifetime = .keepAlways
                    add(image)
                }
            }
        }
    }
}
