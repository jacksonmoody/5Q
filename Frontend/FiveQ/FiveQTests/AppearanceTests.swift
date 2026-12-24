import FiveQDesign
import SwiftUI
import XCTest

nonisolated final class AppearanceTests: XCTestCase {
    func testTextContrastInBothAppearances() {
        for appearance in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = appearance
            func luminance(_ color: Color) -> Float {
                let rgb = color.resolve(in: environment)
                return 0.2126 * rgb.linearRed + 0.7152 * rgb.linearGreen + 0.0722 * rgb.linearBlue
            }
            func check(_ text: Color, on background: Color) {
                let a = luminance(text)
                let b = luminance(background)
                let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(appearance) \(text) on \(background)")
            }
            for surface in [FiveQColor.canvas, FiveQColor.surface, FiveQColor.wash] {
                for text in [FiveQColor.ink, FiveQColor.secondary, FiveQColor.action,
                             FiveQColor.actionPressed, FiveQColor.success, FiveQColor.danger] {
                    check(text, on: surface)
                }
            }
            check(FiveQColor.onAction, on: FiveQColor.action)
        }
    }
}
