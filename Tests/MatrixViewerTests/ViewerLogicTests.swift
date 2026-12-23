import Testing
import MatrixProtocol
import Foundation
import CoreGraphics
import MatrixHID
@testable import MatrixViewer

// Only the viewer's window-free logic (ViewerLogic.swift) is tested here. The app's own state
// (its arguments, the state directory) is set up by main.swift, which a test run does not execute.

@Suite struct ReconnectBackoffTests {
    @Test func doublesThenStaysAtTheCap() {
        #expect((1...8).map(ReconnectBackoff.delay) == [2, 4, 8, 15, 15, 15, 15, 15])
    }
    @Test func attemptsBeforeTheFirstCountAsTheFirst() {
        #expect(ReconnectBackoff.delay(attempt: 0) == 2)
        #expect(ReconnectBackoff.delay(attempt: -3) == 2)
    }
}

@Suite struct PairingCodeTests {
    private let empty = [Int?](repeating: nil, count: 6)

    @Test func digitsSkipWhateverSeparatesThem() {
        #expect(PairingCode.digits(in: "123 456") == [1, 2, 3, 4, 5, 6])
        #expect(PairingCode.digits(in: " 123-456\n") == [1, 2, 3, 4, 5, 6])
        #expect(PairingCode.digits(in: "１２３４５６") == [1, 2, 3, 4, 5, 6])      // full-width digits
        #expect(PairingCode.digits(in: "code: 12") == [1, 2])
        #expect(PairingCode.digits(in: "abc").isEmpty)
    }
    @Test func neverMoreThanSixDigits() {
        #expect(PairingCode.digits(in: "1234567890") == [1, 2, 3, 4, 5, 6])
    }
    @Test func aTypedDigitFillsItsBoxAndMovesOn() {
        let r = PairingCode.entering("7", at: 0, into: empty)
        #expect(r.boxes == [7, nil, nil, nil, nil, nil])
        #expect(r.next == 1)
    }
    @Test func theSixthDigitCompletesTheCode() {
        let r = PairingCode.entering("6", at: 5, into: [1, 2, 3, 4, 5, nil])
        #expect(r.next == nil)
        #expect(PairingCode.code(r.boxes) == "123456")
    }
    @Test func aPastedCodeFillsEveryBoxWhereverItLands() {
        let r = PairingCode.entering("123 456", at: 3, into: [9, nil, nil, nil, nil, nil])
        #expect(r.boxes == [1, 2, 3, 4, 5, 6])
        #expect(r.next == nil)
    }
    @Test func aPartialPasteGoesInFromTheBoxItLandedIn() {
        let r = PairingCode.entering("45", at: 3, into: [1, 2, 3, nil, nil, nil])
        #expect(r.boxes == [1, 2, 3, 4, 5, nil])
        #expect(r.next == 5)
        // More than fits from there is cut off at the last box.
        let over = PairingCode.entering("789", at: 4, into: empty)
        #expect(over.boxes == [nil, nil, nil, nil, 7, 8])
        #expect(over.next == 5)
    }
    @Test func fillingAGapLeavesTheCodeComplete() {
        let r = PairingCode.entering("3", at: 2, into: [1, 2, nil, 4, 5, 6])
        #expect(r.next == nil)
        #expect(PairingCode.code(r.boxes) == "123456")
    }
    @Test func textWithoutDigitsChangesNothing() {
        let r = PairingCode.entering("x", at: 2, into: [1, 2, nil, nil, nil, nil])
        #expect(r.boxes == [1, 2, nil, nil, nil, nil])
        #expect(r.next == 2)
    }
    @Test func anIncompleteCodeIsNotACode() {
        #expect(PairingCode.code([1, 2, 3, 4, 5, nil]) == nil)
        #expect(PairingCode.code([0, 0, 0, 0, 0, 0]) == "000000")
    }
}

@Suite struct VideoGeometryTests {
    private func geometry(_ mode: ScalingMode, video: CGSize, view: CGSize, scale: CGFloat = 2, pan: CGPoint = .zero) -> VideoGeometry {
        VideoGeometry(mode: mode, videoSize: video, viewSize: view, backingScale: scale, pan: pan)
    }

