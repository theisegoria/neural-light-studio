#if !LIGHT_HOSTED_TESTS
import CompanionFixtures
#endif
import CompanionFormat
import Foundation
import Testing

private func fixtureBrackets() throws -> [HDRMerge.Bracket] {
    try SyntheticLightReference.exposureTimes.indices.map {
        HDRMerge.Bracket(image: try SyntheticLightReference.bracket($0),
                         seconds: SyntheticLightReference.exposureTimes[$0], iso: 100)
    }
}

@Test func mergeRecoversTheKnownRadianceWithinOnePercent() throws {
    let merged = try HDRMerge.merge(fixtureBrackets())
    let known = try SyntheticLightReference.knownRadiance()
    var worst: Float = 0, valid = 0
    for y in 0..<merged.height {
        for x in 0..<merged.width {
            #expect(merged.flag(x, y) == known.flag(x, y), "flag at \(x),\(y)")
            guard known.flag(x, y) == RadianceImage.Flag.valid else { continue }
            valid += 1
            let truth = SyntheticLightReference.radiance(x, y), value = merged.rgb(x, y)
            for c in 0..<3 { worst = max(worst, abs(value[c] - truth[c]) / truth[c]) }
        }
    }
    #expect(valid > merged.width * merged.height / 2)
    #expect(worst < 0.01, "worst relative error \(worst)")
}

@Test func pixelsClippedInEveryBracketAreFlaggedNotInvented() throws {
    let merged = try HDRMerge.merge(fixtureBrackets())
    var clipped = 0, black = 0
    for y in 0..<merged.height {
        for x in 0..<merged.width {
            let shortest = (SyntheticLightReference.radiance(x, y) * Float(SyntheticLightReference.exposureTimes[0])).max()
            if shortest >= 1 {
                #expect(merged.flag(x, y) == RadianceImage.Flag.clipped && merged.rgb(x, y) == .zero)
                clipped += 1
            }
            if merged.flag(x, y) == RadianceImage.Flag.black {
                #expect(merged.rgb(x, y) == .zero)
                black += 1
            }
        }
    }
    #expect(clipped > 0 && black > 0)
}

@Test func mergeIsIndependentOfBracketOrderAndUsesISO() throws {
    let brackets = try fixtureBrackets()
    let forward = try HDRMerge.merge(brackets), backward = try HDRMerge.merge(brackets.reversed())
    for i in forward.pixels.indices {
        #expect(abs(forward.pixels[i] - backward.pixels[i]) <= 1e-4 * max(1, abs(forward.pixels[i])))
    }
    // The same sensor values at ISO 200 mean half the radiance.
    let doubled = try brackets.indices.map {
        HDRMerge.Bracket(image: try SyntheticLightReference.bracket($0),
                         seconds: SyntheticLightReference.exposureTimes[$0], iso: 200)
    }
    let half = try HDRMerge.merge(doubled)
    let x = 30, y = 20
    #expect(abs(half.rgb(x, y).x * 2 - forward.rgb(x, y).x) < 1e-3 * forward.rgb(x, y).x)
}

@Test func mergeRejectsMismatchedOrInvalidBrackets() throws {
    let small = HDRMerge.Bracket(image: try RadianceImage(width: 2, height: 2), exposure: 1)
    let large = HDRMerge.Bracket(image: try RadianceImage(width: 3, height: 2), exposure: 1)
    #expect(throws: CaptureError.self) { try HDRMerge.merge([small, large]) }
    #expect(throws: CaptureError.self) { try HDRMerge.merge([]) }
    #expect(throws: CaptureError.self) { try HDRMerge.merge([HDRMerge.Bracket(image: small.image, exposure: 0)]) }
    var bad = small
    bad.image.pixels[0] = .nan
    #expect(throws: CaptureError.self) { try HDRMerge.merge([bad]) }
}

@Test func aPixelBetweenBracketsKeepsItsLongestUnclippedValue() throws {
    // 0.01 in the short bracket is below black and the long bracket is clipped.
    var short = try RadianceImage(width: 1, height: 1), long = short
    short.set(0, 0, SIMD3(repeating: 0.01))
    long.set(0, 0, SIMD3(repeating: 1))
    let merged = try HDRMerge.merge([.init(image: short, exposure: 1), .init(image: long, exposure: 100)])
    #expect(merged.flag(0, 0) == RadianceImage.Flag.valid)
    #expect(abs(merged.rgb(0, 0).x - 0.01) < 1e-6)
}
