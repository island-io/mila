import XCTest
import AppKit
@testable import Mila

final class ThemeTests: XCTestCase {
    /// System controls read the `AccentColor` asset and Mila's own views read
    /// `Theme.fill`; nothing else ties the two together.
    func test_accentColorAsset_matchesThemeFill() throws {
        let asset = try XCTUnwrap(NSColor(named: "AccentColor"))
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                XCTAssertEqual(rgb(asset), rgb(Theme.fillNSColor), "\(name.rawValue)")
            }
        }
    }

    private func rgb(_ color: NSColor) -> [Int] {
        guard let c = color.usingColorSpace(.sRGB) else { return [] }
        return [c.redComponent, c.greenComponent, c.blueComponent].map { Int(($0 * 255).rounded()) }
    }
}