    @Test func fitLetterboxesAWideView() {
        let g = geometry(.fit, video: CGSize(width: 1920, height: 1080), view: CGSize(width: 1000, height: 1000))
        // Centred at y = 218.75, then moved onto a whole screen pixel (half a point at 2x).
        #expect(g.videoRect == CGRect(x: 0, y: 219, width: 1000, height: 562.5))
        #expect(g.maxPan == .zero)
    }
    @Test func fitPillarboxesATallPicture() {
        let g = geometry(.fit, video: CGSize(width: 1000, height: 2000), view: CGSize(width: 800, height: 400))
        #expect(g.videoRect == CGRect(x: 300, y: 0, width: 200, height: 400))
    }
    @Test func fitMapsThePictureCornersToTheEndsOfTheRange() {
        let g = geometry(.fit, video: CGSize(width: 1920, height: 1080), view: CGSize(width: 1920, height: 1280))
        let r = g.videoRect
        // AppKit's y runs upwards; the target's runs down from the top.
        let topLeft = g.absolute(CGPoint(x: r.minX, y: r.maxY)), bottomRight = g.absolute(CGPoint(x: r.maxX, y: r.minY))
        #expect(topLeft?.x == 0 && topLeft?.y == 0)
        #expect(bottomRight?.x == 32767 && bottomRight?.y == 32767)
        let middle = g.absolute(CGPoint(x: r.midX, y: r.midY))
        #expect(middle?.x == 16383 && middle?.y == 16383)
    }
    @Test func pointsOutsideThePictureGoToItsEdge() {
        let g = geometry(.fit, video: CGSize(width: 1920, height: 1080), view: CGSize(width: 1920, height: 1280))
        let above = g.absolute(CGPoint(x: -50, y: 5000))
        #expect(above?.x == 0 && above?.y == 0)
    }
    @Test func noPictureNoPosition() {
        #expect(geometry(.fit, video: .zero, view: CGSize(width: 800, height: 600)).absolute(.zero) == nil)
        #expect(geometry(.fit, video: CGSize(width: 1920, height: 1080), view: .zero).absolute(.zero) == nil)
    }
    @Test func actualSizeIsOnePicturePixelPerScreenPixel() {
        // On a 2x display a 1920x1080 picture takes 960x540 points, centred in a larger view.
        let g = geometry(.actual, video: CGSize(width: 1920, height: 1080), view: CGSize(width: 1200, height: 800))
        #expect(g.videoRect == CGRect(x: 120, y: 130, width: 960, height: 540))
        #expect(g.maxPan == .zero)
        let one = geometry(.actual, video: CGSize(width: 1920, height: 1080), view: CGSize(width: 1920, height: 1080), scale: 1)
        #expect(one.videoRect == CGRect(x: 0, y: 0, width: 1920, height: 1080))
    }
    @Test func actualSizeLargerThanTheViewStartsAtItsTopLeft() {
        let g = geometry(.actual, video: CGSize(width: 3840, height: 2160), view: CGSize(width: 1000, height: 600))
        #expect(g.pictureSize == CGSize(width: 1920, height: 1080))
        #expect(g.maxPan == CGPoint(x: 920, y: 480))
        // The picture's top edge is at the top of the view (y = 600 in AppKit's coordinates).
        #expect(g.videoRect == CGRect(x: 0, y: -480, width: 1920, height: 1080))
        let corner = g.absolute(CGPoint(x: 0, y: 600))
        #expect(corner?.x == 0 && corner?.y == 0)
    }
    @Test func panningMovesWhatIsUnderThePointer() {
        var g = geometry(.actual, video: CGSize(width: 3840, height: 2160), view: CGSize(width: 1000, height: 600))
        g.pan = CGPoint(x: 920, y: 480)                 // scrolled all the way right and down
        #expect(g.videoRect == CGRect(x: -920, y: 0, width: 1920, height: 1080))
        let bottomRight = g.absolute(CGPoint(x: 1000, y: 0))
        #expect(bottomRight?.x == 32767 && bottomRight?.y == 32767)
        // The middle of the view is now 920 + 500 points across a picture 1920 points wide.
        let middle = g.absolute(CGPoint(x: 500, y: 300))
        #expect(middle?.x == UInt16((920.0 + 500) / 1920 * 32767))
        #expect(middle?.y == UInt16((480.0 + 300) / 1080 * 32767))
    }
    @Test func panIsKeptInsideThePicture() {
        var g = geometry(.actual, video: CGSize(width: 3840, height: 2160), view: CGSize(width: 1000, height: 600))
        g.pan = CGPoint(x: 5000, y: -20)
        #expect(g.clampedPan == CGPoint(x: 920, y: 0))
        // Only one direction overflows: the other stays centred and cannot be panned.
        let wide = geometry(.actual, video: CGSize(width: 3840, height: 400), view: CGSize(width: 1000, height: 600), pan: CGPoint(x: 100, y: 100))
        #expect(wide.clampedPan == CGPoint(x: 100, y: 0))
        #expect(wide.videoRect == CGRect(x: -100, y: 200, width: 1920, height: 200))
    }
    @Test func theEdgesScrollTowardsWhatIsOutOfView() {
        var g = geometry(.actual, video: CGSize(width: 3840, height: 2160), view: CGSize(width: 1000, height: 600))
        // At the top left already: the left and top edges do nothing, the right and bottom ones scroll.
        #expect(g.edgePanVelocity(at: CGPoint(x: 2, y: 598)) == .zero)
        let right = g.edgePanVelocity(at: CGPoint(x: 1000, y: 300))
        #expect(right.x > 0 && right.y == 0)
        let bottom = g.edgePanVelocity(at: CGPoint(x: 500, y: 0))
        #expect(bottom.x == 0 && bottom.y > 0)
        #expect(g.edgePanVelocity(at: CGPoint(x: 500, y: 300)) == .zero)
        // Deeper into the band is faster, up to the limit.
        #expect(g.edgePanVelocity(at: CGPoint(x: 990, y: 300)).x < g.edgePanVelocity(at: CGPoint(x: 1000, y: 300)).x)
        #expect(g.edgePanVelocity(at: CGPoint(x: 1000, y: 300), fastest: 500).x == 500)
        g.pan = g.maxPan
        #expect(g.edgePanVelocity(at: CGPoint(x: 1000, y: 0)) == .zero)
        let back = g.edgePanVelocity(at: CGPoint(x: 0, y: 600))
        #expect(back.x < 0 && back.y < 0)
    }
    @Test func aPictureThatFitsNeverScrolls() {
        let fit = geometry(.fit, video: CGSize(width: 3840, height: 2160), view: CGSize(width: 1000, height: 600))
        #expect(fit.edgePanVelocity(at: CGPoint(x: 1000, y: 0)) == .zero)
    }
    @Test func snugSizeForActualIsThePictureLimitedByTheScreen() {
        let g = geometry(.actual, video: CGSize(width: 1920, height: 1080), view: CGSize(width: 700, height: 500))
        #expect(g.snugViewSize(limit: CGSize(width: 2000, height: 1200)) == CGSize(width: 960, height: 540))
        // Too large for the screen: shrunk, at the picture's proportions.
        #expect(g.snugViewSize(limit: CGSize(width: 480, height: 1200)) == CGSize(width: 480, height: 270))
    }
    @Test func snugSizeForFitKeepsTheWidthAndDropsTheBars() {
        let g = geometry(.fit, video: CGSize(width: 1920, height: 1080), view: CGSize(width: 1280, height: 900))
        #expect(g.snugViewSize(limit: CGSize(width: 3000, height: 2000)) == CGSize(width: 1280, height: 720))
        #expect(g.snugViewSize(limit: CGSize(width: 3000, height: 360)) == CGSize(width: 640, height: 360))
    }
}

