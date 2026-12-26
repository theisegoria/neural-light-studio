import CompanionFormat
import Foundation
import ImageIO
import simd
import UniformTypeIdentifiers

/// Compares a Light Reference photo with a render of the bake from the same camera.
///
/// Exploratory: the bake models one diffuse bounce with a non-physical falloff in
/// relative units, so a photo disagrees with it even when the bake is right. The
/// numbers describe how far the model is from the room. They are not a pass mark.
public struct PhotoComparison: Codable, Sendable {
    public struct Layer: Codable, Sendable {
        public let id, name: String
        /// False when the capture says none of this layer's lamps were lit.
        public let lit: Bool
        /// The fitted multiplier, or nil when the layer is unlit or too faint in this view to fit.
        public let scale: Double?
    }
    public let status: String
    public internal(set) var notice: String
    public let captureId, shot: String
    public let width, height: Int
    /// Pixels that passed every mask and entered the fit.
    public let pixels: Int
    public let maskedClipped, maskedBlack, maskedGlossy, maskedOutsideScene: Int
    public let layers: [Layer]
    public let medianAbsLog2Error: Double
    public let medianAbsLog2ErrorRGB: [Double]
    public let shareWithinOneStop: Double
    public let direct: Bool
    public let indirectSource: String
    public internal(set) var warnings: [String]
    /// Only a matched synthetic fixture can report recovery of known gains.
    /// Real room comparisons always remain exploratory.
    public internal(set) var calibration: SyntheticCheck?

    public struct SyntheticCheck: Codable, Sendable {
        /// All layer IDs, with zero for a lamp that was switched off.
        public let expectedScales: [String: Double]
        /// One error per active lamp. Dividing by an off lamp is undefined.
        public let relativeScaleErrors: [String: Double]
        public let maximumRelativeScaleError: Double
        public let relativeScaleLimit: Double
        public let medianStopLimit: Double
        public let passed: Bool
    }

    static let noticeText = "Exploratory. One diffuse bounce, a non-physical falloff and relative units: this measures the model against a room, and sets no pass mark."
}

public enum PhotoCompare {
    public struct Result: Sendable {
        public let report: PhotoComparison
        /// Signed log2(photo ÷ fitted render) of luminance in all three channels. Masked pixels are flagged empty.
        public let error: RadianceImage
        /// The render with the fitted scales.
        public let fitted: RadianceImage
    }

    static func luminance(_ rgb: V3) -> Float { simd_dot(rgb,V3(0.2126,0.7152,0.0722)) }

    /// Each column describes one lamp's share across the retained RGB samples.
    /// Normalize its length so a faint but distinct lamp remains measurable.
    private static func independentResponses(_ gram: [[Double]]) -> Bool {
        let lengths = gram.indices.map { gram[$0][$0].squareRoot() }
        guard lengths.allSatisfy({ $0.isFinite && $0 > 0 }) else { return false }
        // Factor the normalized Gram matrix G = L Lᵀ once. Each diagonal
        // pivot alone sees only the layers preceding it in the input.
        var lower = gram
        for i in gram.indices {
            for j in 0...i {
                var value = i == j ? 1.0 : gram[i][j] / (lengths[i] * lengths[j])
                for k in 0..<j { value -= lower[i][k] * lower[j][k] }
                if i == j {
                    guard value > 0 else { return false }
                    lower[i][j] = value.squareRoot()
                } else {
                    lower[i][j] = value / lower[j][j]
                }
            }
        }
        // Project each lamp against *all* others. Its squared residual is
        // 1 / (G⁻¹)ᵢᵢ, where (G⁻¹)ᵢᵢ = ‖L⁻¹ eᵢ‖² by forward substitution.
        var column = [Double](repeating:0,count:gram.count)
        for lamp in gram.indices {
            var squaredLength = 0.0
            for i in lamp..<gram.count {
                var value = i == lamp ? 1.0 : 0.0
                for j in lamp..<i { value -= lower[i][j] * column[j] }
                column[i] = value / lower[i][i]
                squaredLength += column[i] * column[i]
            }
            guard 1 / squaredLength > 1e-8 else { return false }
        }
        return true
    }

