import CoreGraphics

enum ListColor {
    static func rgb(_ color: CGColor) -> Int? {
        // EventKit returns the palette's sRGB bytes tagged as DeviceRGB on macOS.
        let rgb: CGColor?
        if color.colorSpace == CGColorSpaceCreateDeviceRGB() {
            rgb = color
        } else {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            rgb = color.converted(to: space, intent: .defaultIntent, options: nil)
        }
        guard let components = rgb?.components, components.count == 4,
            components.allSatisfy({ $0.isFinite }) else { return nil }
        return components.prefix(3).reduce(0) { result, channel in
            (result << 8) | Int((min(1, max(0, channel)) * 255).rounded())
        }
    }

    // macOS 26.6.2 RemindersUICore list-color-* assets, in light, dark and both high-contrast variants.
    // These differ from system colors, including high-contrast blue (0, 4, 221) and both standard greens.
    static func name(for rgb: Int) -> String? {
        switch rgb {
        case 0x007AFF, 0x0A84FF, 0x0004DD, 0x409CFF: "blue"
        case 0x9D8563, 0xC9A675, 0x725C3C, 0xD3B285: "brown"
        case 0x5B6770, 0x727E87, 0x3E4D58, 0x828C94: "gray"
        case 0x19C759, 0x30D15B, 0x248A3D, 0x30DB5B: "green"
        case 0x5856D6, 0x5E5CE6, 0x3634A3, 0x7D7AFF: "indigo"
        case 0x51AAF2, 0x78C3FF, 0x0A7CD7, 0x8ACBFF: "light-blue"
        case 0xFF9500, 0xFF9F0A, 0xC93400, 0xFFB340: "orange"
        case 0xEA426A, 0xFF4F79, 0xAC2A49, 0xFF6B8E: "pink"
        case 0xC077DB, 0xD57FF5, 0xA039C6, 0xDB96F5: "purple"
        case 0xFF3B30, 0xFF453A, 0xD70015, 0xFF6961: "red"
        case 0xD9A69F, 0xEBB5AE, 0xB16B61, 0xEBC1BB: "rose"
        case 0xFFCC00, 0xFFD60A, 0xA05A00, 0xFFD426: "yellow"
        default: nil
        }
    }
}