@Suite struct WordingTests {
    @Test func serverMessagesBecomeSentences() {
        #expect("too many failed attempts".capitalizingFirst == "Too many failed attempts")
        #expect("".capitalizingFirst == "")
    }
    @Test func connectionErrorsLoseTheirTypeName() {
        #expect("cannot connect: POSIXErrorCode(rawValue: 61): Connection refused".tidiedReason == "cannot connect: Connection refused")
        #expect("timed out".tidiedReason == "timed out")
    }
}

@Suite struct ScalingModeTests {
    @Test func savedAsItsName() throws {
        let data = try JSONEncoder().encode([ScalingMode.actual, .fit])
        #expect(String(decoding: data, as: UTF8.self) == "[\"actual\",\"fit\"]")
    }
}

@Suite struct SelectionMappingTests {
    @Test func fitMapsADraggedRectangleToPicturePixelsFromTheTop() {
        // 1920x1080 in a 960x640 view: the picture is 960x540, centred, 50 points up from the bottom.
        let g = VideoGeometry(mode: .fit, videoSize: CGSize(width: 1920, height: 1080), viewSize: CGSize(width: 960, height: 640), backingScale: 2)
        #expect(g.videoRect == CGRect(x: 0, y: 50, width: 960, height: 540))
        // The top left quarter of the picture.
        #expect(g.pixelRect(for: CGRect(x: 0, y: 320, width: 480, height: 270)) == CGRect(x: 0, y: 0, width: 960, height: 540))
        // Dragged from bottom right to top left: the same rectangle with negative sizes.
        #expect(g.pixelRect(for: CGRect(x: 480, y: 590, width: -480, height: -270)) == CGRect(x: 0, y: 0, width: 960, height: 540))
    }
    @Test func whateverLiesOutsideThePictureIsCutOff() {
        let g = VideoGeometry(mode: .fit, videoSize: CGSize(width: 1920, height: 1080), viewSize: CGSize(width: 960, height: 640), backingScale: 2)
        // The whole view, bars included, is the whole picture.
        #expect(g.pixelRect(for: CGRect(x: -20, y: -20, width: 1000, height: 700)) == CGRect(x: 0, y: 0, width: 1920, height: 1080))
        // Only in the bar under the picture: nothing.
        #expect(g.pixelRect(for: CGRect(x: 100, y: 0, width: 200, height: 40)) == nil)
        #expect(g.pixelRect(for: CGRect(x: 100, y: 100, width: 0, height: 0)) == nil)
    }
    @Test func partPixelsAreTakenWhole() {
        let g = VideoGeometry(mode: .fit, videoSize: CGSize(width: 1920, height: 1080), viewSize: CGSize(width: 960, height: 540), backingScale: 2)
        // 10.25…20.25 points across is 20.5…40.5 pixels: 20…41.
        #expect(g.pixelRect(for: CGRect(x: 10.25, y: 0, width: 10, height: 540)) == CGRect(x: 20, y: 0, width: 21, height: 1080))
    }
    @Test func actualSizeMapsThroughThePan() {
        // 1920x1080 at 2x is 960x540 points in a 400x300 view, scrolled 100 right and 50 down.
        let g = VideoGeometry(mode: .actual, videoSize: CGSize(width: 1920, height: 1080), viewSize: CGSize(width: 400, height: 300), backingScale: 2, pan: CGPoint(x: 100, y: 50))
        // The whole view shows pixels 200…1000 across and 100…700 down.
        #expect(g.pixelRect(for: CGRect(x: 0, y: 0, width: 400, height: 300)) == CGRect(x: 200, y: 100, width: 800, height: 600))
        // The top left 10 points of the view.
        #expect(g.pixelRect(for: CGRect(x: 0, y: 290, width: 10, height: 10)) == CGRect(x: 200, y: 100, width: 20, height: 20))
    }
    @Test func actualSizeSmallerThanTheViewIsCentred() {
        let g = VideoGeometry(mode: .actual, videoSize: CGSize(width: 200, height: 100), viewSize: CGSize(width: 400, height: 300), backingScale: 1)
        #expect(g.pixelRect(for: CGRect(x: 100, y: 100, width: 200, height: 100)) == CGRect(x: 0, y: 0, width: 200, height: 100))
        #expect(g.pixelRect(for: CGRect(x: 0, y: 0, width: 50, height: 50)) == nil)
    }
}

