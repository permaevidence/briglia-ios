import BrigliaLink
import CoreGraphics
import XCTest

/// The scanner's reader (`CodeImage`) on pictures of the computer's
/// pairing code. The simulator has no camera, so the pictures are made
/// here: from what the CLI's **own** QR encoder draws for a terminal
/// (`CLIQRFixtures`, made by `tools/make-qr-fixtures.sh` from the CLI's
/// `QRCode.swift`), turned back into dark and light squares. The camera's
/// frames go through the same reader.
///
/// `CodeImage` asks two readers of the system in turn. Vision's barcode
/// request does not run in the iPhone simulator, so here the pictures are
/// read by Core Image's detector; the same pictures through each reader
/// alone, Vision included, are checked on the Mac by
/// `tools/qr-check-host.sh`. This test says which reader read how many.
///
/// What this does not show: the camera, its focus, a screen's glare, a
/// code seen at an angle. Those need a device.
final class CodeImageTests: XCTestCase {
    /// The modules of a code the CLI printed: true for a dark one. Light
    /// modules are blocks; each character is two rows of modules.
    static func modules(fromTerminal lines: [String]) -> [[Bool]] {
        var rows: [[Bool]] = []
        for line in lines {
            var upper: [Bool] = []
            var lower: [Bool] = []
            for character in line {
                switch character {
                case "\u{2588}": upper.append(false); lower.append(false)
                case "\u{2580}": upper.append(false); lower.append(true)
                case "\u{2584}": upper.append(true); lower.append(false)
                default: upper.append(true); lower.append(true)
                }
            }
            rows.append(upper)
            rows.append(lower)
        }
        // The side is odd: the last line's lower half is beyond the code.
        if let width = rows.first?.count, rows.count > width { rows.removeLast(rows.count - width) }
        return rows
    }

    /// A picture of the modules: dark squares on white, `scale` points a
    /// module, with a margin, as a screen shows it.
    static func picture(_ modules: [[Bool]], scale: Int, margin: Int = 24) -> CGImage? {
        let side = modules.count * scale + 2 * margin
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.setFillColor(gray: 0, alpha: 1)
        for (row, line) in modules.enumerated() {
            for (column, dark) in line.enumerated() where dark {
                // Core Graphics counts rows from the bottom.
                context.fill(CGRect(x: margin + column * scale, y: side - margin - (row + 1) * scale, width: scale, height: scale))
            }
        }
        return context.makeImage()
    }

    func testCodesTheComputersEncoderDrawsAreReadFromTheirPictures() throws {
        XCTAssertGreaterThanOrEqual(CLIQRFixtures.all.count, 5)
        XCTAssertTrue(CLIQRFixtures.all.contains { $0.text.utf8.count == PairingOffer.maximumPayloadBytes }, "the longest code is not among the fixtures")
        var pictures = 0
        var read: [CodeImage.Reader: Int] = [:]
        for fixture in CLIQRFixtures.all {
            let modules = Self.modules(fromTerminal: fixture.terminal)
            XCTAssertFalse(modules.isEmpty, fixture.name)
            XCTAssertEqual(modules.count, modules.first?.count, "\(fixture.name): the code is not square")
            if fixture.version > 0 { XCTAssertEqual(modules.count, 17 + 4 * fixture.version + 8, fixture.name) }
            for scale in [4, 9] {
                let picture = try XCTUnwrap(Self.picture(modules, scale: scale))
                XCTAssertEqual(CodeImage.codes(in: picture), [fixture.text], "\(fixture.name), \(scale) points a module")
                pictures += 1
                // Each reader alone: one that reads at all reads the code
                // and nothing else.
                for reader in CodeImage.Reader.allCases {
                    guard let found = try? CodeImage.codes(in: picture, with: reader), !found.isEmpty else { continue }
                    XCTAssertEqual(found, [fixture.text], "\(fixture.name), \(scale) points a module, \(reader)")
                    read[reader, default: 0] += 1
                }
            }
            if fixture.real {
                // What the picture says is a pairing code, read strictly.
                let offer = try PairingOffer(payload: fixture.text)
                XCTAssertEqual(try offer.payload(), fixture.text)
            }
        }
        print("CODEIMAGE pictures=\(pictures) vision=\(read[.vision] ?? 0) coreImage=\(read[.coreImage] ?? 0)")
        XCTAssertEqual(read[.coreImage], pictures, "Core Image's detector did not read every picture")
    }

    /// A picture with no code in it gives nothing; so does a code whose
    /// modules were damaged beyond what its error correction mends (the
    /// reader does not guess).
    func testPictureWithoutACodeGivesNothing() throws {
        let blank = try XCTUnwrap(Self.picture([[Bool]](repeating: [Bool](repeating: false, count: 40), count: 40), scale: 6))
        XCTAssertEqual(CodeImage.codes(in: blank), [])
        let fixture = try XCTUnwrap(CLIQRFixtures.all.first)
        var modules = Self.modules(fromTerminal: fixture.terminal)
        // The lower half of the code is painted over.
        for row in (modules.count / 2)..<modules.count { modules[row] = [Bool](repeating: true, count: modules[row].count) }
        let damaged = try XCTUnwrap(Self.picture(modules, scale: 6))
        XCTAssertFalse(CodeImage.codes(in: damaged).contains(fixture.text), "a code was read from a picture that does not hold it")
    }

    /// What is read from a picture is only a string: a QR code that is not
    /// a pairing code is refused by the same strict reading as a typed one.
    func testCodeThatIsNotAPairingCodeIsRefusedAfterItWasRead() throws {
        // (The fixtures' synthetic codes have the shape of a pairing code
        // and made-up bytes for its key: BrigliaLink says which it takes.)
        for fixture in CLIQRFixtures.all where !fixture.real {
            let picture = try XCTUnwrap(Self.picture(Self.modules(fromTerminal: fixture.terminal), scale: 6))
            let read = try XCTUnwrap(CodeImage.codes(in: picture).first, fixture.name)
            XCTAssertEqual(read, fixture.text)
            // Tampered with after reading: never a pairing code.
            XCTAssertThrowsError(try PairingOffer(payload: read + "&x=1"))
            XCTAssertThrowsError(try PairingOffer(payload: read.replacingOccurrences(of: "v=1", with: "v=9")))
        }
    }
}
