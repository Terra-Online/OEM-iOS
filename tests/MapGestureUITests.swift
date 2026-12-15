import XCTest
import ObjectiveC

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
    // XCTest's individual drag APIs wait for quiescence between calls.
    // Submit both real touch paths in one event to interrupt an active motion.
    private func interruptingDrags(from start: CGPoint, to end: CGPoint, delay: Double) throws {
        let strokes: [TouchStroke] = [(start, end, 0.0), (end, start, 0.105 + delay)].map { begin, finish, time in
            let moves = (1...5).map { frame in
                let fraction = Double(frame) / 5
                return (CGPoint(x: begin.x + (finish.x - begin.x) * fraction,
                                y: begin.y + (finish.y - begin.y) * fraction), time + Double(frame) * 0.020)
            }
            return (start: (begin, time), moves: moves, end: time + 0.105)
        }
        try sendTouchPaths(name: "Interrupt map motion", strokes: strokes)
    }

    private typealias TouchStroke = (start: (CGPoint, Double), moves: [(CGPoint, Double)], end: Double)

    private func sendTouchPaths(name: String, strokes: [TouchStroke]) throws {
        func object(_ name: String) throws -> AnyObject {
            let type = try XCTUnwrap(NSClassFromString(name))
            return try XCTUnwrap(class_createInstance(type, 0)) as AnyObject
        }
        let message = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend"))
        typealias Record = @convention(c) (AnyObject, Selector, NSString, Int) -> AnyObject
        typealias Path = @convention(c) (AnyObject, Selector, CGPoint, Double) -> AnyObject
        typealias Move = @convention(c) (AnyObject, Selector, CGPoint, Double) -> Void
        typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
        typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let record = unsafeBitCast(message, to: Record.self)(try object("XCSynthesizedEventRecord"),
            NSSelectorFromString("initWithName:interfaceOrientation:"), name as NSString, 1)
        let move = unsafeBitCast(message, to: Move.self)
        for stroke in strokes {
            let path = unsafeBitCast(message, to: Path.self)(try object("XCPointerEventPath"),
                NSSelectorFromString("initForTouchAtPoint:offset:"), stroke.start.0, stroke.start.1)
            for (point, offset) in stroke.moves {
                move(path, NSSelectorFromString("moveToPoint:atOffset:"), point, offset)
            }
            unsafeBitCast(message, to: Lift.self)(path, NSSelectorFromString("liftUpAtOffset:"), stroke.end)
            unsafeBitCast(message, to: Add.self)(record, NSSelectorFromString("addPointerEventPath:"), path)
        }
        let sessionClass = try XCTUnwrap(NSClassFromString("XCTRunnerDaemonSession")) as AnyObject
        let session = try XCTUnwrap(sessionClass.perform(NSSelectorFromString("sharedSession"))?.takeUnretainedValue())
        let delivery = expectation(description: "Two timed touch paths")
        typealias Reply = @convention(block) (Bool, NSError?) -> Void
        let reply: Reply = { ok, error in
            XCTAssertTrue(ok, String(describing: error))
            delivery.fulfill()
        }
        typealias Send = @convention(c) (AnyObject, Selector, AnyObject, Reply) -> AnyObject?
        _ = unsafeBitCast(message, to: Send.self)(session, NSSelectorFromString("synthesizeEvent:completion:"), record, reply)
        wait(for: [delivery], timeout: 5)
    }

    func test02InterruptionAndBlankReverse() throws {
        launch(factor: "16", position: "corner")
        let bounds = viewport.frame
        let start = CGPoint(x: bounds.midX, y: bounds.midY)
        try interruptingDrags(from: start, to: CGPoint(x: start.x + 80, y: start.y - 80), delay: 0.040)
        waitIdle()
        print("[GestureInterruption] inward " + json(value()))
        XCTAssertGreaterThan(number("inertiaInterruptions"), 0)
        launch(factor: "16", position: "corner")
        try interruptingDrags(from: start, to: CGPoint(x: start.x - 80, y: start.y + 80), delay: 0.040)
        waitIdle()
        print("[GestureInterruption] outward " + json(value()))
        XCTAssertGreaterThan(number("responseMs"), 0)
        XCTAssertGreaterThan(number("returnInterruptions"), 0)
        XCTAssertGreaterThan(number("interruptions"), 0)
        XCTAssertLessThan(number("responseMs"), 100)
        XCTAssertLessThanOrEqual(number("distance"), 0.5)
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

    func testMapToolMenu() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The compact toolbar requires an iPhone")
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        for theme in ["light", "dark"] {
            app.launchArguments = ["--drawer-snap=0", "--panel-language=en-US", "--panel-theme=" + theme]
            app.launch()
            let open = app.buttons["Expand map tools"]
            let close = app.buttons["Collapse map tools"]
            let filters = app.buttons["Filter Options"].firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 12))
            XCTAssertTrue(filters.isHittable)
            XCTAssertGreaterThanOrEqual(open.frame.width, 44)
            XCTAssertEqual(open.frame.width, filters.frame.width, accuracy: 0.5)
            XCTAssertEqual(open.frame.midY, filters.frame.midY, accuracy: 0.5)
            XCTAssertEqual(app.frame.maxX - open.frame.maxX, filters.frame.minX, accuracy: 0.5)
            capture("tools-" + theme + "-collapsed")
            open.tap()
            XCTAssertTrue(close.waitForExistence(timeout: 4))
            XCTAssertTrue(close.isHittable)
            let mode = theme == "light" ? "Switch to dark mode" : "Switch to light mode"
            let tools = [
                ("login", "Register / Log in"), ("hideUI", "Hide UI"), ("toggle", "Collapse map tools"),
                ("group", "Notifications"), ("darkmode", mode), ("i18n", "Choose language"),
                ("announce", "Announcements"), ("settings", "Preferences")
            ]
            let first = app.buttons["map.tool.login"].frame
            for (index, entry) in tools.enumerated() {
                let (asset, label) = entry
                let tool = app.buttons["map.tool." + asset]
                XCTAssertTrue(tool.isHittable, asset)
                XCTAssertEqual(tool.label, label)
                let frame = tool.frame
                XCTAssertEqual(frame.width, 44, accuracy: 0.5, asset)
                XCTAssertEqual(frame.height, 44, accuracy: 0.5, asset)
                XCTAssertEqual(frame.midX, first.midX + CGFloat(index % 3) * 44, accuracy: 0.5, asset)
                XCTAssertEqual(frame.midY, first.midY + CGFloat(index / 3) * 44, accuracy: 0.5, asset)
            }
            capture("tools-" + theme + "-expanded")
            close.tap()
            XCTAssertTrue(open.waitForExistence(timeout: 3))
            XCTAssertFalse(app.buttons["map.tool.settings"].exists)
            open.tap()
            XCTAssertTrue(close.waitForExistence(timeout: 3))
            filters.tap()
            XCTAssertTrue(app.staticTexts["Filter Options"].firstMatch.waitForExistence(timeout: 4))
            app.buttons["Close"].firstMatch.tap()
            XCTAssertTrue(open.waitForExistence(timeout: 4))
        }
    }

    func testGuestDraftThenSignIn() {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = ["--point-detail-fixture=guest", "--point-detail-empty-comments", "--drawer-snap=2",
                               "--panel-language=en-US", "--panel-theme=light"]
        app.launch()

        let comments = app.buttons["Comments"]
        let editor = app.textViews["point.comments.editor"]
        let submit = app.buttons["point.comments.submit"]
        let email = app.textFields["auth.email"]
        XCTAssertTrue(comments.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["General"].isSelected, "The point should open on General")
        capture("guest-point-detail-general")

        comments.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertFalse(email.exists, "Opening Comments must leave guests on the point detail")
        XCTAssertFalse(submit.isEnabled, "An empty draft cannot be submitted")
        let format = app.buttons["Text formatting"]
        XCTAssertTrue(format.waitForExistence(timeout: 3))
        format.tap()
        XCTAssertTrue(app.buttons["Bold"].waitForExistence(timeout: 3))
        format.tap()
        XCTAssertTrue(app.buttons["Bold"].waitForNonExistence(timeout: 3))

        let draft = "Local guest draft"
        editor.tap()
        XCTAssertFalse(email.exists, "Focusing the editor must leave guests free to type")
        app.typeText(draft)
        XCTAssertEqual(editor.value as? String, draft)
        XCTAssertFalse(email.exists, "Typing a draft must leave guests in the editor")
        XCTAssertTrue(submit.isEnabled)
        capture("guest-comment-editor")

        submit.tap()
        XCTAssertTrue(email.waitForExistence(timeout: 8))
        app.buttons["auth.close"].tap()
        XCTAssertTrue(email.waitForNonExistence(timeout: 8))
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, draft)
    }

    func testPointSpoilerDisclosure() {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = ["--point-detail-fixture=populated", "--point-detail-target=comment", "--drawer-snap=2",
                               "--panel-language=zh-CN", "--panel-theme=dark"]
        app.launch()
        XCTAssertTrue(app.textViews["point.comments.editor"].waitForExistence(timeout: 10))
        let body = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "考察笔记")).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 4))
        let masks = app.textViews.matching(NSPredicate(format: "label == %@", "点击以查看剧透内容"))
        XCTAssertEqual(masks.count, 2)
        XCTAssertTrue(app.links["考察笔记"].exists)
        XCTAssertFalse((body.value as? String ?? "").contains("隐藏路线"))
        XCTAssertFalse((body.value as? String ?? "").contains("捷径"))
        XCTAssertFalse(app.links["隐藏路线"].exists || app.links["捷径"].exists)
        let height = body.frame.height
        capture("comments-masked")
        // A link inside a spoiler, then a spoiler inside a link. Only the tapped group opens.
        masks.firstMatch.tap()
        XCTAssertTrue(app.links["隐藏路线"].waitForExistence(timeout: 3))
        XCTAssertEqual(masks.count, 1)
        XCTAssertFalse(app.links["捷径"].exists)
        XCTAssertEqual(app.state, .runningForeground)
        capture("comments-first-revealed")
        masks.firstMatch.tap()
        XCTAssertTrue(app.links["捷径"].waitForExistence(timeout: 3))
        XCTAssertEqual(masks.count, 0)
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertEqual(body.frame.height, height, accuracy: 2)
        capture("comments-both-revealed")
    }

    func testPointProgressVisibility() {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        for (source, unique) in [("--point-detail-fixture=populated", true), ("--parity-point=2100420143", false)] {
            app.launchArguments = [source, "--drawer-snap=2", "--panel-language=en-US", "--panel-theme=light"]
            app.launch()
            let collected = app.switches["Collected"].firstMatch
            XCTAssertTrue(collected.waitForExistence(timeout: 12))
            func checkScopes() {
                for label in ["World", "Main", "Sub"] {
                    XCTAssertEqual(app.otherElements[label].exists, !unique)
                    XCTAssertEqual(app.staticTexts[label].exists, !unique)
                }
            }
            checkScopes()
            capture(unique ? "point-single" : "point-multiple")
            let before = collected.value as? String
            collected.tap()
            XCTAssertNotEqual(collected.value as? String, before)
            checkScopes()
        }
    }

    func testDrawerPlaceNameAccessibility() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The bottom drawer requires an iPhone")
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        // In the half-height drawer at default text size, the first name overflows and the second fits two lines.
        for (pointID, name) in [
            ("3400230038", "Investigating the Potential Use of Grafting to Revive the Great Originium Oak"),
            ("3500090005", "A Complaint About Delivery Fees")
        ] {
            app.launchArguments = ["--parity-point=" + pointID, "--drawer-snap=1", "--panel-language=en-US", "--panel-theme=light"]
            app.launch()

            let share = app.buttons["Share this point"]
            let close = app.buttons["Close"]
            XCTAssertTrue(share.waitForExistence(timeout: 10))
            let titles = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name))
            XCTAssertEqual(titles.count, 1, "Expected exactly one complete accessibility label for \(name)")
            let titleFrame = titles.firstMatch.frame
            XCTAssertGreaterThanOrEqual(titleFrame.minX, share.frame.maxX)
            XCTAssertLessThanOrEqual(titleFrame.maxX, close.frame.minX)
            XCTAssertGreaterThan(titleFrame.height, 0)
            XCTAssertTrue(share.isEnabled && share.isHittable)
            XCTAssertTrue(close.isEnabled && close.isHittable)
            close.tap()
            XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
        }
    }

    private func expandDrawerToFull(_ panel: XCUIElement) {
        let x = panel.frame.midX
        let bodyY = panel.frame.maxY + 110
        screenPoint(x, bodyY).press(forDuration: 0.05, thenDragTo: screenPoint(x, bodyY - 474),
                                   withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertEqual(panel.value as? String, "全屏")
    }

    private func searchForPoint(_ id: String, title: String) -> XCUIElement {
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = ["--drawer-snap=1", "--panel-language=zh-CN", "--panel-theme=light"]
        app.launch()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        app.typeText(id)
        let result = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertFalse(result.label.contains(id))
        return result
    }

    func testDrawerSearchReturn() {
        let id = "23400250001"
        let result = searchForPoint(id, title: "执棋者的思索")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(result.label.contains("首墩"))
        XCTAssertGreaterThanOrEqual(search.frame.height, 40)
        capture("drawer-search-keyboard")
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            XCTAssertLessThanOrEqual(result.frame.maxY, keyboard.frame.minY + 1)
        }
        result.tap()
        let close = app.buttons["关闭"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, id)
        XCTAssertFalse(result.label.contains(id))
        XCTAssertTrue(result.isHittable)
        XCTAssertFalse(keyboard.exists)
        capture("drawer-search-return")
    }

    func testDrawerSearchRegionLabels() {
        let result = searchForPoint("26800020291", title: "大角天使")
        XCTAssertTrue(result.label.contains("蚀像寻遗"))
        XCTAssertFalse(result.label.contains("\u{b7}"))
        capture("drawer-search-region")
    }

    func testLocatorRoleLabels() {
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = ["--panel=locator", "--locator-fixture=roles", "--panel-language=en-US", "--panel-theme=light"]
        app.launch()
        let first = app.buttons["Navigator"]
        let second = app.buttons["Endministrator"]
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        XCTAssertTrue(first.isSelected)
        XCTAssertFalse(second.isSelected)
        XCTAssertTrue((first.value as? String)?.contains("America") == true)
        XCTAssertTrue((second.value as? String)?.contains("Lv.28") == true)
        second.tap()
        XCTAssertTrue(second.isSelected)
        XCTAssertFalse(first.isSelected)
        capture("locator-selected-role")
    }

    func testDrawerSearchCancel() {
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = ["--drawer-snap=0", "--panel-language=en-US", "--panel-theme=light"]
        app.launch()
        let search = app.searchFields.firstMatch
        let panel = app.buttons["Expand or collapse map panel"]
        XCTAssertTrue(search.waitForExistence(timeout: 12))
        XCTAssertGreaterThanOrEqual(search.frame.height, 36)
        XCTAssertTrue(app.buttons["Register / Log in"].firstMatch.isHittable)
        capture("drawer-resting")

        search.tap()
        app.typeText("crate")
        XCTAssertEqual(panel.value as? String, "Full screen")
        XCTAssertGreaterThanOrEqual(search.frame.height, 43)
        let crate = app.buttons.containing(NSPredicate(format: "label CONTAINS[c] %@", "Crate I")).firstMatch
        XCTAssertTrue(crate.waitForExistence(timeout: 6))
        capture("drawer-search-active")
        app.typeText("\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        search.tap()
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertEqual(panel.value as? String, "Collapsed")
        XCTAssertFalse(crate.exists)
        XCTAssertTrue(app.buttons["Register / Log in"].firstMatch.waitForExistence(timeout: 3))
    }

    func testDrawerProgressNavigation() {
        launch("Valley_4", factor: "4", full: true)
        let panel = app.buttons["展开或收起地图面板"]
        panel.tap()
        let category = app.buttons["收集物"].firstMatch
        XCTAssertTrue(category.waitForExistence(timeout: 5))
        category.tap()
        XCTAssertTrue(category.isSelected)
        let crate = app.buttons.containing(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "储藏箱", "低级")).firstMatch
        XCTAssertTrue(crate.waitForExistence(timeout: 5))
        XCTAssertTrue(crate.label.contains("储藏箱\u{b7}低级"), "Keep the game's full item name")
        capture("drawer-category")
        category.tap()
        XCTAssertFalse(category.isSelected)
        expandDrawerToFull(panel)
        let area = app.buttons["源石研究园"].firstMatch
        XCTAssertTrue(area.waitForExistence(timeout: 3))
        area.tap()
        XCTAssertEqual(panel.value as? String, "半屏")
        XCTAssertTrue(area.isSelected)
        capture("drawer-subregion")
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

extension MapGestureUITests {
    private func launchDial(_ region: String, fixture: String, exact: Bool = false) -> XCUIElement {
        app?.terminate()
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = ["--parity-layer-mode=dial", "--parity-layer-region=\(region)",
                               "--dial-fixture=\(fixture)", "--dial-clock-ms=1000"]
        if exact { app.launchArguments.append("--dial-exact-web-fit") }
        app.launch()
        let ready = app.descendants(matching: .any).matching(identifier: "dial.ready.\(region)").firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 40), app.debugDescription)
        return ready
    }

    private func dialPose(_ ready: XCUIElement) -> [Double] {
        (ready.value as? String ?? "").split(separator: ",").compactMap { Double($0) }
    }

    func testDialDragPinchResetAndEnter() {
        XCUIDevice.shared.orientation = .portrait
        let ready = launchDial("Weekraid_1", fixture: "interaction")
        let initial = dialPose(ready)
        XCTAssertEqual(initial.count, 9)
        XCTAssertGreaterThan(initial[7], 0)
        let label = ready.coordinate(withNormalizedOffset: CGVector(dx: initial[7] / initial[5], dy: initial[8] / initial[6]))
        let dragged = label.withOffset(CGVector(dx: 34, dy: 12))
        label.press(forDuration: 0.04, thenDragTo: dragged, withVelocity: .slow, thenHoldForDuration: 0)
        let orbit = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
            self?.dialPose(ready).first.map { abs($0) > 6 } == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [orbit], timeout: 6), .completed)
        XCTAssertTrue(ready.exists, "A drag starting on a caption must cancel the press")
        ready.pinch(withScale: 1.55, velocity: 1.5)
        let zoom = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
            guard let pose = self?.dialPose(ready), pose.count == 9 else { return false }
            return pose[2] < initial[2] - 10
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [zoom], timeout: 6), .completed)
        XCTAssertTrue(ready.exists, "A two-finger gesture must cancel the press")
        let reset = app.buttons.matching(identifier: "Center map").firstMatch
        if reset.exists {
            reset.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
                guard let pose = self?.dialPose(ready), pose.count == 9 else { return false }
                return abs(pose[2] - initial[2]) < 0.1 && abs(pose[0]) < 0.1
            }, object: nil)], timeout: 6), .completed)
        }
        let fresh = launchDial("Weekraid_1", fixture: "interaction")
        fresh.coordinate(withNormalizedOffset: CGVector(dx: initial[7] / initial[5], dy: initial[8] / initial[6])).tap()
        XCTAssertTrue(app.segmentedControls.firstMatch.buttons.element(boundBy: 0).waitForExistence(timeout: 15))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !fresh.exists && self.app.segmentedControls.firstMatch.buttons.element(boundBy: 0).isSelected
        }, object: nil)], timeout: 15), .completed)
    }

    func testDialContinuousTouches() throws {
        XCUIDevice.shared.orientation = .portrait
        let ready = launchDial("Weekraid_1", fixture: "interaction")
        let initial = dialPose(ready)
        XCTAssertEqual(initial.count, 9)
        let frame = ready.frame
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: frame.minX + x * frame.width, y: frame.minY + y * frame.height)
        }
        try sendTouchPaths(name: "Diorama orbit, pinch, orbit", strokes: [
            (start: (point(0.31, 0.49), 0), moves: [
                (point(0.36, 0.51), 0.11), (point(0.36, 0.51), 0.20),
                (point(0.35, 0.52), 0.30), (point(0.35, 0.52), 0.47),
                (point(0.43, 0.54), 0.58)
            ], end: 0.64),
            (start: (point(0.60, 0.51), 0.17), moves: [(point(0.79, 0.56), 0.34)], end: 0.42)
        ])
        let expectedYaw = initial[5] * 0.13 * 0.35
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
            guard let pose = self?.dialPose(ready), pose.count == 9 else { return false }
            return abs(pose[0] - expectedYaw) < 1 && pose[2] < initial[2] - 20
        }, object: nil)
        let result = XCTWaiter.wait(for: [settled], timeout: 8)
        XCTAssertEqual(result, .completed, "Expected yaw \(expectedYaw), initial \(initial), actual \(dialPose(ready))")
        XCTAssertTrue(ready.exists)
    }

    func testDialOtherLayerModes() {
        XCUIDevice.shared.orientation = .portrait
        let ready = launchDial("Valley_4", fixture: "reset")
        let modes = app.segmentedControls.firstMatch
        XCTAssertEqual(modes.buttons.count, 3)
        for index in [1, 0] {
            let button = modes.buttons.element(boundBy: index)
            button.tap()
            XCTAssertTrue(button.isSelected)
            XCTAssertFalse(ready.exists)
            let loading = app.activityIndicators.firstMatch
            let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !loading.exists }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 16), .completed)
        }
    }

    func testDialRegularHUDAndRail() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Regular HUD requires an iPad")
        XCUIDevice.shared.orientation = .portrait
        let ready = launchDial("Wuling", fixture: "interaction")
        let initial = dialPose(ready)
        XCTAssertEqual(initial.count, 9)
        XCTAssertTrue(app.staticTexts["海拔"].waitForExistence(timeout: 8), app.debugDescription)
        for title in ["机关轨迹", "桥梁", "地标", "播放运动", "海拔归一"] {
            let control = app.buttons[title].firstMatch
            XCTAssertTrue(control.exists, title)
            XCTAssertFalse(control.isEnabled, title)
        }

        func waitForZoom(_ size: Double) {
            let pose = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
                guard let values = self?.dialPose(ready), values.count == 9 else { return false }
                return abs(values[2] - size) < 0.1
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [pose], timeout: 8), .completed)
        }
        app.buttons["放大"].tap()
        waitForZoom(initial[2] / sqrt(2))
        app.buttons["缩小"].tap()
        waitForZoom(initial[2])
        app.buttons["放大"].tap()
        waitForZoom(initial[2] / sqrt(2))
        app.buttons["居中地图"].tap()
        waitForZoom(initial[2])

        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "Wuling-ipad-legend.png"
        capture.lifetime = .keepAlways
        add(capture)
    }

    func testDialCaptures() {
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        let regions = ["Valley_4", "Wuling", "Weekraid_1", "Dijiang"]
        for (suffix, orientation, fixture, exact) in [
            ("portrait", UIDeviceOrientation.portrait, "reset", false),
            ("landscape", .landscapeLeft, "reset", false),
            ("hover-portrait", .portrait, "hover", false),
            ("exact-portrait", .portrait, "reset", true),
        ] {
            device.orientation = orientation
            for region in regions {
                XCTContext.runActivity(named: "\(region)-\(suffix)") { activity in
                    let ready = launchDial(region, fixture: fixture, exact: exact)
                    device.orientation = orientation
                    let laidOut = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                        ready.exists && (ready.frame.width > ready.frame.height) == orientation.isLandscape
                    }, object: nil)
                    XCTAssertEqual(XCTWaiter.wait(for: [laidOut], timeout: 10), .completed)
                    // Allow the existing caption tint and arrow transitions to reach their active pose.
                    if fixture == "hover" { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
                    let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                    capture.name = "\(region)-\(suffix).png"
                    capture.lifetime = .keepAlways
                    activity.add(capture)
                }
            }
        }
    }

    func testLayerLocatorLandscapeFramingAndReturn() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Regular locator HUD requires an iPad")
        XCUIDevice.shared.orientation = .landscapeLeft
        for mode in ["region", "mesh"] {
            for exact in [false, true] {
                let args = ["--parity-layer-mode=" + mode] + (exact ? ["--layer-exact-web-fit"] : [])
                try captureLayer(args, name: "ios-ipad-landscape-\(mode)-k\(exact ? "1" : "1.5")", locatorMode: "off")
            }
        }
        try captureLayer(["--parity-layer-region-locator", "--layer-locator-fixture=detached"],
                         name: "ios-ipad-landscape-locator-detached-light", locatorMode: "detached")
        try captureLayer(["--parity-layer-region-locator", "--layer-locator-fixture=returned", "--layer-fixture-theme=dark"],
                         name: "ios-ipad-landscape-locator-returned-dark", locatorMode: "tracking", settle: 3)
    }

    private func captureLayer(_ args: [String], name: String, locatorMode: String, settle: Double = 0.75) throws {
        app?.terminate()
        app = XCUIApplication(bundleIdentifier: "com.terraonline.oemios")
        app.launchArguments = args
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        let ready = app.descendants(matching: .any).matching(identifier: "layers.fixture.presented").firstMatch
        XCTAssertTrue(ready.waitForExistence(timeout: 45), app.debugDescription)
        let appeared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            ready.value as? String == locatorMode && self.app.windows.firstMatch.frame.width > self.app.windows.firstMatch.frame.height
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [appeared], timeout: 12), .completed)
        RunLoop.current.run(until: Date().addingTimeInterval(settle))
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = name + ".png"
        capture.lifetime = .keepAlways
        add(capture)
    }

}