@Suite struct ConnectionQualityTests {
    @Test func latencyAndGapsBothCount() {
        #expect(ConnectionQuality.rate(latencyMs: 12, recentGaps: 0) == .good)
        #expect(ConnectionQuality.rate(latencyMs: 60, recentGaps: 0) == .good)
        #expect(ConnectionQuality.rate(latencyMs: 61, recentGaps: 0) == .fair)
        #expect(ConnectionQuality.rate(latencyMs: 12, recentGaps: 1) == .fair)
        #expect(ConnectionQuality.rate(latencyMs: 150, recentGaps: 3) == .fair)
        #expect(ConnectionQuality.rate(latencyMs: 151, recentGaps: 0) == .poor)
        #expect(ConnectionQuality.rate(latencyMs: 12, recentGaps: 4) == .poor)
    }
    @Test func nothingMeasuredIsUnknown() {
        #expect(ConnectionQuality.rate(latencyMs: nil, recentGaps: 0) == .unknown)
        #expect(StreamStats().quality == .unknown)
        #expect(StreamStats().summary == "Connection not measured yet")
    }
    @Test func eachStateFillsTheBarsDifferently() {
        let bars = ConnectionQuality.allCases.map(\.bars)
        #expect(bars == bars.sorted())
        #expect(Set(bars).count == bars.count)
    }
    @Test func theSummaryIsWhatVoiceOverReads() {
        var s = StreamStats(); s.p50 = 12.4
        #expect(s.summary == "Connection good, 12 ms")
        s.recentGaps = 9
        #expect(s.summary == "Connection poor, 12 ms")
    }
    @Test func percentiles() {
        let samples = (1...100).map(Double.init)
        #expect(StreamStats.percentile(samples, 0.5) == 51)
        #expect(StreamStats.percentile(samples, 0.95) == 96)
        #expect(StreamStats.percentile(samples, 1) == 100)
        #expect(StreamStats.percentile([7], 0.95) == 7)
        #expect(StreamStats.percentile([], 0.5) == nil)
    }
    @Test func bitratesReadNaturally() {
        #expect(StreamStats.bitrate(850_000) == "850 kbit/s")
        #expect(StreamStats.bitrate(12_440_000) == "12.4 Mbit/s")
        #expect(StreamStats.bitrate(20_000_000) == "20 Mbit/s")
    }
}

@Suite struct ScreenshotNameTests {
    private let utc = TimeZone(identifier: "UTC")!
    // 2026-12-09 10:15:30 UTC.
    private let date = Date(timeIntervalSince1970: 1_796_811_330)

