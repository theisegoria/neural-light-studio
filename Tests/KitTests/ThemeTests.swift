import Foundation
import Testing
import StudioKit

@Test func foregroundContrast() {
    func luminance(_ rgb: UInt32) -> Double {
        func channel(_ shift: Int) -> Double {
            let v = Double((rgb >> shift) & 255) / 255
            return v <= 0.04045 ? v/12.92 : pow((v+0.055)/1.055,2.4)
        }
        return 0.2126*channel(16) + 0.7152*channel(8) + 0.0722*channel(0)
    }
    let dark = luminance(StudioPalette.dark)
    let ink = luminance(0x1D1D22)
    #expect(1.05/(dark+0.05) >= 4.5)
    #expect((luminance(StudioPalette.light)+0.05)/(ink+0.05) >= 4.5)
    let button = StudioPalette.lightOnDark ? 1.05/(dark+0.05) : (luminance(Studio.accent)+0.05)/(ink+0.05)
    #expect(button >= 4.5)
}
