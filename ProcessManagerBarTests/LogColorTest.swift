import AppKit
import XCTest
@testable import ProcessManagerBar

class LogColorTest: XCTestCase {
    func testContrast() throws {
        let colors: [(name: String, color: NSColor)] = [
            ("info", JsonLogFormatter.LogLevel.info.color),
            ("warn", JsonLogFormatter.LogLevel.warn.color),
            ("error", JsonLogFormatter.LogLevel.error.color),
            ("fatal", JsonLogFormatter.LogLevel.fatal.color),
            ("panic", JsonLogFormatter.LogLevel.panic.color),
            ("key", .logKey),
            ("stack trace header", .stackTraceHeader),
            ("stack trace frame", .stackTraceFrame),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
                for (name, color) in colors {
                    XCTAssertGreaterThanOrEqual(contrast(color, .textBackgroundColor), 4.5, "\(name) in \(appearance.rawValue)")
                }
            }
        }
    }

    private func contrast(_ color: NSColor, _ background: NSColor) -> Double {
        let (x, y) = (luminance(color, on: background), luminance(background, on: background))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func luminance(_ color: NSColor, on background: NSColor) -> Double {
        let (c, b) = (color.usingColorSpace(.sRGB)!, background.usingColorSpace(.sRGB)!)
        func linear(_ component: KeyPath<NSColor, CGFloat>) -> Double {
            let v = c[keyPath: component] * c.alphaComponent + b[keyPath: component] * (1 - c.alphaComponent)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(\.redComponent) + 0.7152 * linear(\.greenComponent) + 0.0722 * linear(\.blueComponent)
    }
}
