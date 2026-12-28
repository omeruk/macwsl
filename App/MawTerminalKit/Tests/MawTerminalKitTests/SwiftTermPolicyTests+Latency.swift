import AppKit
import ImageIO
import SwiftTerm
import Testing

@testable import MawTerminalKit

extension SwiftTermPolicyTests {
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