    @Test func theMacTheTargetAndTheTime() {
        #expect(ScreenshotName.stem(server: "Studio Mac", target: "Build server", date: date, timeZone: utc) == "Studio Mac Build server 2026-12-09 at 10.15.30")
    }
    @Test func aTargetNamedLikeItsMacIsNotSaidTwice() {
        #expect(ScreenshotName.stem(server: "Studio Mac", target: "Studio Mac", date: date, timeZone: utc) == "Studio Mac 2026-12-09 at 10.15.30")
        #expect(ScreenshotName.stem(server: "Studio Mac", target: nil, date: date, timeZone: utc) == "Studio Mac 2026-12-09 at 10.15.30")
    }
    @Test func theTimeIsLocal() {
        let singapore = TimeZone(identifier: "Asia/Singapore")!
        #expect(ScreenshotName.stem(server: "A", target: nil, date: date, timeZone: singapore) == "A 2026-12-09 at 18.15.30")
    }
    @Test func namesCannotLeaveTheFolderOrHideTheFile() {
        #expect(ScreenshotName.stem(server: "../../etc", target: "a/b:c", date: date, timeZone: utc) == "-..-etc a-b-c 2026-12-09 at 10.15.30")
        #expect(ScreenshotName.stem(server: ".hidden", target: "x\ny", date: date, timeZone: utc) == "hidden x-y 2026-12-09 at 10.15.30")
        #expect(ScreenshotName.stem(server: "", target: "", date: date, timeZone: utc) == "2026-12-09 at 10.15.30")
    }
    @Test func aTakenNameGetsANumber() {
        let taken: Set = ["A.png", "A 2.png"]
        #expect(ScreenshotName.unused(stem: "A", exists: taken.contains) == "A 3.png")
        #expect(ScreenshotName.unused(stem: "B", exists: taken.contains) == "B.png")
    }
}

@Suite struct DisplaySwitcherTests {
    @Test func twoOrThreeDisplaysAreSegments() {
        #expect([1, 2, 3, 4, 8].map(DisplaySwitcher.usesSegments) == [false, true, true, false, false])
    }
    @Test func shortNamesAreShownAndLongOnesNumbered() {
        #expect(DisplaySwitcher.segmentTitles(["Left", "Right"]) == ["Left", "Right"])
        #expect(DisplaySwitcher.segmentTitles(["Left monitor in the lab", "Right"]) == ["1", "2"])
        #expect(DisplaySwitcher.segmentTitles(["Display", "Display"]) == ["1", "2"])
    }
}

@Suite struct PowerCycleTests {
    @Test func everyStepTheServerSendsHasItsOwnWords() {
        let said = ["off", "wait", "on"].map(PowerCycle.describe)
        #expect(Set(said).count == 3)
        #expect(PowerCycle.describe(step: "later") == "In progress…")
    }
}

@Suite struct RecognisedTextTests {
    private func piece(_ text: String, x: CGFloat, y: CGFloat) -> RecognisedText.Piece {
        .init(box: CGRect(x: x, y: y, width: 0.2, height: 0.04), text: text)
    }
    @Test func linesRunTopToBottomAndLeftToRight() {
        // Vision's boxes count from the bottom: the greatest y is the top line.
        let found = [piece("Enabled", x: 0.6, y: 0.805), piece("Exit", x: 0.1, y: 0.2), piece("Secure Boot", x: 0.1, y: 0.8), piece("Main", x: 0.1, y: 0.9)]
        #expect(RecognisedText.lines(found) == ["Main", "Secure Boot  Enabled", "Exit"])
    }
    @Test func cyrillicLookalikesInLatinWordsArePutBack() {
        // "[АНСІ]" here is written with Cyrillic А, Н, С and І.
        #expect(RecognisedText.withoutLookalikes("SATA Mode  [\u{0410}\u{041D}\u{0421}\u{0406}]\nnext") == "SATA Mode  [AHCI]\nnext")
        #expect(RecognisedText.withoutLookalikes("B\u{043E}\u{043E}t") == "Boot")
    }
    @Test func realCyrillicWordsAreLeftAlone() {
        #expect(RecognisedText.withoutLookalikes("Загрузка системы") == "Загрузка системы")
        #expect(RecognisedText.withoutLookalikes("plain ASCII, ünïcödé") == "plain ASCII, ünïcödé")
        #expect(RecognisedText.withoutLookalikes("") == "")
    }
    @Test func nothingFoundIsNoLines() {
        #expect(RecognisedText.lines([]).isEmpty)
    }
}