    /// One positive scale per layer, by least squares on log(photo) − log(Σ scale × layer)
    /// over every channel of every sample. Gauss–Newton on the logarithms of the
    /// scales, with damping. A masked photo can select pixels from the original
    /// render planes without gathering another image for every light.
    static func fitScales(photo: [V3], layers: [[V3]], pixels: [Int]? = nil) throws -> [Double] {
        let count = layers.count
        guard let planeSize = layers.first?.count, !photo.isEmpty,
              (pixels?.count ?? planeSize) == photo.count, layers.allSatisfy({ $0.count == planeSize }) else {
            throw StudioError("Nothing to fit: no matte pixels are lit in both the photo and the render.")
        }
        // Retain only the log target and its address. Materializing a Double
        // vector for every RGB channel can exceed 3 GB at 4 MP and 32 lamps.
        try Task.checkCancellation()
        var samples = [(target: Double, component: Int)]()
        var ratios = [Double]()
        samples.reserveCapacity(3 * photo.count)
        ratios.reserveCapacity(3 * photo.count)
        for i in photo.indices {
            if i & 2047 == 0 { try Task.checkCancellation() }
            let pixel = pixels?[i] ?? i
            guard (0..<planeSize).contains(pixel) else { throw StudioError("The mask refers to a missing render pixel.") }
            for c in 0..<3 where photo[i][c] > 0 {
                var sum = 0.0
                for k in 0..<count { sum += Double(max(0,layers[k][pixel][c])) }
                guard sum > 0 else { continue }
                let target = log(Double(photo[i][c]))
                samples.append((target,3*pixel+c))
                ratios.append(target-log(sum))
            }
        }
        guard samples.count >= count else { throw StudioError("Too few lit pixels to fit \(count) layer scales.") }
        func cost(_ theta: [Double]) throws -> Double {
            let scale = theta.map(exp)
            var sum = 0.0
            for i in samples.indices {
                if i & 4095 == 0 { try Task.checkCancellation() }
                let s = samples[i], pixel = s.component/3, c = s.component%3
                var model = 0.0
                for k in 0..<count { model += scale[k]*Double(max(0,layers[k][pixel][c])) }
                let r = s.target-log(model)
                sum += r*r
            }
            return sum
        }
        // Start every layer at the one scale that matches the median ratio.
        try Task.checkCancellation()
        ratios.sort()
        var theta = [Double](repeating:ratios[ratios.count/2],count:count)
        ratios = []
        var current = try cost(theta), damping = 1e-3
        var share = [Double](repeating:0,count:count)
        for iteration in 0..<200 {
            try Task.checkCancellation()
            var lower = [Double](repeating:0,count:count*count)
            var gradient = [Double](repeating:0,count:count)
            let scale = theta.map(exp)
            for i in samples.indices {
                if i & 4095 == 0 { try Task.checkCancellation() }
                let s = samples[i], pixel = s.component/3, c = s.component%3
                var model = 0.0
                for k in 0..<count {
                    share[k] = scale[k]*Double(max(0,layers[k][pixel][c]))
                    model += share[k]
                }
                let r = s.target-log(model)
                // d log(model) / d theta_k is layer k's share of the model.
                for a in 0..<count {
                    share[a] /= model
                    gradient[a] += share[a]*r
                    for b in 0...a { lower[a*count+b] += share[a]*share[b] }
                }
            }
            // The normal matrix is symmetric. Mirror once per iteration,
            // preserving the accumulation order for every entry.
            var normal = [[Double]](repeating:[Double](repeating:0,count:count),count:count)
            for a in 0..<count {
                for b in 0...a {
                    normal[a][b] = lower[a*count+b]
                    normal[b][a] = lower[a*count+b]
                }
            }
            // At the common starting gain these shares depend only on the
            // selected render samples. Damping would hide dependent columns
            // and return arbitrary gains, even with a perfect image match.
            if iteration == 0 && count > 1 && !independentResponses(normal) {
                throw StudioError(String(localized: "These pixels cannot distinguish the light layers. Include more matte surfaces, choose another shot or merge lights that illuminate the same areas."))
            }
            var improved = false
            for _ in 0..<12 {
                var matrix = normal
                for k in 0..<count { matrix[k][k] += damping*max(matrix[k][k],1e-12) }
                guard let step = solve(matrix,gradient) else { damping *= 10; continue }
                let next = zip(theta,step).map { $0+max(-3,min(3,$1)) }
                let value = try cost(next)
                if value <= current {
                    let gain = current-value
                    theta = next; current = value; damping = max(1e-9,damping/3); improved = true
                    if gain <= 1e-14*max(1,current) { return theta.map(exp) }
                    break
                }
                damping *= 10
            }
            if !improved { break }
        }
        return theta.map(exp)
    }

