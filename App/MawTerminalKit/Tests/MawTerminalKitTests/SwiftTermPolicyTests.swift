import AppKit
import ImageIO
import SwiftTerm
import Testing
import UniformTypeIdentifiers

@testable import MawTerminalKit

/// `shm_open(2)`, which Swift does not import because its mode is a variadic argument. On Apple
/// silicon such an argument lies on the stack, that is after the eight that registers hold.
@_silgen_name("shm_open")
private func openSharedMemory(
    _ name: UnsafePointer<CChar>, _ flags: Int32, _: Int, _: Int, _: Int, _: Int, _: Int, _: Int,
    _ mode: Int
) -> Int32

/// What the app needs of the SwiftTerm that it uses, so that no later version can let a program
/// reach the Mac's files again, end the app, or take something away
/// (docs/decisions/0008-app-package.md, "Amendment of 2026-12-26").
@MainActor
@Suite struct SwiftTermPolicyTests {
    typealias IdleSession = PaneControllerTests.IdleSession

    /// A local pane and a Linux pane: both show what comes from elsewhere.
    nonisolated static let profiles: [Profile] = [
        .localShell("/bin/sh"), .distribution("Ubuntu-24.04"),
    ]

    /// A pane in a window that is never shown, which gives it the scale of the main screen.
    static func pane(_ profile: Profile = .localShell("/bin/sh"), height: CGFloat = 1_000) -> (
        PaneController, IdleSession, NSWindow
    ) {
        let session = IdleSession()
        let pane = PaneController(profile: profile, session: session, mac: FakeMac().reach)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_600, height: height), styleMask: .borderless,
            backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane.terminalView
        return (pane, session, window)
    }

    // MARK: - Pictures that a program names instead of sending them

    /// What a pane answers to a picture of one pixel, whose data `name` names by `medium`.
    static func answer(to medium: String, _ name: String, in profile: Profile) -> String {
        let (pane, session, window) = pane(profile)
        defer { window.close() }
        let name = Data(name.utf8).base64EncodedString()
        pane.terminalView.feed(
            text: "\u{1B}_Ga=t,i=7,f=32,s=1,v=1,t=\(medium);\(name)\u{1B}\\")
        return String(decoding: session.input, as: UTF8.self)
    }

    /// Runs `body` with a file that holds one pixel, in a folder of the kind whose files
    /// SwiftTerm 1.20.0 deleted once it had read them.
    static func withAPixelsFile(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "maw-tty-graphics-protocol-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "pixel")
        try Data([255, 0, 0, 255]).write(to: file)
        try body(file)
    }

    /// A program learns nothing about the Mac's files: the same refusal for a file, a folder,
    /// and a name that nothing has.
    @Test(arguments: profiles)
    func aPictureNamedAsAFileIsRefusedWhetherTheFileExistsOrNot(_ profile: Profile) throws {
        try Self.withAPixelsFile { file in
            let names = [file.path, file.path + "-missing", file.deletingLastPathComponent().path]
            let answers = names.map { Self.answer(to: "f", $0, in: profile) }
            #expect(Set(answers).count == 1, "\(answers)")
            #expect(answers[0].hasPrefix("\u{1B}_Gi=7;E"), "\(answers)")
        }
    }

    @Test(arguments: profiles)
    func aPictureNamedAsATemporaryFileIsRefusedAndTheFileStays(_ profile: Profile) throws {
        try Self.withAPixelsFile { file in
            let refusal = Self.answer(to: "f", file.path + "-missing", in: profile)
            #expect(Self.answer(to: "t", file.path, in: profile) == refusal)
            #expect((try? Data(contentsOf: file)) == Data([255, 0, 0, 255]))
        }
    }

    @Test(arguments: profiles)
    func aPictureInSharedMemoryIsRefusedAndTheMemoryStays(_ profile: Profile) throws {
        // At most 31 bytes (`PSHMNAMLEN`).
        let name = "/maw-\(UUID().uuidString.prefix(18))"
        let memory = openSharedMemory(name, O_CREAT | O_EXCL | O_RDWR, 0, 0, 0, 0, 0, 0, 0o600)
        try #require(memory >= 0, "shm_open: errno \(errno)")
        defer {
            close(memory)
            shm_unlink(name)
        }
        try #require(ftruncate(memory, 4) == 0)
        let refusal = Self.answer(to: "f", "/maw-missing", in: profile)
        #expect(Self.answer(to: "s", name, in: profile) == refusal)
        let again = openSharedMemory(name, O_RDONLY, 0, 0, 0, 0, 0, 0, 0)
        #expect(again >= 0, "the object is gone")
        if again >= 0 { close(again) }
    }

    /// The decoder of a format outside SwiftTerm's list, such as PDF, never sees a program's
    /// bytes. The same picture as PNG is shown.
    @Test(arguments: profiles)
    func onlyAPictureInAListedFormatIsShown(_ profile: Profile) throws {
        let pdf = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 128, height: 128)
        let consumer = try #require(CGDataConsumer(data: pdf))
        let page = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        page.beginPDFPage(nil)
        page.fill(box)
        page.endPDFPage()
        page.closePDF()
        let png = try Self.png(128, 128)
        #expect(Self.rowsOfITermPicture(pdf as Data, in: profile) == 0)
        #expect(Self.rowsOfITermPicture(png, in: profile) > 0)
    }

    // MARK: - Sequences that ended or hung the app

    /// Each ended the whole app with SwiftTerm 1.20.0, or read outside the memory of a line (the
    /// fourth), or asked for 24 GB of memory (the last). NEVER run the last one with 1.20.0.
    nonisolated static let harmfulSequences: [String] = [
        "\u{1B}]104;-1\u{07}",
        "\u{1B}_Ga=d,d=r,x=9999999999,y=9999999999\u{1B}\\",
        // The checksum of a screen whose characters have the highest code points, whose sum does
        // not fit in 32 bits from 3,856 cells on.
        String(repeating: "\u{10FFFD}", count: 20_000) + "\u{1B}[1;1;1;1;999;999*y",
        // A wide character in the last of 132 columns, beside margins of one column, and then 80
        // columns (SwiftTerm's testDECCOLMNarrowingDoesNotOverread).
        "\u{1B}[?40h\u{1B}[?3h\u{1B}[?40h" + String(repeating: "0123456789", count: 66)
            + "\r\n\u{1B}[?69h\u{1B}[670s\u{1B}[F\u{1F600}\n\u{1B}[?3l",
        // The first 24 bytes of a GIF, which macOS reads as a picture without a size.
        "\u{1B}]1337;File=inline=1;width=2:R0lGODlhAQABAAAAACwAAAAAAQABAAA=\u{07}",
        "\u{1B}Pq#1!999999999~\u{1B}\\",
    ]

    @Test(arguments: harmfulSequences.indices)
    func aHarmfulSequenceNeitherEndsNorHangsTheApp(_ index: Int) {
        let (pane, session, window) = Self.pane()
        defer { window.close() }
        let terminal = pane.terminalView.getTerminal()
        #expect(terminal.cols * terminal.rows > 3_856)
        pane.terminalView.feed(text: Self.harmfulSequences[index])
        if index == 2 {
            let answer = String(decoding: session.input, as: UTF8.self)
            #expect(answer.hasPrefix("\u{1B}P1!~") && answer.hasSuffix("\u{1B}\\"), "\(answer)")
        }
        pane.terminalView.feed(text: "\u{1B}[2J\u{1B}[Hstill here")
        #expect(terminal.getLine(row: 0)?.translateToString(trimRight: true) == "still here")
    }

    /// A sixel picture of 16 bytes whose repeat count asks for 72 MB is refused. 1.20.0 shows it.
    @Test func aSixelPictureWithAHugeRepeatCountIsRefused() {
        #expect(Self.rowsOfPicture("\u{1B}Pq#1!3000000~\u{1B}\\") == 0)
        #expect(Self.rowsOfPicture("\u{1B}Pq#1!300~\u{1B}\\") > 0)
    }

    // MARK: - What 1.21.0 lacks

    /// After a triple click, dragging and a shift-click both select whole lines.
    @Test(arguments: [false, true])
    func aSelectionThatBeganWithATripleClickGrowsByWholeLines(byShiftClick: Bool) throws {
        let (pane, _, window) = Self.pane()
        defer { window.close() }
        let view = pane.terminalView
        view.feed(text: "one one one\r\ntwo two two\r\nthree three three\r\nfour four\r\n")
        view.mouseDown(with: try view.click(.leftMouseDown, column: 2, row: 0, count: 3))
        if byShiftClick {
            view.mouseUp(with: try view.click(.leftMouseUp, column: 2, row: 0, count: 3))
            view.mouseDown(with: try view.click(.leftMouseDown, column: 4, row: 2, .shift))
        } else {
            view.mouseDragged(with: try view.click(.leftMouseDragged, column: 4, row: 2))
        }
        #expect(
            view.getSelection()?.trimmingCharacters(in: .newlines)
                == "one one one\ntwo two two\nthree three three")
    }

    /// In a full-screen program the wheel sends arrow keys, unless the program has switched that
    /// off (mode 1007).
    @Test func theWheelSendsNoKeysAfterAProgramSwitchedThemOff() throws {
        let (pane, session, window) = Self.pane()
        defer { window.close() }
        let event = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0,
                wheel3: 0))
        event.location = CGPoint(x: 10, y: 10)
        let wheel = try #require(NSEvent(cgEvent: event))
        pane.terminalView.feed(text: "\u{1B}[?1049h")
        pane.terminalView.scrollWheel(with: wheel)
        #expect(String(decoding: session.input, as: UTF8.self) == "\u{1B}[B")
        session.input = []
        pane.terminalView.feed(text: "\u{1B}[?1007l")
        pane.terminalView.scrollWheel(with: wheel)
        #expect(session.input.isEmpty)
    }

    // MARK: - Large pictures

    /// The screenshot of a 6K display. It is made once and off the main thread, which the tests
    /// of the other suites need meanwhile.
    nonisolated static let screenshot = Task.detached { try png(6016, 3384) }

    /// A PNG of `width` by `height` pixels in the reddest color of `space`.
    nonisolated static func png(
        _ width: Int, _ height: Int, space: CFString = CGColorSpace.sRGB
    ) throws -> Data {
        try picture(.png, width, height, space: space, [1, 0, 0, 1])
    }

    /// A picture of one color, whose `components` end with the opacity. A TIFF is not compressed.
    nonisolated static func picture(
        _ type: UTType, _ width: Int, _ height: Int, space: CFString, _ components: [CGFloat]
    ) throws -> Data {
        let space = try #require(CGColorSpace(name: space))
        let alpha = space.model == .rgb ? CGImageAlphaInfo.noneSkipLast : .none
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: alpha.rawValue))
        context.setFillColor(try #require(CGColor(colorSpace: space, components: components)))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let uncompressed = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]]
        return try encoded(try #require(context.makeImage()), type, uncompressed)
    }

    /// The file of `image`, or of an animation that shows it `count` times.
    nonisolated static func encoded(
        _ image: CGImage, _ type: UTType, _ properties: [CFString: Any] = [:], count: Int = 1
    ) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, count, nil))
        for _ in 0..<count {
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        }
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Pixels without a pattern, the same in every run: the hardest picture to compress, and the
    /// first to show coarser colors.
    nonisolated static func noise(_ width: Int, _ height: Int) throws -> CGImage {
        var (pixels, value) = ([UInt32](repeating: 0, count: width * height), UInt32(1))
        for index in pixels.indices {
            // Marsaglia's xorshift.
            value ^= value << 13
            value ^= value >> 17
            value ^= value << 5
            pixels[index] = value
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        let provider = try #require(CGDataProvider(data: data as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        return try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent))
    }

    /// Colors that change from corner to corner, which make a small file.
    nonisolated static func gradient(_ width: Int, _ height: Int) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let gradient = try #require(
            CGGradient(
                colorSpace: space, colorComponents: [1, 0, 0, 1, 0, 1, 1, 1], locations: nil,
                count: 2))
        context.drawLinearGradient(
            gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        return try #require(context.makeImage())
    }

    /// The rows by which the cursor moves down for a picture: none if it is not shown.
    static func rowsOfPicture(_ sequence: String, in profile: Profile = .localShell("/bin/sh"))
        -> Int
    {
        let (pane, _, window) = pane(profile)
        defer { window.close() }
        pane.terminalView.feed(text: sequence)
        return pane.terminalView.getTerminal().getCursorLocation().y
    }

    nonisolated static func iTermPicture(_ data: Data, _ keys: String = "") -> String {
        "\u{1B}]1337;File=inline=1\(keys):\(data.base64EncodedString())\u{07}"
    }

    static func kittyPicture(_ data: Data, _ keys: String = "") -> String {
        "\u{1B}_Ga=T,i=7,f=100\(keys);\(data.base64EncodedString())\u{1B}\\"
    }

    /// A bitmap for `size` in points, in Display P3, whatever the screen can show.
    static func bitmap(_ size: NSSize, pixelsPerPoint scale: CGFloat) throws -> NSBitmapImageRep {
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0,
                bitsPerPixel: 0)?.retagging(with: .displayP3))
        bitmap.size = size
        return bitmap
    }

    static func drawn(_ view: NSView, pixelsPerPoint scale: CGFloat = 1) throws -> NSBitmapImageRep
    {
        let bitmap = try bitmap(view.bounds.size, pixelsPerPoint: scale)
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    static func rowsOfITermPicture(_ data: Data, in profile: Profile = .localShell("/bin/sh"))
        -> Int
    {
        rowsOfPicture(iTermPicture(data), in: profile)
    }

    /// It is shrunk to the 4,096 points that a picture may be wide, so it is 35 points high.
    @Test func aWidePanoramaIsShownInITermsWay() throws {
        #expect(Self.rowsOfITermPicture(try Self.png(12_000, 100)) == 3)
    }

    /// The resolution that a file claims makes this one 7,500,000,000,000 points high in the width
    /// of the pane. maw's commit must not count its lines one by one.
    @Test func aPictureOfAnOddShapeIsShrunkAtOnce() throws {
        let line = try Self.noise(1, 65_535)
        let tiff = try Self.encoded(
            line, .tiff, [kCGImagePropertyDPIWidth: 72_000, kCGImagePropertyDPIHeight: 1])
        var options = TerminalOptions.pane
        options.inlineImages.maximumDisplayRows = 8
        let view = MawTerminalView(
            frame: NSRect(x: 0, y: 0, width: 1_600, height: 1_000), options: options)
        view.feed(text: Self.iTermPicture(tiff, ";width=100%"))
        #expect(view.getTerminal().getCursorLocation().y == 8)
    }

    static func expectShownInKittysWay(
        _ png: Data, in pane: PaneController, _ session: IdleSession,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        pane.terminalView.feed(text: kittyPicture(png))
        #expect(
            String(decoding: session.input, as: UTF8.self) == "\u{1B}_Gi=7;OK\u{1B}\\",
            sourceLocation: sourceLocation)
        #expect(
            pane.terminalView.getTerminal().getCursorLocation().y > 0,
            sourceLocation: sourceLocation)
    }

    /// On a Retina display, SwiftTerm 1.21.0 shows a PNG in Kitty's way twice as wide and high.
    /// Where the main display is no Retina display, this test cannot fail.
    @Test func aPictureHasTheSameSizeInBothWays() throws {
        let png = try Self.png(128, 128)
        let rows = Self.rowsOfPicture(Self.kittyPicture(png))
        #expect(rows > 0)
        #expect(rows == Self.rowsOfITermPicture(png))
    }

    /// The ways in which a program shows a picture: placed by iTerm2's and by Kitty's sequence, and
    /// at cells that tmux or an editor writes for it (Kitty's placeholders).
    enum Way: CaseIterable { case iTerm, kitty, placeholders }

    static func sequence(_ png: Data, _ way: Way) -> String {
        switch way {
        case .iTerm: iTermPicture(png)
        case .kitty: kittyPicture(png)
        case .placeholders:
            // The cells of the first four rows. A mark names the row, and the color the picture.
            kittyPicture(png, ",U=1,q=2,c=8,r=4") + "\u{1B}[38;5;7m"
                + ["\u{305}", "\u{30D}", "\u{30E}", "\u{310}"].map {
                    "\u{10EEEE}\($0)\u{305}" + String(repeating: "\u{10EEEE}", count: 7) + "\r\n"
                }.joined()
        }
    }

    /// The photos of an iPhone are in Display P3, which has colors that sRGB lacks. SwiftTerm
    /// 1.21.0 shows them paler, which a main display that cannot show them hides from the tests.
    @Test(arguments: Way.allCases)
    func aPictureKeepsItsColors(_ way: Way) throws {
        let png = try Self.png(128, 128, space: CGColorSpace.displayP3)
        try Self.expectColor(
            CGColorSpace.displayP3, [1, 0, 0, 1], of: Self.sequence(png, way),
            inLines: way != .placeholders)
    }

    /// So does the cyan of a printer, which is no color of sRGB either.
    @Test func aPictureForAPrinterKeepsItsColors() throws {
        let (space, cyan) = (CGColorSpace.genericCMYK, [1, 0, 0, 0, 1] as [CGFloat])
        let jpeg = try Self.picture(.jpeg, 128, 128, space: space, cyan)
        try Self.expectColor(space, cyan, of: Self.iTermPicture(jpeg))
    }

    /// Many a phone saves a second picture with a photo, which says how bright its lights are (a
    /// gain map). The photo looks as AppKit shows it. SwiftTerm 1.21.0 ignores the gain map, and a
    /// copy of the pixels alone loses how far the lights go, which makes the photo darker.
    @available(macOS 15, *)
    @Test func aPhotoKeepsItsLights() throws {
        let photo = try Self.photoWithGainMap()
        let expected = try Self.colorOfLine { NSImage(data: photo)?.draw(in: $0) }
        let (pane, _, window) = Self.pane()
        defer { window.close() }
        pane.terminalView.feed(text: Self.iTermPicture(photo))
        let shown = try Self.cornerColor(of: pane.terminalView)
        #expect(abs(shown[0] - expected[0]) < 0.02, "\(shown), not \(expected)")
    }

    /// A photo of one color with a gain map, which has `side` pixels in each direction if it is
    /// given.
    @available(macOS 15, *)
    nonisolated static func photoWithGainMap(
        _ width: Int = 640, _ height: Int = 480, _ components: [CGFloat] = [1, 1, 1, 1],
        isTurned: Bool = false, of side: Int? = nil
    ) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        let float = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 16, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | float))
        context.setFillColor(try #require(CGColor(colorSpace: space, components: components)))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let photo = try encoded(
            try #require(context.makeImage()), .jpeg,
            [
                kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOGainmap,
                kCGImagePropertyOrientation: isTurned ? 6 : 1,
            ])
        guard let side else { return photo }
        let source = try #require(CGImageSourceCreateWithData(photo as CFData, nil))
        let kind = kCGImageAuxiliaryDataTypeISOGainMap
        var map = try #require(
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kind) as? [CFString: Any])
        map[kCGImageAuxiliaryDataInfoData] = Data(count: side * side)
        map[kCGImageAuxiliaryDataInfoDataDescription] = [
            "Width": side, "Height": side, "BytesPerRow": side,
            "PixelFormat": Int(kCVPixelFormatType_OneComponent8),
        ]
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(
            destination, try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)), nil)
        CGImageDestinationAddAuxiliaryDataInfo(destination, kind, map as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// AppKit draws an image's canvas with the greatest scale of all displays, also while the
    /// keyboard is in a window on a display with a lower one. This picture is enlarged only with
    /// the scale of a Retina display, so without such a display the test cannot fail.
    @Test func anEnlargedPictureLooksTheSameWhileTheKeyboardIsOnAnotherDisplay() throws {
        final class LowerDisplay: NSScreen {
            override var backingScaleFactor: CGFloat { 1 }
        }
        let png = try Self.encoded(Self.noise(512, 384), .png)
        let expected = try Self.look(of: png)
        let main = try #require(
            class_getClassMethod(NSScreen.self, #selector(getter: NSScreen.main)))
        let other = class_createInstance(LowerDisplay.self, 0)
        let isOnOther: @convention(block) (AnyObject) -> Any? = { _ in other }
        // Nothing else runs on the main thread before the method has its own code again.
        let own = method_setImplementation(main, imp_implementationWithBlock(isOnOther))
        defer { method_setImplementation(main, own) }
        try #require(NSScreen.main?.backingScaleFactor == 1)
        #expect(try Self.look(of: png) == expected)
    }

    /// Where rounding makes a picture a little wider than asked for, AppKit cuts each part of it
    /// that it draws, so a last column of pixels that the picture covers in part is fainter. A
    /// picture whose lines come from one drawing looks the same, also the page of a scanner, whose
    /// resolution gives it a size that is no whole number of points.
    @Test(arguments: [nil, 300])
    func theRightEdgeOfAPictureLooksAsAppKitDrawsItsParts(_ resolution: Int?) throws {
        var properties = [CFString: Any]()
        properties[kCGImagePropertyDPIWidth] = resolution
        properties[kCGImagePropertyDPIHeight] = resolution
        let picture = try Self.encoded(Self.gradient(1_240, 877), .png, properties)
        let image = try #require(NSImage(data: picture))
        let (all, scale) = (image.size, NSScreen.screens.map(\.backingScaleFactor).max() ?? 1)
        // The heights at which this is so, and about half of the last column is covered.
        let heights = (100...600).map { CGFloat($0) }.filter {
            let width = $0 * all.width / all.height
            let covered = (width * scale).truncatingRemainder(dividingBy: 1)
            return all.width * (width / all.width) > width && (0.35...0.65).contains(covered)
        }
        try #require(!heights.isEmpty)
        let (pane, _, window) = Self.pane(height: 200)
        defer { window.close() }
        for height in heights.prefix(3) {
            let line = NSImage(size: NSSize(width: height * all.width / all.height, height: 16))
            line.lockFocus()
            image.draw(
                in: NSRect(origin: .zero, size: line.size),
                from: NSRect(
                    x: 0, y: all.height / 2, width: all.width, height: all.height / height * 16),
                operation: .copy, fraction: 1)
            line.unlockFocus()
            let size = NSSize(width: line.size.width.rounded(.up), height: 16)
            let expected = try Self.drawn(line, size, pixelsPerPoint: scale)
            pane.terminalView.feed(
                text: "\u{1B}c\u{1B}[?25l"
                    + Self.iTermPicture(picture, ";height=\(Int(height))px"))
            let shown = try Self.drawn(pane.terminalView, pixelsPerPoint: scale)
            let opacities = [shown, expected].map {
                $0.colorAt(x: expected.pixelsWide - 1, y: Int(8 * scale))?.alphaComponent ?? -1
            }
            #expect(abs(opacities[0] - opacities[1]) < 0.02, "\(opacities) at \(height) points")
        }
    }

    /// The pixels of a new pane that shows `png` in 16 lines.
    static func look(of png: Data) throws -> Data {
        let (pane, _, window) = pane(height: 400)
        defer { window.close() }
        pane.terminalView.feed(text: "\u{1B}[?25l" + iTermPicture(png, ";height=16"))
        let drawn = try drawn(pane.terminalView, pixelsPerPoint: 2)
        return Data(
            bytes: try #require(drawn.bitmapData), count: drawn.bytesPerRow * drawn.pixelsHigh)
    }

    /// Expects a pane to show `sequence`'s picture of one color in that color. The lines of a
    /// placed picture are images of their own, which hold only the colors that the main display can
    /// show.
    static func expectColor(
        _ space: CFString, _ components: [CGFloat], of sequence: String, inLines: Bool = true,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let (pane, _, window) = pane()
        defer { window.close() }
        pane.terminalView.feed(text: sequence)
        let shown = try cornerColor(of: pane.terminalView)
        let color = try #require(
            CGColorSpace(name: space).flatMap { CGColor(colorSpace: $0, components: components) }
                .flatMap { NSColor(cgColor: $0)?.usingColorSpace(.displayP3) })
        var expected = [color.redComponent, color.greenComponent, color.blueComponent]
        if inLines {
            expected = try colorOfLine {
                color.setFill()
                $0.fill()
            }
        }
        #expect(
            zip(shown, expected).allSatisfy { abs($0 - $1) < 0.02 }, "\(shown), not \(expected)",
            sourceLocation: sourceLocation)
    }

    /// The color that a line's image has where `draw` fills it.
    static func colorOfLine(_ draw: (NSRect) -> Void) throws -> [CGFloat] {
        let view = NSImageView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        let image = NSImage(size: view.frame.size)
        image.lockFocus()
        draw(view.frame)
        image.unlockFocus()
        view.image = image
        return try cornerColor(of: view)
    }

    /// The color near the top left corner of `view`, in Display P3.
    static func cornerColor(of view: NSView) throws -> [CGFloat] {
        try color(of: drawn(view))
    }

    static func color(of bitmap: NSBitmapImageRep) throws -> [CGFloat] {
        let color = try #require(bitmap.colorAt(x: 20, y: 20))
        return [color.redComponent, color.greenComponent, color.blueComponent]
    }

    /// The picture as AppKit draws it into a bitmap of `size` points.
    static func drawn(
        _ image: NSImage, _ size: NSSize, pixelsPerPoint scale: CGFloat = 1
    ) throws -> NSBitmapImageRep {
        let bitmap = try bitmap(size, pixelsPerPoint: scale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: size))
        return bitmap
    }

    /// The marks of Kitty's first 32 rows and columns.
    nonisolated static let marks = Array(
        ("\u{305}\u{30D}\u{30E}\u{310}\u{312}\u{33D}\u{33E}\u{33F}\u{346}\u{34A}\u{34B}\u{34C}"
            + "\u{350}\u{351}\u{352}\u{357}\u{35B}\u{363}\u{364}\u{365}\u{366}\u{367}\u{368}"
            + "\u{369}\u{36A}\u{36B}\u{36C}\u{36D}\u{36E}\u{36F}\u{483}\u{484}").unicodeScalars)

    /// Tests that hold the main thread for long, as a large picture does, or that measure the
    /// process. The other tests of this package need the main thread too, and some of them wait 5
    /// seconds at most, so CI runs these after them, one at a time.
    @MainActor
    @Suite struct Latency {
        typealias Policy = SwiftTermPolicyTests

        @Test func theScreenshotOfALargeDisplayIsShownInITermsWay() async throws {
            #expect(Policy.rowsOfITermPicture(try await Policy.screenshot.value) > 0)
        }

        @Test func theScreenshotOfALargeDisplayIsShownInKittysWay() async throws {
            let screenshot = try await Policy.screenshot.value
            let (pane, session, window) = Policy.pane()
            defer { window.close() }
            Policy.expectShownInKittysWay(screenshot, in: pane, session)
        }

        /// Its sequence has 72 MB, more than SwiftTerm takes by default.
        @Test func aPictureWithALargeFileIsShownInITermsWay() async throws {
            let sequence = try await Task.detached {
                let tiff = try Policy.picture(
                    .tiff, 4_000, 4_500, space: CGColorSpace.sRGB, [1, 0, 0, 1])
                #expect(tiff.count >= 54_000_000)
                return Array(Policy.iTermPicture(tiff, ";height=1").utf8)
            }.value
            let (pane, _, window) = Policy.pane()
            defer { window.close() }
            pane.terminalView.feed(byteArray: sequence[...])
            #expect(pane.terminalView.getTerminal().getCursorLocation().y == 1)
        }

        /// The screenshot of a long web page can still be read: it is as wide as any other picture
        /// of 1,000 pixels. Without maw's commit, SwiftTerm shrinks it until it is 4,096 points
        /// high.
        @Test func aLongPictureKeepsItsWidthInITermsWay() async throws {
            let png = try await Task.detached { try Policy.png(1_000, 20_000) }.value
            let (pane, _, window) = Policy.pane()
            defer { window.close() }
            let view = pane.terminalView
            view.feed(text: "\u{1B}[?25l" + Policy.iTermPicture(png))
            let width = Int(1_000 / window.backingScaleFactor)
            let drawn = try Policy.drawn(view)
            #expect(try #require(drawn.colorAt(x: width - 4, y: 400)).redComponent > 0.9)
            #expect(try #require(drawn.colorAt(x: width + 4, y: 400)).redComponent < 0.5)
        }

        /// While another tab is in front, a pane's view is in no window. SwiftTerm 1.21.0 then
        /// refuses a picture of more than 6.6 million pixels on a Mac with a Retina display.
        @Test func aLargePictureIsShownInKittysWayInABackgroundTab() throws {
            let (pane, session, window) = Policy.pane()
            window.contentView = nil
            window.close()
            Policy.expectShownInKittysWay(try Policy.png(3_200, 2_100), in: pane, session)
        }

        /// A phone saves a photo as its sensor lies, with EXIF data that say how to turn it. It has
        /// the colors that AppKit shows. SwiftTerm 1.21.0 shows ImageIO's thumbnail of such a file,
        /// whose colors are coarser, at least on a Mac that decodes a JPEG of this size in
        /// hardware.
        @Test func aTurnedPhotoKeepsItsColors() async throws {
            let (width, height) = (900, 1_600)
            let photo = try await Task.detached {
                let lying = try Policy.noise(height, width)
                return try Policy.encoded(lying, .jpeg, [kCGImagePropertyOrientation: 6])
            }.value
            let (pane, _, window) = Policy.pane(height: 1_800)
            defer { window.close() }
            let view = pane.terminalView
            view.feed(text: "\u{1B}[?25l" + Policy.iTermPicture(photo))
            // One pixel of the photo is one of the screen, so nothing is scaled.
            let scale = NSScreen.main?.backingScaleFactor ?? 1
            let shown = try Policy.drawn(view, pixelsPerPoint: scale)
            let size = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
            let expected = try Policy.drawn(
                try #require(NSImage(data: photo)), size, pixelsPerPoint: scale)
            let (a, b) = (try #require(shown.bitmapData), try #require(expected.bitmapData))
            var (compared, different) = (0, 0)
            for y in stride(from: 0, to: height, by: 5) {
                for x in stride(from: 0, to: width, by: 5) {
                    let (i, j) = (y * shown.bytesPerRow + x * 4, y * expected.bytesPerRow + x * 4)
                    compared += 1
                    if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[j + $0])) > 2 }) {
                        different += 1
                    }
                }
            }
            #expect(different * 1_000 < compared, "\(different) of \(compared) pixels differ")
        }

        /// AppKit turns such a photo into a bitmap that has the bytes of a pixel in another order.
        @available(macOS 15, *)
        @Test(arguments: Policy.Way.allCases)
        func aLargeTurnedPhotoWithAGainMapKeepsItsColors(_ way: Policy.Way) async throws {
            let photo = try await Task.detached {
                try Policy.photoWithGainMap(1_600, 1_200, [0.8, 0.3, 0.02, 1], isTurned: true)
            }.value
            let size = NSSize(width: 32, height: 32)
            let image = try #require(NSImage(data: photo))
            let expected =
                way == .placeholders
                ? try Policy.color(of: Policy.drawn(image, size))
                : try Policy.colorOfLine { image.draw(in: $0) }
            let (pane, _, window) = Policy.pane()
            defer { window.close() }
            pane.terminalView.feed(text: Policy.sequence(photo, way))
            let shown = try Policy.cornerColor(of: pane.terminalView)
            #expect(
                zip(shown, expected).allSatisfy { abs($0 - $1) < 0.02 }, "\(shown), not \(expected)"
            )
        }

        /// Of a file that is cut off, ImageIO may give no pixel. Its lines then stay empty.
        @Test(.enabled(if: File.writable.contains(.heic)))
        func aDamagedPictureLeavesItsLinesEmpty() async throws {
            let picture = try await Task.detached {
                try Policy.encoded(Policy.gradient(1_600, 1_300), .heic)
            }.value
            let (pane, _, window) = Policy.pane()
            defer { window.close() }
            pane.terminalView.feed(text: Policy.iTermPicture(picture.prefix(picture.count / 3 * 2)))
            #expect(pane.terminalView.getTerminal().getCursorLocation().y > 30)
            let shown = try Policy.drawn(pane.terminalView)
            #expect(shown.colorAt(x: 20, y: 20)?.alphaComponent == 0)
        }

        /// AppKit decodes all of a gain map, however small its photo is. A map of more pixels than
        /// a picture may have is not used, and the photo is shown without it.
        @available(macOS 15, *)
        @Test func aHugeGainMapIsNotDecoded() async throws {
            let photo = try await Task.detached { try Policy.photoWithGainMap(of: 14_500) }.value
            #expect(photo.count < 4_000_000)
            let (pane, _, window) = Policy.pane()
            defer { window.close() }
            pane.terminalView.feed(text: Policy.iTermPicture(photo))
            let shown = try Policy.cornerColor(of: pane.terminalView)
            #expect(shown[0] > 0.98, "\(shown) with the gain map")
        }

        /// Core Graphics keeps rows of an enlarged picture for the next line, so lines that are
        /// drawn side by side would look different from one time to the next.
        @Test func anEnlargedPictureLooksTheSameEachTime() throws {
            let png = try Policy.encoded(Policy.noise(64, 48), .png)
            let looks = try (0..<10).map { _ in try Policy.look(of: png) }
            #expect(Set(looks).count == 1)
        }

        /// What is made for a picture is released before the next one comes, also when a program
        /// places one again and again in one chunk of output: first raw pixels, then a PNG.
        /// SwiftTerm 1.20.0 kept it until the end of the chunk, and 1.21.0 still does for raw
        /// pixels. The test has a process of its own, because the peak of the memory is a
        /// process's.
        @Test func manyPlacementsInOneChunkDoNotFillTheMemory() async {
            await #expect(processExitsWith: .success) {
                try await MainActor.run {
                    let (pane, _, window) = Policy.pane()
                    defer { window.close() }
                    let pixels = Data(count: 2_000 * 1_500 * 4).base64EncodedString()
                    pane.terminalView.feed(
                        text: "\u{1B}_Ga=t,i=8,q=2,f=32,s=2000,v=1500;\(pixels)\u{1B}\\")
                    pane.terminalView.feed(
                        text: String(
                            repeating: "\u{1B}_Ga=p,i=8,q=2,c=2,r=1\u{1B}\\", count: 100))
                    let png = try Policy.png(3_000, 2_000)
                    pane.terminalView.feed(text: Policy.kittyPicture(png, ",q=2"))
                    pane.terminalView.feed(
                        text: String(repeating: "\u{1B}_Ga=p,i=7,q=2\u{1B}\\", count: 30))
                    // The lines that the pane keeps take about 490 MB of it on a Retina display.
                    #expect(try Self.memory().most < 900_000_000)
                }
            }
        }

        /// The decoded pixels of such a picture take 96 MB. malloc would keep this memory long
        /// after a reset has removed the picture, so a context holds them, which gives it back.
        /// ImageIO lets go of its own copy within a second.
        @Test func aLargePictureLeavesNoMemoryBehind() async {
            await #expect(processExitsWith: .success) {
                try await MainActor.run {
                    let limit = try Self.memory().now + 140_000_000
                    let (pane, _, window) = Policy.pane()
                    defer { window.close() }
                    var pictures = [
                        try Policy.encoded(Policy.gradient(6_000, 4_000), .png),
                        try Policy.picture(
                            .jpeg, 6_000, 4_000, space: CGColorSpace.genericCMYK,
                            [1, 0.5, 0, 0, 1]),
                    ]
                    if #available(macOS 15, *) {
                        pictures.append(try Policy.photoWithGainMap(6_000, 4_000))
                    }
                    for picture in pictures.map({ Policy.iTermPicture($0) }) {
                        autoreleasepool { pane.terminalView.feed(text: picture) }
                        #expect(pane.terminalView.getTerminal().getCursorLocation().y > 0)
                        autoreleasepool { pane.terminalView.feed(text: "\u{1B}c") }
                        let deadline = ContinuousClock.now + .seconds(20)
                        while try Self.memory().now > limit, ContinuousClock.now < deadline {
                            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                        }
                        let left = try Self.memory().now
                        #expect(left < limit, "\(left) bytes, and at most \(limit) are expected")
                    }
                }
            }
        }

        /// The bytes that the process holds of the memory, now and at most since its start.
        nonisolated static func memory() throws -> (now: UInt64, most: UInt64) {
            var usage = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            try #require(status == 0)
            return (usage.ri_phys_footprint, usage.ri_lifetime_max_phys_footprint)
        }

        /// ImageIO reads only as much of a photo as a small display of it needs. SwiftTerm 1.21.0
        /// decodes all of it first.
        @Test func aLargePhotoShownSmallIsNotDecodedInFull() async throws {
            let photo = try await Self.photo(8_000, 6_000)
            let shown = try Self.shown(Policy.iTermPicture(photo, ";height=4"))
            #expect(shown.rows == 4)
            let decoded = try Self.decoded(photo)
            #expect(shown.time < decoded * 0.7, "\(shown.time), and \(decoded) to decode it")
        }

        /// ImageIO keeps a decoded PNG or JPEG for the next line, but not the picture of an
        /// animated PNG, of a phone (HEIC), or of many a damaged file.
        enum File: CaseIterable {
            case png, jpeg, animation, heic

            func data(_ image: CGImage) throws -> Data {
                switch self {
                case .png: try Policy.encoded(image, .png)
                case .jpeg: try Policy.encoded(image, .jpeg)
                case .animation: try Policy.encoded(image, .png, count: 2)
                case .heic: try Policy.encoded(image, .heic)
                }
            }

            /// A virtual machine may not be able to write HEIC.
            static let writable = allCases.filter { (try? $0.data(Policy.noise(64, 64))) != nil }
        }

        /// A program could otherwise hang the app with a small file. This picture has 63 lines, or
        /// 125 where the main display is no Retina display.
        @Test(arguments: File.writable)
        func aPictureIsDecodedOnceForAllItsLines(_ file: File) async throws {
            let picture = try await Task.detached {
                try file.data(Policy.gradient(3_000, 2_000))
            }.value
            let shown = try Self.shown(Policy.iTermPicture(picture))
            #expect(shown.rows >= 63)
            let decoded = try Self.decoded(picture)
            #expect(shown.time < decoded * 25, "\(shown.time), and \(decoded) to decode it")
        }

        /// The same for 32 lines of Kitty's placeholders, whose files are PNG. A plain one, which
        /// ImageIO decodes once anyway, takes about as long as an animated one.
        @Test func anAnimatedPictureIsDecodedOnceForAllItsPlaceholders() async throws {
            let files = try await Task.detached {
                try [File.png, .animation].map { try $0.data(Policy.gradient(3_000, 2_000)) }
            }.value
            let cells = Policy.marks.map { row in
                Policy.marks.map { "\u{10EEEE}\(row)\($0)" }.joined() + "\r\n"
            }.joined()
            let shown = try files.map {
                try Self.shown(
                    Policy.kittyPicture($0, ",U=1,q=2,c=32,r=32") + "\u{1B}[38;5;7m" + cells,
                    andDrawn: true)
            }
            #expect(shown.allSatisfy { $0.rows == 32 })
            #expect(shown[1].time < shown[0].time * 1.5, "\(shown[1].time), not \(shown[0].time)")
        }

        /// SwiftTerm draws an empty bitmap into each line first. On a Retina display it has to be
        /// enlarged, which takes ten times as long as the line itself. Without such a display, this
        /// test cannot fail.
        @Test func aPictureIsCutIntoLinesInLittleTime() async throws {
            let photo = try await Task.detached {
                try Policy.picture(
                    .jpeg, 6_000, 4_000, space: CGColorSpace.genericGrayGamma2_2, [0.6, 1])
            }.value
            let shown = try Self.shown(Policy.iTermPicture(photo))
            #expect(shown.rows > 100)
            let decoded = try Self.decoded(photo)
            #expect(shown.time < decoded * 3.5, "\(shown.time), and \(decoded) to decode it")
        }

        /// Core Graphics scales on one core only. The photo of a camera with 60 megapixels is wider
        /// than the 4,096 points that a picture may have, and shrinking it on one core takes much
        /// longer than showing it as it is. So a shrunk picture's lines are scaled side by side:
        /// this one has two thirds of its pixels in each direction. In SwiftTerm's releases, no
        /// CPU time is spent on other threads.
        @Test func aPictureIsShrunkOnSeveralCores() throws {
            let png = try Policy.encoded(Policy.gradient(3_000, 2_000), .png)
            let width = Int(2_000 / (NSScreen.main?.backingScaleFactor ?? 1))
            let sequence = Array(Policy.iTermPicture(png, ";width=\(width)px").utf8)
            let (pane, _, window) = Policy.pane(height: 2_400)
            defer { window.close() }
            let before = Self.cpuTimes
            pane.terminalView.feed(byteArray: sequence[...])
            let after = Self.cpuTimes
            #expect(pane.terminalView.getTerminal().getCursorLocation().y > 40)
            let (all, own) = (after.process - before.process, after.thread - before.thread)
            #expect(own < all / 10 * 9, "\(own) of \(all) ns on the main thread")
        }

        /// The CPU time that the process and this thread have used, in nanoseconds.
        static var cpuTimes: (process: UInt64, thread: UInt64) {
            (
                clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID),
                clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            )
        }

        static func photo(_ width: Int, _ height: Int) async throws -> Data {
            try await Task.detached {
                try Policy.picture(
                    .jpeg, width, height, space: CGColorSpace.sRGB, [0.8, 0.5, 0.4, 1])
            }.value
        }

        /// The shortest of five times in which a new pane takes `sequence`, and the row of the
        /// cursor after it.
        static func shown(
            _ sequence: String, andDrawn isDrawn: Bool = false
        ) throws -> (time: Duration, rows: Int) {
            let bytes = Array(sequence.utf8)
            var (times, rows) = ([Duration](), 0)
            for _ in 0..<5 {
                let (pane, _, window) = Policy.pane(height: 2_400)
                defer { window.close() }
                times.append(
                    try ContinuousClock().measure {
                        pane.terminalView.feed(byteArray: bytes[...])
                        if isDrawn { _ = try Policy.drawn(pane.terminalView) }
                    })
                rows = pane.terminalView.getTerminal().getCursorLocation().y
            }
            return (try #require(times.min()), rows)
        }

        /// The shortest of five times in which ImageIO decodes all of `picture`.
        static func decoded(_ picture: Data) throws -> Duration {
            let times = try (0..<5).map { _ in
                try ContinuousClock().measure {
                    let source = try #require(CGImageSourceCreateWithData(picture as CFData, nil))
                    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
                    let context = try #require(
                        CGContext(
                            data: nil, width: image.width, height: image.height,
                            bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(
                        image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                }
            }
            return try #require(times.min())
        }
    }
}