@Suite struct PowerQuestionTests {
    @Test func aShortPressIsAskedAboutOnlyWhereItCouldSwitchAMachineOffOrTakeControl() {
        // Off or asleep, and nobody's: it is what starts the machine, and needs no question.
        #expect(PowerQuestion.press(target: "Build server", showingPicture: false, heldByOther: false) == nil)
        // Showing a picture: it is running, and a press begins a shutdown.
        let running = PowerQuestion.press(target: "Build server", showingPicture: true, heldByOther: false)
        #expect(running?.title == "Press the power button of Build server?" && running?.button == "Press Power Button")
        #expect(running?.text.contains("shut down or sleep") == true && running?.text.contains("Another viewer") == false)
        // Somebody else is working on it: it says so, whatever the machine is doing.
        for showing in [false, true] {
            let taken = PowerQuestion.press(target: "Build server", showingPicture: showing, heldByOther: true)
            #expect(taken?.text.hasSuffix("\n\nAnother viewer is in control of Build server. This takes control from them.") == true)
            #expect(taken?.text.contains("is running") == showing)
        }
    }
    @Test func theOnesThatCutPowerAlwaysAskAndSayWhenControlIsTaken() {
        let sheets = [PowerQuestion.hold, PowerQuestion.reset, PowerQuestion.cycle]
        for make in sheets {
            let free = make("Lab", false), taken = make("Lab", true)
            #expect(free.text.contains("Anything not saved on Lab is lost") && !free.text.contains("Another viewer"))
            #expect(taken.title == free.title && taken.button == free.button && taken.text == free.text + "\n\n" + PowerQuestion.takeover("Lab"))
        }
        #expect(sheets.map { $0("Lab", false).button } == ["Force Off", "Reset", "Power Cycle"])
        #expect(PowerQuestion.cycle(target: "Lab", heldByOther: false).text.contains("stopping it part-way leaves Lab switched off"))
    }
    @Test func stoppingACycleIsCalledWhatItDoes() {
        // The hold cannot be taken back: stopping leaves the machine off, and is named for that.
        #expect(PowerCycle.stopTitle(step: "off") == "Leave Off" && PowerCycle.stopTitle(step: "wait") == "Leave Off")
        #expect(PowerCycle.stopTitle(step: "on") == nil)                    // the press that starts it is already under way
        #expect(PowerCycle.announcement(step: "off", canStop: true) == "Holding the power button to switch off. Leave Off stops here and leaves it switched off.")
        #expect(PowerCycle.announcement(step: "off", canStop: false) == "Holding the power button to switch off.")
        #expect(PowerCycle.announcement(step: "on", canStop: true) == "Pressing the power button to switch on.")
    }
}

@Suite struct PasteErrorTests {
    @Test func onlyAnswersAboutAPasteEndOne() {
        for code in ["layout", "too_large", "hid_unavailable", "no_control", "no_target", "busy"] { #expect(PasteErrors.endsPaste(code), "\(code)") }
        // Something else went wrong while the text is still being typed: it goes on, and so does its Stop button.
        for code in ["no_power", "confirm", "no_daemon", "no_codec", "bad_message", "unexpected", "server_error", "no_wake", "no_recording", "recording_stopped", "no_display", ""] {
            #expect(!PasteErrors.endsPaste(code), "\(code)")
        }
    }
}

@Suite struct HUDPlacementTests {
    @Test func marksGoBesideThePictureWhereThereIsRoom() {
        // A 24-point badge in a 60-point strip above the picture: in the middle of the strip, off the picture.
        #expect(HUDPlacement.edgeOffset(item: 24, band: 60, inset: 10) == (18, false))
        #expect(HUDPlacement.edgeOffset(item: 24, band: 36, inset: 10) == (6, false))             // it just fits, with its margins
        #expect(HUDPlacement.edgeOffset(item: 24, band: 35, inset: 10) == (6, false))             // a little less than it would like, but still off the picture
        #expect(HUDPlacement.edgeOffset(item: 40, band: 80, inset: 24) == (20, false))
        #expect(HUDPlacement.edgeOffset(item: 52, band: 60, inset: 24) == (6, false))             // a two-line pill
        // A strip too narrow for it: as far into the strip as it goes, and over the picture by the rest,
        // where it will have to make way for the pointer.
        #expect(HUDPlacement.edgeOffset(item: 24, band: 20, inset: 10) == (6, true))
        #expect(HUDPlacement.edgeOffset(item: 52, band: 10, inset: 24) == (14, true))
        // The picture fills the view (or is larger, at actual size): where it always was.
        #expect(HUDPlacement.edgeOffset(item: 24, band: 0, inset: 10) == (10, true))
        #expect(HUDPlacement.edgeOffset(item: 24, band: -200, inset: 10) == (10, true))
        #expect(HUDPlacement.edgeOffset(item: 52, band: 0, inset: 24) == (24, true))
    }
    @Test func aMarkOverThePictureMakesWayForThePointer() {
        let badge = CGRect(x: 400, y: 566, width: 110, height: 24)
        #expect(HUDPlacement.yields(to: CGPoint(x: 450, y: 580), frame: badge))                   // on it
        #expect(HUDPlacement.yields(to: CGPoint(x: 380, y: 545), frame: badge))                   // coming up to it
        #expect(!HUDPlacement.yields(to: CGPoint(x: 450, y: 500), frame: badge))
        #expect(!HUDPlacement.yields(to: CGPoint(x: 100, y: 580), frame: badge))
        #expect(!HUDPlacement.yields(to: nil, frame: badge))                                      // captured, or over another window
        #expect(!HUDPlacement.yields(to: .zero, frame: .zero))                                    // not laid out yet
    }
}

@Suite struct WakeStatusTests {
    @Test func wakingIsShownOnlyWhileThereIsNoPicture() {
        // A viewer arriving wakes the server Mac every time; over a working picture nothing is said.
        #expect(WakeStatus.state(waking: true, showingPicture: true, canWake: true, noSignal: false) == .none)
        #expect(WakeStatus.state(waking: true, showingPicture: false, canWake: true, noSignal: false) == .waking)
        #expect(WakeStatus.state(waking: true, showingPicture: false, canWake: false, noSignal: true) == .waking)
    }