    /// Gaussian elimination with partial pivoting. Nil when the system is singular.
    static func solve(_ matrix: [[Double]], _ right: [Double]) -> [Double]? {
        var a = matrix, b = right
        let n = b.count
        for column in 0..<n {
            guard let pivot = (column..<n).max(by: { abs(a[$0][column]) < abs(a[$1][column]) }),
                  abs(a[pivot][column]) > 1e-300 else { return nil }
            a.swapAt(column,pivot); b.swapAt(column,pivot)
            for row in (column+1)..<n {
                let factor = a[row][column]/a[column][column]
                if factor == 0 { continue }
                for k in column..<n { a[row][k] -= factor*a[column][k] }
                b[row] -= factor*b[column]
            }
        }
        var x = [Double](repeating:0,count:n)
        for row in stride(from:n-1,through:0,by:-1) {
            var sum = b[row]
            for k in (row+1)..<n { sum -= a[row][k]*x[k] }
            x[row] = sum/a[row][row]
            guard x[row].isFinite else { return nil }
        }
        return x
    }

    /// Which layers the capture says were lit: a layer counts when the list names
    /// its title or any of its lights. With no list, or no match, every layer is fitted.
    static func litLayers(_ project: Project, layers: Int, lampsOn: [String]?) -> (lit: [Bool], warnings: [String]) {
        guard let lampsOn else { return ([Bool](repeating:true,count:layers),[]) }
        let names = Set(lampsOn)
        var warnings = [String]()
        let lit = (0..<layers).map { index -> Bool in
            let members = project.lightIndices(inLayer:index).compactMap { project.lights?[$0].name }
            let on = members.filter(names.contains).count
            if on > 0 && on < members.count {
                warnings.append("Layer \(Project.layerID(index)) mixes lit and unlit lamps. It was fitted as lit. Split the layer for a cleaner fit.")
            }
            return on > 0 || names.contains(project.layerTitle(index))
        }
        if !lit.contains(true) {
            return ([Bool](repeating:true,count:layers),
                    ["None of the capture's lamp names match a layer or light in the project. Every layer was fitted."])
        }
        return (lit,warnings)
    }

    /// `photo` and `render` are the same size. `matte` has one entry per pixel:
    /// true keeps the pixel, false marks it glossy.
    public static func compare(project: Project, photo: RadianceImage, render: ViewRender, lampsOn: [String]?,
                               matte: [Bool]? = nil, captureId: String, shot: String, direct: Bool,
                               indirectSource: String, warnings initial: [String] = []) throws -> Result {
        guard photo.width == render.width, photo.height == render.height,
              matte == nil || matte?.count == photo.width*photo.height else {
            throw StudioError("The photo, the render and the mask need the same size.")
        }
        var (lit,warnings) = litLayers(project,layers:render.layers,lampsOn:lampsOn)
        warnings = initial+warnings
        var clipped = 0, black = 0, glossy = 0, outside = 0
        var kept = [Int]()
        for i in 0..<(photo.width*photo.height) {
            if i & 8191 == 0 { try Task.checkCancellation() }
            let flag = photo.pixels[i*4+3]
            if flag == RadianceImage.Flag.clipped { clipped += 1; continue }
            if flag == RadianceImage.Flag.black { black += 1; continue }
            if flag != RadianceImage.Flag.valid || !render.hit[i] { outside += 1; continue }
            if let matte, !matte[i] { glossy += 1; continue }
            let rgb = V3(photo.pixels[i*4],photo.pixels[i*4+1],photo.pixels[i*4+2])
            guard luminance(rgb) > 0, rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { black += 1; continue }
            kept.append(i)
        }
        // A layer that gives under a millionth of the light here cannot be fitted.
        let active = (0..<render.layers).filter { lit[$0] }
        var energy = try active.map { k in
            try Task.checkCancellation()
            return kept.reduce(0.0) { $0+Double(luminance(render.radiance[k][$1])) }
        }
        let total = energy.reduce(0,+)
        guard total > 0 else { throw StudioError("The render is dark at every matte pixel of this shot.") }
        energy = energy.map { $0/total }
        let fitted = active.indices.filter { energy[$0] > 1e-6 }.map { active[$0] }
        for k in active where !fitted.contains(k) {
            warnings.append("Layer \(Project.layerID(k)) is too faint in this view to fit.")
        }
        kept = kept.filter { i in fitted.contains { luminance(render.radiance[$0][i]) > 0 } }
        let photoSamples = kept.map { V3(photo.pixels[$0*4],photo.pixels[$0*4+1],photo.pixels[$0*4+2]) }
        let scales = try fitScales(photo:photoSamples,layers:fitted.map { render.radiance[$0] },pixels:kept)

        var gains = [Float](repeating:0,count:render.layers)
        for (j,k) in fitted.enumerated() { gains[k] = Float(scales[j]) }
        let model = try render.image(gains:gains)
        var error = try RadianceImage(width:photo.width,height:photo.height)
        for i in 0..<(photo.width*photo.height) { error.pixels[i*4+3] = RadianceImage.Flag.empty }
        var absolute = [Double](), perChannel = [[Double]](repeating:[],count:3), within = 0
        for (j,i) in kept.enumerated() {
            if j & 8191 == 0 { try Task.checkCancellation() }
            let rendered = V3(model.pixels[i*4],model.pixels[i*4+1],model.pixels[i*4+2])
            let y = luminance(rendered)
            guard y > 0 else { continue }
            let stops = Double(log2(luminance(photoSamples[j])/y))
            error.set(i % photo.width,i/photo.width,V3(repeating:Float(stops)))
            absolute.append(abs(stops))
            if abs(stops) <= 1 { within += 1 }
            for c in 0..<3 where photoSamples[j][c] > 0 && rendered[c] > 0 {
                perChannel[c].append(abs(Double(log2(photoSamples[j][c]/rendered[c]))))
            }
        }
        guard !absolute.isEmpty else { throw StudioError("No pixel is lit in both the photo and the fitted render.") }
        func median(_ values: [Double]) -> Double { values.isEmpty ? 0 : StudioBench.median(values) }
        let report = PhotoComparison(
            status:"exploratory",notice:PhotoComparison.noticeText,captureId:captureId,shot:shot,
            width:photo.width,height:photo.height,pixels:absolute.count,maskedClipped:clipped,maskedBlack:black,
            maskedGlossy:glossy,maskedOutsideScene:outside,
            layers:(0..<render.layers).map { k in
                PhotoComparison.Layer(id:Project.layerID(k),name:project.layerTitle(k),lit:lit[k],
                                      scale:fitted.firstIndex(of:k).map { scales[$0] })
            },
            medianAbsLog2Error:median(absolute),medianAbsLog2ErrorRGB:perChannel.map(median),
            shareWithinOneStop:Double(within)/Double(absolute.count),direct:direct,indirectSource:indirectSource,
            warnings:warnings)
        return Result(report:report,error:error,fitted:model)
    }

