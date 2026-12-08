import Testing
import Foundation
import CoreGraphics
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