    @Test func noSignalOffersAWakeOnlyToThoseWhoMayAsk() {
        #expect(WakeStatus.state(waking: false, showingPicture: false, canWake: true, noSignal: true) == .asleepOrOff)
        #expect(WakeStatus.state(waking: false, showingPicture: false, canWake: false, noSignal: true) == .none)
        // Still waiting for the first frame of a picture that is there: not a reason to wake.
        #expect(WakeStatus.state(waking: false, showingPicture: false, canWake: true, noSignal: false) == .none)
    }

    @Test func wording() {
        #expect(WakeStatus.wakingText("Studio") == "Waking Studio…")
        #expect(WakeStatus.sent("Studio").text == "Wake sent to Studio")
        #expect(!WakeStatus.sent("Studio").detail.contains("Wake-on-LAN"))
    }
}

@Suite struct VideoPauseTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1000)

    @Test func aVisiblePictureIsNeverPaused() {
        var p = VideoPause()
        for s in 0..<10 { #expect(p.update(visible: true, now: t0 + Double(s)) == nil) }
        #expect(!p.paused)
    }
    @Test func pausesOnlyAfterStayingOutOfSight() {
        var p = VideoPause()
        #expect(p.update(visible: false, now: t0) == nil)
        #expect(p.update(visible: false, now: t0 + VideoPause.delay - 0.1) == nil)
        #expect(p.update(visible: false, now: t0 + VideoPause.delay) == .pause)
        #expect(p.paused)
        #expect(p.update(visible: false, now: t0 + 60) == nil)            // said once
    }
    @Test func aGlanceAwayDoesNotPause() {
        var p = VideoPause()
        _ = p.update(visible: false, now: t0)
        #expect(p.update(visible: true, now: t0 + 1) == nil)
        // The clock starts again from the next time it goes out of sight.
        #expect(p.update(visible: false, now: t0 + 2) == nil)
        #expect(p.update(visible: false, now: t0 + 2 + VideoPause.delay - 0.5) == nil)
        #expect(p.update(visible: false, now: t0 + 2 + VideoPause.delay) == .pause)
    }
    @Test func resumesAtOnceWhenSeenAgain() {
        var p = VideoPause()
        _ = p.update(visible: false, now: t0)
        _ = p.update(visible: false, now: t0 + 5)
        #expect(p.update(visible: true, now: t0 + 5.01) == .resume)
        #expect(!p.paused)
        #expect(p.update(visible: true, now: t0 + 6) == nil)
    }
    @Test func aNewSubscriptionIsRunning() {
        var p = VideoPause()
        _ = p.update(visible: false, now: t0)
        _ = p.update(visible: false, now: t0 + 5)
        p.reset()
        #expect(!p.paused)
        #expect(p.update(visible: true, now: t0 + 6) == nil)               // nothing to resume
        #expect(p.update(visible: false, now: t0 + 7) == nil)              // and the wait starts afresh
    }
}

@Suite struct FrameRatePolicyTests {
    @Test func thePictureBeingWorkedInGetsEveryFrame() {
        #expect(FrameRatePolicy.wanted(inFront: true, lowPower: false) == nil)
    }
    @Test func fewerWhenOnlyLookedAtOrSavingPower() {
        #expect(FrameRatePolicy.wanted(inFront: false, lowPower: false) == 30)
        #expect(FrameRatePolicy.wanted(inFront: true, lowPower: true) == 30)
        #expect(FrameRatePolicy.wanted(inFront: false, lowPower: true) == 15)
    }
    @Test func neverMoreThanWasChosen() {
        #expect(FrameRatePolicy.wanted(inFront: true, lowPower: false, atMost: nil) == nil)
        #expect(FrameRatePolicy.wanted(inFront: true, lowPower: false, atMost: 60) == 60)
        #expect(FrameRatePolicy.wanted(inFront: false, lowPower: false, atMost: 60) == 30)
        #expect(FrameRatePolicy.wanted(inFront: false, lowPower: false, atMost: 15) == 15)
    }
}