    /// Sample a PNG mask at source pixel centres. Mid-grey or brighter is matte.
    static func matteMask(_ url: URL, width: Int, height: Int) throws -> [Bool] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let image = CGImageSourceCreateImageAtIndex(source,0,nil), image.width > 0, image.height > 0 else {
            throw StudioError("The mask is not a readable image.")
        }
        var bytes = [UInt8](repeating:0,count:image.width*image.height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data:buffer.baseAddress,width:image.width,height:image.height,bitsPerComponent:8,
                                          bytesPerRow:image.width,space:CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo:CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
            return true
        }
        guard drawn else { throw StudioError("The mask could not be decoded.") }
        return (0..<(width*height)).map { i in
            let x = (2 * (i % width) + 1) * image.width / (2 * width)
            let y = (2 * (i / width) + 1) * image.height / (2 * height)
            return bytes[y*image.width+x] >= 128
        }
    }

    /// The error image as a PNG: blue where the photo is darker than the render, red where it is
    /// brighter, white at no error, full colour at two stops. Masked pixels are grey.
    static func errorPNG(_ error: RadianceImage) throws -> Data {
        var bytes = [UInt8](repeating:255,count:error.width*error.height*4)
        for i in 0..<(error.width*error.height) {
            var rgb = V3(repeating:0.35)
            if error.pixels[i*4+3] == RadianceImage.Flag.valid {
                let t = max(-1,min(1,error.pixels[i*4]/2))
                rgb = t >= 0 ? V3(1,1-t,1-t) : V3(1+t,1+t,1)
            }
            for c in 0..<3 { bytes[i*4+c] = UInt8((rgb[c]*255).rounded()) }
        }
        let data = NSMutableData()
        guard let provider = CGDataProvider(data:Data(bytes) as CFData), let space = CGColorSpace(name:CGColorSpace.sRGB),
              let image = CGImage(width:error.width,height:error.height,bitsPerComponent:8,bitsPerPixel:32,
                                  bytesPerRow:error.width*4,space:space,
                                  bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),provider:provider,
                                  decode:nil,shouldInterpolate:false,intent:.defaultIntent),
              let destination = CGImageDestinationCreateWithData(data,UTType.png.identifier as CFString,1,nil) else {
            throw StudioError("The error image could not be encoded.")
        }
        CGImageDestinationAddImage(destination,image,nil)
        guard CGImageDestinationFinalize(destination) else { throw StudioError("The error image could not be written.") }
        return data as Data
    }
}