@Suite struct PictureQualityTests {
    @Test func automaticAsksForNothing() {
        #expect(PictureQuality.automatic.request(tid: 3) == ViewQuality(tid: 3))
        #expect(PictureQuality.automatic.preset?.name == "Automatic")
    }
    @Test func everyPresetIsItself() {
        #expect(Set(PictureQuality.presets.map(\.quality)).count == PictureQuality.presets.count)
        for p in PictureQuality.presets { #expect(p.quality.preset?.name == p.name) }
        #expect(PictureQuality(height: 1080).preset == nil)
    }
    @Test func onlySmallerSizesAreOffered() {
        #expect(PictureQuality.heights(below: 1080, chosen: nil) == [720, 540])
        #expect(PictureQuality.heights(below: 1964, chosen: nil) == [1440, 1080, 720, 540])
        // Chosen on a larger screen: still listed, so that it can be seen to be chosen.
        #expect(PictureQuality.heights(below: 900, chosen: 1080) == [1080, 720, 540])
    }
    @Test func sizesAreNamedAsTheyComeOut() {
        #expect(PictureQuality.sizeName(height: 720, of: (1920, 1080)) == "1280 × 720")
        #expect(PictureQuality.sizeName(height: 1080, of: (3024, 1964)) == "1662 × 1080")
        #expect(PictureQuality.sizeName(height: 1080, of: (1440, 900)) == "1440 × 900")       // never up
        #expect(PictureQuality.sizeName(height: 720, of: nil) == "720 lines")
    }
    @Test func actualSizeKeepsStillWhenThePictureIsReduced() {
        var g = VideoGeometry()
        g.mode = .actual; g.backingScale = 2; g.viewSize = CGSize(width: 800, height: 600)
        g.screenSize = CGSize(width: 1920, height: 1080)
        let full = g.videoRect
        g.videoSize = CGSize(width: 960, height: 540)
        #expect(g.videoRect == full)
        // Of another shape (the screen has just been turned): the picture is believed.
        g.videoSize = CGSize(width: 1080, height: 1920)
        #expect(g.pictureSize == CGSize(width: 540, height: 960))
    }
    @Test func theNearestResolutionToTheWindow() {
        let modes = [(2560, 1440), (1920, 1080), (1512, 982), (1440, 900), (1280, 720), (1024, 768)].map { DisplayMode(width: $0.0, height: $0.1) }
        func near(_ w: Double, _ h: Double) -> Int? { DisplayWish.nearest(to: CGSize(width: w, height: h), in: modes)?.width }
        #expect(near(1500, 960) == 1512)
        #expect(near(1000, 760) == 1024)
        #expect(near(5120, 2880) == 2560)
        #expect(near(1270, 700) == 1280)
        #expect(near(0, 0) == nil)
        #expect(DisplayWish.nearest(to: CGSize(width: 100, height: 100), in: []) == nil)
    }
}

@Suite struct KeyboardMatchTests {
    @Test func aTargetWithTheSameKeysNeedsNothing() {
        #expect(KeyboardMatch.state(host: Layouts.us, target: "us", source: "configured", translates: true) == .same)
        #expect(KeyboardMatch.state(host: Layouts.us, target: "us", source: "detected", translates: true) == .same)
        #expect(KeyboardMatch.state(host: nil, target: "de", source: "configured", translates: true) == .same)
    }
    @Test func differentKeysAreTranslatedUnlessPositionsWereAskedFor() {
        #expect(KeyboardMatch.state(host: Layouts.de, target: "us", source: "chosen", translates: true) == .translated)
        #expect(KeyboardMatch.state(host: Layouts.us, target: "German", source: "detected", translates: true) == .translated)
        #expect(KeyboardMatch.state(host: Layouts.us, target: "fr", source: "configured", translates: false) == .positions)
    }
    @Test func nobodyKnowsTheTargetsLayout() {
        // Only worth a word to someone whose own keyboard is not a US one.
        for source in ["assumed", nil] {
            #expect(KeyboardMatch.state(host: Layouts.us, target: "us", source: source, translates: true) == .same)
            #expect(KeyboardMatch.state(host: Layouts.fr, target: "us", source: source, translates: true) == .unknown)
        }
    }
    @Test func layoutsAreNamedForPeople() {
        #expect(LayoutName.title("uk-windows") == "British (Windows)")
        #expect(LayoutName.title("mac:SwissGerman") == "Swiss German (Mac)")
        #expect(LayoutName.title("mac:Spanish-ISO") == "Spanish ISO (Mac)")
        #expect(LayoutName.title("/etc/matrix/mine.json") == "mine.json")
        #expect(LayoutName.title("U.S.") == "U.S.")
    }
    @Test func settingsFromBeforeThisSendCharacters() throws {
        func keys(_ json: String) throws -> ViewerSettings.Keys { try JSONDecoder().decode(ViewerSettings.self, from: Data(json.utf8)).keys }
        #expect(try keys("{}") == .characters)
        #expect(try keys(#"{"keys":"positions"}"#) == .positions)
        #expect(try keys(#"{"keys":"nonsense"}"#) == .characters)
    }
}
