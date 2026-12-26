import CompanionFixtures
import CompanionFormat
import CoreGraphics
import Foundation
import ImageIO
import LightRuntime
import simd
import Testing
@testable import StudioKit

private func workFolder(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(name)-\(UUID().uuidString)",isDirectory:true)
    try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
    return url
}

/// Fewer rays than the default keep the CPU trace short. The view is still exact for the test's purpose.
private func quickProject() -> Project {
    var project = Project()
    project["rays"] = 8
    return project
}

/// Repeatable noise in −1…1.
private struct Noise {
    var state: UInt64 = 0x9E3779B97F4A7C15
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40)/Float(1 << 23)-1
    }
}

private func syntheticPhoto(_ view: ViewRender, scales: [Float], noise amount: Float) throws -> RadianceImage {
    var photo = try view.image(gains:scales)
    var noise = Noise()
    for i in 0..<(view.width*view.height) where view.hit[i] {
        for c in 0..<3 { photo.pixels[i*4+c] *= 1+amount*noise.next() }
    }
    return photo
}

@Test func theFixtureRoomIsTheStudioExampleRoom() throws {
    let imported = try GLTF.read(RoomGLTF.room(SyntheticLightReference.room()))
    let room = try BakeScene.room(1.2)
    #expect(imported.count == room.count)
    for face in room {
        let corners = [face.a,face.b,face.c]
        let match = imported.contains { other in
            [other.a,other.b,other.c].allSatisfy { p in corners.contains { simd_distance($0,p) < 1e-5 } }
                && simd_reduce_max(simd_abs(other.color-face.color)) < 1e-3
                && simd_dot(other.normal,face.normal) > 0.999
        }
        #expect(match,"no imported triangle for \(corners)")
    }
}

@Test func mirroredRoomReceiversMatchExplicitlyRewoundGeometry() throws {
    // A scanner's indexed room, mirrored about x = 1 by a parent placement.
    var surfaces = SyntheticLightReference.room()
    let data = try RoomGLTF.room(surfaces)
    var doc = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
    var nodes = try #require(doc["nodes"] as? [[String:Any]])
    doc["scenes"] = [["nodes":[nodes.count]]]
    let children = Array(nodes.indices)
    nodes.append(["scale":[-1,1,1],"translation":[2,0,0],"children":children])
    doc["nodes"] = nodes
    var placed = quickProject()
    placed.input = try JSONSerialization.data(withJSONObject:doc)
    let restored = try Project.read(placed.encoded())
    #expect(restored.input == placed.input)

    // Pre-transform positions and reverse triangle indices independently of the importer.
    for i in surfaces.indices {
        for v in surfaces[i].positions.indices {
            let x = surfaces[i].positions[v].x
            surfaces[i].positions[v].x = 2 - x
        }
        for k in stride(from:0,to:surfaces[i].indices.count,by:3) {
            surfaces[i].indices.swapAt(k+1,k+2)
        }
    }
    var baked = quickProject()
    baked.input = try RoomGLTF.room(surfaces)
    let reference = try Engine.cpuSamples(baked)
    let actual = try Engine.cpuSamples(restored)
    #expect(reference.count == 5880 * 12)
    #expect(stride(from:6,to:reference.count,by:12).contains { reference[$0] > 0 })
    #expect(actual.elementsEqual(reference))
}

@Test func mirroredInstancesRespectNestedTransformsAndSiblingOrder() throws {
    let face = RoomSurface(name:"panel",baseColor:[0.3,0.8,0.6],
                           positions:[[0,0,0],[1,0,0],[0,1,0]],indices:[0,1,2])
    let data = try RoomGLTF.room([face])
    var doc = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
    let nodes: [[String:Any]] = [
        ["mesh":0],
        // Swapping the XY axes reverses orientation despite both scale lengths being positive.
        ["matrix":[0,2,0,0, 3,0,0,0, 0,0,1,0, 0,0,0,1],"children":[2,3]],
        ["mesh":0], ["mesh":0,"scale":[-1,1,1]],
        // Tiny Z scales leave this XY panel intact even if their product rounds to zero.
        ["scale":[1,1,-1e-24],"children":[5]], ["mesh":0,"scale":[1,1,1e-24]],
        ["mesh":0,"scale":[1,1,-1]], ["mesh":0]
    ]
    doc["nodes"] = nodes
    doc["scenes"] = [["nodes":[0,1,4,6,7]]]
    let faces = try GLTF.read(JSONSerialization.data(withJSONObject:doc))
    #expect(faces.map(\.node) == [0,2,3,5,6,7])
    #expect(faces.map { $0.normal.z > 0 } == [true,true,true,false,false,true])
    #expect(faces.allSatisfy { $0.color == faces.first?.color })
}

@Test func aRenderedViewSeesTheRoomFromTheFixtureCamera() throws {
    let project = quickProject()
    let camera = SyntheticLightReference.camera()
    let view = try Engine.renderView(project,camera:camera,direct:true)
    #expect(view.width == 64 && view.height == 48 && view.layers == 2)
    // The camera stands outside the open side and looks in: the centre of the image is the back wall.
    let centre = 24*64+32
    #expect(view.hit[centre])
    #expect(view.hit.filter { $0 }.count > 1500)
    for k in 0..<2 { #expect(simd_reduce_min(view.radiance[k][centre]) > 0) }
    // Indirect only is darker everywhere, and never negative.
    let indirect = try Engine.renderView(project,camera:camera,direct:false)
    #expect(indirect.hit == view.hit)
    for i in view.hit.indices where view.hit[i] {
        for k in 0..<2 {
            #expect(simd_reduce_min(indirect.radiance[k][i]) >= 0)
            #expect(simd_reduce_min(view.radiance[k][i]-indirect.radiance[k][i]) >= -1e-6)
        }
    }
    // The left wall is the red one, so a pixel on it is redder than it is green.
    let left = 24*64+8
    #expect(view.hit[left] && view.radiance[0][left].x > 2*view.radiance[0][left].y)
    // A ray that leaves the scene is flagged empty in the image.
    let image = try view.image(gains:Engine.gains(project))
    let miss = try #require(view.hit.firstIndex(of:false))
    #expect(image.pixels[miss*4+3] == RadianceImage.Flag.empty)
    #expect(throws: StudioError.self) { try view.image(gains:[1]) }
}

/// Deterministic, spatially varying NLGT without training. Alternate signs at
/// the output so the comparison covers both clamped and bright channels.
private func cameraField(_ layers: Int, overflow: Bool = false) throws -> Field {
    var header = NLHeader()
    header.magic = 0x54474c4e
    header.version = layers > 8 ? 2 : 1
    header.side = 4
    header.layers = UInt32(layers)
    header.origin = (-0.25,0.125,0.5)
    header.extent = 2.25
    header.grid_bytes = UInt32(nl_grid_bytes(header.side))
    header.weight_count = nl_weights(header.layers)
    var bytes = withUnsafeBytes(of:header) { Data($0) }
    for i in 0..<Int(header.grid_bytes) { bytes.append(UInt8(truncatingIfNeeded:i*37+11)) }
    var noise = Noise()
    var weights = (0..<Int(header.weight_count)).map { _ in noise.next()*0.08 }
    for i in 0..<(3*layers) {
        weights[2336+33*i+32] = i.isMultiple(of:4) ? -0.5 : 0.15+Float(i)/128
    }
    if overflow { weights[weights.count-1] = 100 }
    weights.withUnsafeBytes { bytes.append(contentsOf:$0) }
    return try Field(bytes)
}

@Test func cameraLayerDecodingMatchesEveryIsolatedLamp() throws {
    for layers in [1,2,8,9,32] {
        let model = try cameraField(layers)
        var channels = [Float](repeating:.nan,count:3*layers)
        for (p,n) in [(V3(1,1,0),V3(0,0,1)), (V3(-1,2,4),V3(0,-1,0)),
                      (V3(0.2,1.3,0.8),simd_normalize(V3(-2,3,1)))] {
            model.decodeLayers(p,n,into:&channels)
            var expected = [Float]()
            for k in 0..<layers {
                var gains = [Float](repeating:0,count:layers)
                gains[k] = 1
                let isolated = model.decode(p,n,gains)
                expected.append(contentsOf:[isolated.x,isolated.y,isolated.z])
            }
            #expect(channels.map(\.bitPattern) == expected.map(\.bitPattern))
            #expect(channels.contains(0) && channels.contains { $0 > 0 })
        }
    }
    // Even a structurally valid field may overflow one channel. A zero gain
    // on that channel yields NaN in the existing decoder.
    let extreme = try cameraField(2,overflow:true)
    var channels = [Float](repeating:0,count:6)
    extreme.decodeLayers(.zero,V3(0,1,0),into:&channels)
    #expect(channels[2].isNaN && channels[5] == .infinity)
}

@Test func cameraFieldRendersEachLampAndKeepsEmptyPixels() throws {
    var project = quickProject()
    project["layers"] = 9
    let camera = SyntheticLightReference.camera().scaled(width:15,height:11)
    let model = try cameraField(9)
    let view = try Engine.renderView(project,camera:camera,direct:false,field:model.bytes)
    let miss = try #require(view.hit.firstIndex(of:false))
    #expect(view.radiance.allSatisfy { $0[miss] == .zero })
    // The centre ray travels straight down -Z to the white back wall.
    let centre = 5*15+7
    #expect(view.hit[centre])
    for k in 0..<9 {
        var solo = [Float](repeating:0,count:9)
        solo[k] = 1
        let expected = model.decode(V3(1,1,0),V3(0,0,1),solo)*0.78
        #expect(view.radiance[k][centre] == expected)
    }
    let row = LightRow(group:0,variant:1,groupName:"Door",baseName:"Closed",variantName:"Open",
                       mask:0,lower:[0,0,0],upper:[0,0,0],patch:Data())
    let states = try LightRow.pack(base:model,groups:1,rows:[row])
    let base = try Engine.renderView(project,camera:camera,direct:false,field:states)
    #expect(base.radiance == view.radiance)
    #expect(throws:StudioError.self) {
        try Engine.renderView(project,camera:camera,direct:false,field:model.bytes.dropLast())
    }
    #expect(throws:StudioError.self) {
        try Engine.renderView(quickProject(),camera:camera,direct:false,field:model.bytes)
    }
}

@Test func cameraValidatesTheFieldEvenWhenEveryRayMisses() throws {
    let project = quickProject()
    var camera = SyntheticLightReference.camera().scaled(width:8,height:6)
    // A half-turn about Y points the fixture camera out of the room.
    camera.pose[0] = -1
    camera.pose[10] = -1
    let field = try cameraField(2).bytes
    let mismatched = try cameraField(1).bytes
    let empty = try Engine.renderView(project,camera:camera,direct:false,field:field)
    #expect(!empty.hit.contains(true))
    let image = try empty.image(gains:[1,1])
    #expect((0..<(image.width*image.height)).allSatisfy { image.pixels[4*$0+3] == RadianceImage.Flag.empty })
    #expect(throws:StudioError.self) {
        try Engine.renderView(project,camera:camera,direct:false,field:field.dropLast())
    }
    #expect(throws:StudioError.self) {
        try Engine.renderView(project,camera:camera,direct:true,field:mismatched)
    }
}

@Test func cameraRejectsOverflowBeforeWritingRadiance() throws {
    let folder = try workFolder("overflow")
    defer { try? FileManager.default.removeItem(at:folder) }
    let projectFile = folder.appendingPathComponent("Room.\(Studio.projectExtension)")
    let cameraFile = folder.appendingPathComponent("camera.json")
    let modelFile = folder.appendingPathComponent("field.nlight")
    let output = folder.appendingPathComponent("view.f32")
    let camera = SyntheticLightReference.camera().scaled(width:8,height:6)
    let model = try cameraField(2,overflow:true)
    #expect(throws:StudioError.self) {
        try Engine.renderView(quickProject(),camera:camera,direct:false,field:model.bytes)
    }
    try quickProject().encoded().write(to:projectFile)
    try camera.encoded().write(to:cameraFile)
    try model.bytes.write(to:modelFile)
    let args = ["render-view",projectFile.path,"--camera",cameraFile.path,"--field",modelFile.path,"--out",output.path]
    #expect(throws:StudioError.self) { try Engine.run(args) }
    #expect(!FileManager.default.fileExists(atPath:output.path))
    try cameraField(2).bytes.write(to:modelFile)
    _ = try Engine.run(args)
    let image = try RadianceImage(Data(contentsOf:output))
    #expect(image.flag(4,3) == RadianceImage.Flag.valid && image.pixels.allSatisfy(\.isFinite))

    // A finite lamp can also overflow at mix time.
    let bright = ViewRender(width:1,height:1,layers:1,hit:[true],radiance:[[V3(.greatestFiniteMagnitude,0,0)]])
    #expect(throws:StudioError.self) { try bright.image(gains:[2]) }
}

@Test func comparePhotoRecoversUnknownLayerScalesFromANoisyPhoto() throws {
    let project = quickProject()
    let view = try Engine.renderView(project,camera:SyntheticLightReference.camera(),direct:true)
    let truth: [Float] = [2.5,0.4]
    var photo = try syntheticPhoto(view,scales:truth,noise:0.02)
    // Two clipped pixels and one black pixel must not enter the fit.
    let lit = view.hit.indices.filter { view.hit[$0] }
    for i in lit.prefix(2) { photo.pixels[i*4+3] = RadianceImage.Flag.clipped }
    photo.pixels[lit[2]*4+3] = RadianceImage.Flag.black
    let result = try PhotoCompare.compare(project:project,photo:photo,render:view,lampsOn:nil,captureId:"test",shot:"01",
                                          direct:true,indirectSource:"cpu-reference")
    let report = result.report
    #expect(report.status == "exploratory" && report.notice == PhotoComparison.noticeText)
    // Surfaces no light reaches are zero in the synthetic photo and count as black too.
    #expect(report.maskedClipped == 2 && report.maskedBlack >= 1 && report.maskedGlossy == 0)
    #expect(report.maskedOutsideScene == view.hit.filter { !$0 }.count)
    #expect(report.pixels == lit.count-2-report.maskedBlack && report.pixels > 1500)
    for k in 0..<2 {
        let scale = try #require(report.layers[k].scale)
        #expect(abs(scale/Double(truth[k])-1) < 0.01,"layer \(k) scale \(scale)")
        #expect(report.layers[k].lit && report.layers[k].id == "lamp\(k)")
    }
    #expect(report.medianAbsLog2Error < 0.05)
    #expect(report.shareWithinOneStop == 1)
    #expect(result.error.pixels[lit[0]*4+3] == RadianceImage.Flag.empty)
    #expect(result.error.pixels[lit[10]*4+3] == RadianceImage.Flag.valid)
}

@Test func reducedPhotoFitExcludesBrightMaskedSourceSamples() throws {
    let folder = try workFolder("reduced-matte")
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = quickProject()
    let camera = SyntheticLightReference.camera().scaled(width: 32, height: 24)
    let view = try Engine.renderView(project, camera: camera, direct: true)
    let gains: [Float] = [1.2, 0.8]
    let target = try view.image(gains: gains)
    var photo = try RadianceImage(width: 64, height: 48)
    var mask = [UInt8](repeating: 255, count: photo.width * photo.height)
    // A narrow emissive strip covers the right half of every 2 × 2 block.
    // Blending before masking would quadruple both fitted gains.
    for y in 0..<photo.height {
        for x in 0..<photo.width {
            let reflective = !x.isMultiple(of: 2)
            if reflective { mask[y * photo.width + x] = 0 }
            photo.set(x, y, target.rgb(x / 2, y / 2) * (reflective ? 7 : 1), flag: target.flag(x / 2, y / 2))
        }
    }
    let file = folder.appendingPathComponent("matte.png")
    let provider = try #require(CGDataProvider(data: Data(mask) as CFData))
    let png = try #require(CGImage(width: photo.width, height: photo.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                   bytesPerRow: photo.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let destination = try #require(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, png, nil)
    try #require(CGImageDestinationFinalize(destination))
    var files = try SyntheticLightReference.files()
    let i = try #require(files.firstIndex { $0.path == LightReferenceInfo.radiancePath("01") })
    files[i].data = try photo.encoded()
    let bundle = try CaptureBundle.write(to: folder.appendingPathComponent("Masked.lightreference"), files: files,
                                         manifest: SyntheticLightReference.manifest())
    let masked = try PhotoOptions(width: 32, mask: file).compare(project, capture: bundle.url).report
    let open = try PhotoOptions(width: 32).compare(project, capture: bundle.url).report
    #expect(masked.pixels > 0 && masked.pixels == open.pixels)
    for k in gains.indices {
        let fitted = try #require(masked.layers[k].scale)
        let unmasked = try #require(open.layers[k].scale)
        #expect(abs(fitted / Double(gains[k]) - 1) < 0.01)
        #expect(abs(unmasked / fitted - 4) < 0.01)
    }
}

@Test func theMatteMaskKeepsGlossyPixelsOutOfTheFit() throws {
    let project = quickProject()
    let view = try Engine.renderView(project,camera:SyntheticLightReference.camera(),direct:true)
    let truth: [Float] = [1.6,0.9]
    var photo = try syntheticPhoto(view,scales:truth,noise:0.02)
    // A highlight: a block of pixels eight times brighter than a matte surface would be.
    var matte = [Bool](repeating:true,count:64*48), glossy = 0
    for y in 14..<34 {
        for x in 12..<40 where view.hit[y*64+x] {
            for c in 0..<3 { photo.pixels[(y*64+x)*4+c] *= 8 }
            matte[y*64+x] = false
            glossy += 1
        }
    }
    #expect(glossy > 300)
    let open = try PhotoCompare.compare(project:project,photo:photo,render:view,lampsOn:nil,captureId:"test",shot:"01",
                                        direct:true,indirectSource:"cpu-reference").report
    let masked = try PhotoCompare.compare(project:project,photo:photo,render:view,lampsOn:nil,matte:matte,captureId:"test",
                                          shot:"01",direct:true,indirectSource:"cpu-reference").report
    #expect(masked.maskedGlossy == glossy && masked.pixels == open.pixels-glossy)
    for k in 0..<2 { #expect(abs(try #require(masked.layers[k].scale)/Double(truth[k])-1) < 0.01) }
    #expect(masked.medianAbsLog2Error < 0.05 && masked.shareWithinOneStop == 1)
    // Without the mask the highlight pulls the fit away and shows in the error.
    #expect(open.shareWithinOneStop < 1)
    let worst = (0..<2).map { abs((open.layers[$0].scale ?? 0)/Double(truth[$0])-1) }.max() ?? 0
    #expect(worst > 0.01)
    #expect(throws: StudioError.self) {
        try PhotoCompare.compare(project:project,photo:photo,render:view,lampsOn:nil,matte:[true],captureId:"test",shot:"01",
                                 direct:true,indirectSource:"cpu-reference")
    }
}

@Test func lampsRecordedAsOffAreNotFitted() throws {
    let project = quickProject()
    let view = try Engine.renderView(project,camera:SyntheticLightReference.camera(),direct:true)
    let photo = try syntheticPhoto(view,scales:[0.7,0],noise:0.01)
    let report = try PhotoCompare.compare(project:project,photo:photo,render:view,lampsOn:["Lamp 1"],captureId:"test",
                                          shot:"01",direct:true,indirectSource:"cpu-reference").report
    #expect(report.layers[0].lit && !report.layers[1].lit && report.layers[1].scale == nil)
    #expect(abs(try #require(report.layers[0].scale)/0.7-1) < 0.01)
    #expect(report.medianAbsLog2Error < 0.05)
    // Names that match nothing fit every layer and say so.
    let unknown = PhotoCompare.litLayers(project,layers:2,lampsOn:["Desk"])
    #expect(unknown.lit == [true,true] && unknown.warnings.count == 1)
    #expect(PhotoCompare.litLayers(project,layers:2,lampsOn:nil).warnings.isEmpty)
}

@Test func scaleFittingSolvesSmallExactCases() throws {
    let a: [V3] = [V3(1,0.5,0.2),V3(0.1,0.1,0.1),V3(0.4,0.9,0.3),V3(0.2,0.2,0.8)]
    let b: [V3] = [V3(0.1,0.3,0.6),V3(0.9,0.8,0.7),V3(0.2,0.1,0.5),V3(0.6,0.1,0.1)]
    let photo = a.indices.map { a[$0]*3+b[$0]*0.25 }
    let scales = try PhotoCompare.fitScales(photo:photo,layers:[a,b])
    #expect(abs(scales[0]-3) < 1e-4 && abs(scales[1]-0.25) < 1e-4)
    #expect(PhotoCompare.solve([[2,1],[1,3]],[3,5]).map { abs($0[0]-0.8) < 1e-12 && abs($0[1]-1.4) < 1e-12 } == true)
    #expect(PhotoCompare.solve([[1,2],[2,4]],[1,2]) == nil)
    #expect(throws: StudioError.self) { try PhotoCompare.fitScales(photo:[],layers:[[]]) }
}

@Test func lampFitRequiresDistinctResponsesInsideTheMatte() throws {
    // The second lamp is twice as bright everywhere except the last patch.
    // Masking just that patch leaves six samples but only one measurable gain.
    let a: [V3] = [.one, V3(1,2,3), .one]
    let b: [V3] = [V3(repeating:2), V3(2,4,6), V3(3,1,1)]
    let view = ViewRender(width:3,height:1,layers:2,hit:[true,true,true],radiance:[a,b])
    let photo = try view.image(gains:[2,0.5])
    func compare(_ matte: [Bool]) throws -> PhotoComparison {
        try PhotoCompare.compare(project:quickProject(),photo:photo,render:view,lampsOn:nil,matte:matte,
                                 captureId:"test",shot:"01",direct:true,indirectSource:"cpu-reference").report
    }
    #expect(throws: StudioError.self) { try compare([true,true,false]) }
    let fit = try compare([true,true,true])
    #expect(abs(try #require(fit.layers[0].scale) - 2) < 1e-4)
    #expect(abs(try #require(fit.layers[1].scale) - 0.5) < 1e-4)

    // Three distinct layers can also be dependent without any duplicate pair.
    let sum = a.indices.map { a[$0] + b[$0] }
    for planes in [[a,b,sum], [sum,a,b], [b,sum,a]] {
        #expect(throws: StudioError.self) { try PhotoCompare.fitScales(photo:sum,layers:planes) }
    }
    // Low absolute power alone does not imply ambiguity. Both layers
    // contribute to every pixel but their channel ratios differ.
    let faint = b.map { $0 / 65_536 }
    let gains = try PhotoCompare.fitScales(photo:a.indices.map { a[$0]+faint[$0] },layers:[a,faint])
    #expect(gains.count == 2 && gains.allSatisfy { $0.isFinite && $0 > 0 })
}

@Test func lampFitThresholdIsIndependentOfLayerAndSampleOrder() throws {
    // Two lamps cover separate patches. A third nearly duplicates their sum.
    // Its normalized residual is 4d/(1 + 4d²). At 11/524288 this is 0.0084%,
    // while either patch lamp alone has over 0.01% independent amplitude.
    let powers: [Float] = [1.0 / 1024, 1, 1024]
    for step in [11,15] {
        let d = Float(step) / 524_288
        for power in powers {
            let patch = V3(0.5+d,0.5-d,0) * power
            let both = V3(0.5-d,0.5+d,0) * power
            let a: [V3] = [patch,.zero], b: [V3] = [.zero,patch], c = [both,both]
            let photo = [patch + both, patch + both]
            for layers in [[a,b,c], [a,c,b], [b,a,c], [b,c,a], [c,a,b], [c,b,a]] {
                for pixels in [[0,1], [1,0]] {
                    if step == 11 {
                        #expect(throws: StudioError.self) {
                            try PhotoCompare.fitScales(photo:photo,layers:layers,pixels:pixels)
                        }
                    } else {
                        let gains = try PhotoCompare.fitScales(photo:photo,layers:layers,pixels:pixels)
                        #expect(gains.allSatisfy { abs($0 - 1) < 1e-6 })
                    }
                }
            }
        }
    }
}

@Test func lampFitRejectsCoincidentLightsBeforeSavingAComparison() throws {
    let folder = try workFolder("coincident")
    defer { try? FileManager.default.removeItem(at:folder) }
    var project = quickProject()
    try project.setLights(SyntheticLightReference.lampNames.map {
        SceneLight(name:$0,positionMeters:V3(1,1.8,1))
    })
    let file = folder.appendingPathComponent("Duplicate.nlightproject")
    try project.encoded().write(to:file)
    let capture = try SyntheticLightReference.write(to:folder.appendingPathComponent("Sample.lightreference"))
    let output = folder.appendingPathComponent("comparison")
    let bench = folder.appendingPathComponent("bench.jsonl")
    #expect(throws: StudioError.self) {
        try Engine.run(["compare-photo",file.path,capture.url.path,"--width","32",
                        "--out",output.path,"--bench",bench.path])
    }
    #expect(!FileManager.default.fileExists(atPath:output.path))
    #expect(!FileManager.default.fileExists(atPath:bench.path))
}

@Test func indexedLampFitsMatchGatheredSamplesThroughThirtyTwoLayers() throws {
    // Reversed, noncontiguous matte pixels, with bright distractions left out.
    let kept = Array((0..<160).filter { $0 % 4 != 1 }.reversed())
    for count in [1,2,8,32] {
        var layers = [[V3]](repeating:[V3](repeating:V3(repeating:10_000),count:160),count:count)
        let gains = (0..<count).map { Float($0 % 11 + 1) / 4 }
        var photo = [V3]()
        for (j,pixel) in kept.enumerated() {
            var sum = V3.zero
            for k in 0..<count {
                let dominant = j % count == k
                let light = V3(dominant ? 1 : 0.01, j % 3 == 0 ? 0 : 0.02, dominant ? 0.5 : 0.03)
                layers[k][pixel] = light
                sum += gains[k] * light
            }
            // Skip both unmatched cases, where only one side has a positive channel.
            if j % 3 == 0 { sum.y = 4 }
            if j % 5 == 0 { sum.z = 0 }
            photo.append(sum)
        }
        let indexed = try PhotoCompare.fitScales(photo:photo,layers:layers,pixels:kept)
        let gathered = layers.map { layer in kept.map { layer[$0] } }
        #expect(try PhotoCompare.fitScales(photo:photo,layers:gathered) == indexed)
        for k in gains.indices { #expect(abs(indexed[k] - Double(gains[k])) < 1e-4) }
    }
}

@Test func indexedLampFitsRejectMismatchedOrMissingPixels() throws {
    let cases: [[Int]] = [[],[-1],[2],[0,1]]
    for pixels in cases {
        #expect(throws: StudioError.self) {
            try PhotoCompare.fitScales(photo:[.one],layers:[[.one,.zero]],pixels:pixels)
        }
    }
    #expect(throws: StudioError.self) {
        try PhotoCompare.fitScales(photo:[.one],layers:[[.one],[.one,.zero]],pixels:[0])
    }
}

@Test func cancelledLampFitStopsBeforeProcessingDarkSamples() async throws {
    let task = Task.detached {
        while !Task.isCancelled { await Task.yield() }
        return try PhotoCompare.fitScales(photo:[.zero],layers:[[.one]])
    }
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("A cancelled comparison produced a fit.")
    } catch is CancellationError {}
}

@Test func rigidAlignmentRecoversARotationAndATranslation() throws {
    let rotation = simd_quatf(angle:0.7,axis:simd_normalize(V3(0.2,1,-0.3)))
    let offset = V3(1.5,-0.25,3)
    let points = [V3(0,0,0),V3(2,0,0),V3(0,1.2,0),V3(0.4,0.3,2),V3(1.7,1.1,0.6)]
    let pairs = points.map { p -> RigidAlignment.Pair in
        let q = rotation.act(p)+offset
        return RigidAlignment.Pair(capture:[p.x,p.y,p.z],room:[q.x,q.y,q.z])
    }
    let fit = try RigidAlignment.fit(pairs)
    #expect(fit.rmsMeters < 1e-4)
    let moved = fit.transform*SIMD4(0.9,0.5,1.1,1)
    #expect(simd_distance(V3(moved.x,moved.y,moved.z),rotation.act(V3(0.9,0.5,1.1))+offset) < 1e-4)
    #expect(abs(simd_determinant(fit.transform)-1) < 1e-4)
    #expect(throws: StudioError.self) { try RigidAlignment.fit(Array(pairs.prefix(2))) }
    let line = (0..<4).map { RigidAlignment.Pair(capture:[Float($0),0,0],room:[0,Float($0),0]) }
    #expect(throws: StudioError.self) { try RigidAlignment.fit(line) }

    // A capture taken in another frame lines up with the room once aligned.
    let project = quickProject()
    let camera = SyntheticLightReference.camera()
    let reference = try Engine.renderView(project,camera:camera,direct:false)
    let inverse = fit.transform.inverse
    var shifted = camera
    let column = { (i: Int) in SIMD4(camera.pose[i*4],camera.pose[i*4+1],camera.pose[i*4+2],camera.pose[i*4+3]) }
    let pose = inverse*simd_float4x4(columns:(column(0),column(1),column(2),column(3)))
    shifted.pose = [pose.columns.0,pose.columns.1,pose.columns.2,pose.columns.3].flatMap { [$0.x,$0.y,$0.z,$0.w] }
    let aligned = try Engine.renderView(project,camera:shifted,direct:false,alignment:fit.transform)
    #expect(zip(aligned.hit,reference.hit).filter { $0 != $1 }.count < 20)
}

@Test func roomAlignmentCannotSupplyAMissingCameraPose() throws {
    let folder = try workFolder("untracked")
    defer { try? FileManager.default.removeItem(at:folder) }
    let cameraFile = folder.appendingPathComponent("camera.json")
    let projectFile = folder.appendingPathComponent("Room.nlightproject")
    let alignmentFile = folder.appendingPathComponent("points.json")
    let output = folder.appendingPathComponent("view.f32")
    let project = quickProject()
    try project.encoded().write(to:projectFile)
    // Live capture stores identity with source "none" when tracking fails.
    // This valid room transform would put that placeholder in front of the fixture.
    var camera = SyntheticLightReference.camera().scaled(width:16,height:12)
    camera.pose[12] = 0
    camera.pose[13] = 0
    camera.pose[14] = 0
    camera.poseSource = "none"
    try camera.encoded().write(to:cameraFile)
    let registration = RigidAlignment.File(pairs:[
        .init(capture:[0,0,0],room:[1,1,4.2]),
        .init(capture:[1,0,0],room:[2,1,4.2]),
        .init(capture:[0,1,0],room:[1,2,4.2])
    ])
    try JSONEncoder().encode(registration).write(to:alignmentFile)
    let alignment = try RigidAlignment.read(alignmentFile).transform
    #expect(throws:StudioError.self) {
        try Engine.renderView(project,camera:camera,direct:true,alignment:alignment)
    }
    let args = ["render-view",projectFile.path,"--camera",cameraFile.path,"--align",alignmentFile.path,
                "--direct","--out",output.path]
    #expect(throws:StudioError.self) { try Engine.run(args) }
    #expect(!FileManager.default.fileExists(atPath:output.path))
    // A genuinely tracked camera can be exactly at the capture origin.
    camera.poseSource = "fixture"
    try camera.encoded().write(to:cameraFile)
    _ = try Engine.run(args)
    let image = try RadianceImage(Data(contentsOf:output))
    #expect(image.flag(8,6) == RadianceImage.Flag.valid)
}

@Test func cameraAndAlignmentRequireRightHandedRigidFrames() throws {
    let camera = SyntheticLightReference.camera().scaled(width:16,height:12)
    let project = quickProject()
    // A reflection, unequal scale, shear and row-major translation are finite
    // and can all generate apparently valid normalised ray directions.
    let edits: [(Int, Float)] = [(0,-1), (5,2), (4,0.1), (3,1), (15,0)]
    for (index,value) in edits {
        var invalid = camera
        invalid.pose[index] = value
        #expect(throws:StudioError.self) { try Engine.renderView(project,camera:invalid,direct:true) }
    }
    var reflected = matrix_identity_float4x4
    reflected.columns.0.x = -1
    #expect(throws:StudioError.self) {
        try Engine.renderView(project,camera:camera,direct:true,alignment:reflected)
    }
    var distant = camera
    distant.pose[12] = .greatestFiniteMagnitude
    var translation = matrix_identity_float4x4
    translation.columns.3.x = .greatestFiniteMagnitude
    #expect(throws:StudioError.self) {
        try Engine.renderView(project,camera:distant,direct:true,alignment:translation)
    }
}

@Test func photoComparisonChecksCameraDimensionsBeforeDownsampling() throws {
    let folder = try workFolder("image-size")
    defer { try? FileManager.default.removeItem(at:folder) }
    let projectFile = folder.appendingPathComponent("Room.nlightproject")
    let output = folder.appendingPathComponent("comparison")
    let bench = folder.appendingPathComponent("bench.jsonl")
    let project = quickProject()
    try project.encoded().write(to:projectFile)
    var files = try SyntheticLightReference.files()
    let cameraIndex = try #require(files.firstIndex { $0.path == LightReferenceInfo.cameraPath("01") })
    // The photo is 64 × 48. Even a 32 × 24 camera matching the requested
    // output is incorrect here. Each inconsistent bundle has valid hashes.
    for (width,height) in [(32,24),(48,64)] {
        let camera = SyntheticLightReference.camera().scaled(width:width,height:height)
        files[cameraIndex].data = try camera.encoded()
        let bundle = try CaptureBundle.write(to:folder.appendingPathComponent("Mismatch-\(width).lightreference"),
                                             files:files,manifest:SyntheticLightReference.manifest())
        #expect(throws:StudioError.self) { try PhotoOptions(width:32).compare(project,capture:bundle.url) }
        #expect(throws:StudioError.self) {
            try Engine.run(["compare-photo",projectFile.path,bundle.url.path,"--width","32",
                            "--out",output.path,"--bench",bench.path])
        }
        #expect(!FileManager.default.fileExists(atPath:output.path))
        #expect(!FileManager.default.fileExists(atPath:bench.path))
    }
}

@Test func renderViewAndComparePhotoRunFromTheCommandLine() throws {
    let folder = try workFolder("cli")
    defer { try? FileManager.default.removeItem(at:folder) }
    let projectFile = folder.appendingPathComponent("Room.\(Studio.projectExtension)")
    try quickProject().encoded().write(to:projectFile)
    let bundle = try SyntheticLightReference.write(to:folder.appendingPathComponent("Sample.lightreference"))
    let cameraFile = bundle.url.appendingPathComponent("shots/01/camera.json")

    let viewFile = folder.appendingPathComponent("view.f32")
    let line = try Engine.run(["render-view",projectFile.path,"--camera",cameraFile.path,"--out",viewFile.path,"--direct","--width","32"])
    #expect(line.contains("32 × 24") && line.contains("exploratory"))
    let view = try RadianceImage(Data(contentsOf:viewFile))
    #expect(view.width == 32 && view.height == 24)
    #expect(throws: (any Error).self) {
        try Engine.run(["render-view",projectFile.path,"--camera",cameraFile.path,"--out",viewFile.path])
    }

    // The fixture photo is a brightness ramp, not a render: the comparison runs and reports a large error.
    let out = folder.appendingPathComponent("compare"), bench = folder.appendingPathComponent("bench.jsonl")
    let text = try Engine.run(["compare-photo",projectFile.path,bundle.url.path,"--shot","01","--width","32","--out",out.path,
                               "--bench",bench.path])
    let report = try JSONDecoder().decode(PhotoComparison.self,from:Data(text.utf8))
    #expect(report.status == "exploratory" && report.width == 32 && report.height == 24 && report.shot == "01")
    #expect(report.captureId == SyntheticLightReference.manifest().captureId)
    #expect(report.maskedClipped > 0 && report.pixels > 0 && report.medianAbsLog2Error > 0.05)
    #expect(report.layers.map(\.lit) == [true,true])
    #expect(report.calibration == nil && report.warnings.contains { $0.contains("None of the capture") })
    for name in ["report.json","error.f32","render.f32","error.png"] {
        #expect(FileManager.default.fileExists(atPath:out.appendingPathComponent(name).path))
    }
    #expect(try RadianceImage(Data(contentsOf:out.appendingPathComponent("error.f32"))).width == 32)
    #expect(try Data(contentsOf:out.appendingPathComponent("error.png")).prefix(4) == Data([0x89,0x50,0x4E,0x47]))
    let records = try StudioBench.read(Data(contentsOf:bench))
    #expect(records.count == 3 && records.allSatisfy { $0.gate == "photo-compare" && $0.threshold == nil })
    #expect(records.map(\.metric) == ["light.photo.medianAbsLog2","light.photo.withinOneStop","light.photo.pixels"])
    #expect(records[0].value == report.medianAbsLog2Error)
    // A second run appends, and an existing output folder is refused.
    _ = try Engine.run(["compare-photo",projectFile.path,bundle.url.path,"--width","32","--bench",bench.path])
    #expect(try StudioBench.read(Data(contentsOf:bench)).count == 6)
    #expect(throws: StudioError.self) { try Engine.run(["compare-photo",projectFile.path,bundle.url.path,"--out",out.path]) }
    #expect(throws: StudioError.self) { try Engine.run(["compare-photo",projectFile.path,bundle.url.path,"--shot","07"]) }
    #expect(throws: StudioError.self) { try Engine.run(["compare-photo",projectFile.path,bundle.url.path,"--width","4"]) }
}

@Test func importCaptureCopiesTheBundleAndPinsItInHistory() throws {
    let folder = try workFolder("import")
    defer { try? FileManager.default.removeItem(at:folder) }
    let plain = folder.appendingPathComponent("Plain.\(Studio.projectExtension)")
    try Project().encoded().write(to:plain)
    let project = folder.appendingPathComponent("Room.\(Studio.projectExtension)")
    _ = try HistoryCommand.run(["init",plain.path,"--out",project.path],tool:Studio.cli,extensions:[Studio.projectExtension]) { bytes,_ in
        _ = try Project.read(bytes)
    }
    let source = try workFolder("source")
    defer { try? FileManager.default.removeItem(at:source) }
    let bundle = try SyntheticLightReference.write(to:source.appendingPathComponent("Sample.lightreference"))

    // A project without history has nowhere to record the capture, and nothing is copied.
    #expect(throws: StudioError.self) { try Engine.run(["import-capture",bundle.url.path,"--project",plain.path]) }
    #expect(!FileManager.default.fileExists(atPath:folder.appendingPathComponent("captures").path))

    let text = try Engine.run(["import-capture",bundle.url.path,"--project",project.path])
    let summary = try JSONDecoder().decode(CaptureImport.Summary.self,from:Data(text.utf8))
    #expect(summary.path == "captures/Sample.lightreference" && summary.role == "lightreference-5c0e1d2a")
    #expect(summary.shots == ["01"] && summary.hasRoom && summary.hasLights && summary.bytes == bundle.totalBytes)
    let copied = try CaptureBundle(url:folder.appendingPathComponent("captures/Sample.lightreference"))
    #expect(copied.manifest.captureId == bundle.manifest.captureId)
    let history = try HistoryTimeline(data:Data(contentsOf:project),tool:Studio.cli)
    let reference = try #require(history.references.first)
    #expect(reference.kind == "capture" && reference.role == summary.role && reference.sha256 == summary.sha256)
    #expect(reference.sha256 == CaptureBundle.sha256(try Data(contentsOf:copied.url.appendingPathComponent("manifest.json"))))
    _ = try Project.read(history.current)

    // The same capture twice is refused and leaves the first copy alone.
    #expect(throws: StudioError.self) { try Engine.run(["import-capture",bundle.url.path,"--project",project.path]) }
    #expect((try? CaptureBundle(url:copied.url)) != nil)

    // One changed byte rejects the whole bundle, with nothing copied.
    let damaged = source.appendingPathComponent("Damaged.lightreference")
    try FileManager.default.copyItem(at:bundle.url,to:damaged)
    var bytes = try Data(contentsOf:damaged.appendingPathComponent("shots/01/radiance.f32"))
    bytes[bytes.count-1] ^= 1
    try bytes.write(to:damaged.appendingPathComponent("shots/01/radiance.f32"))
    #expect(throws: StudioError.self) {
        try Engine.run(["import-capture",damaged.path,"--project",project.path,"--role","second"])
    }
    #expect(!FileManager.default.fileExists(atPath:folder.appendingPathComponent("captures/Damaged.lightreference").path))
    #expect(try HistoryTimeline(data:Data(contentsOf:project),tool:Studio.cli).references.count == 1)
}

@Test func aScannedRoomAndItsLampsImportIntoAProject() throws {
    let folder = try workFolder("scan")
    defer { try? FileManager.default.removeItem(at:folder) }
    // The fixture room as a scan would deliver it: one anchor per surface class, each with its own transform.
    let anchors = SyntheticLightReference.room().enumerated().map { index,surface -> ScanAnchor in
        let shift = SIMD3<Float>(Float(index)*0.1,0,0)
        return ScanAnchor(transform:[1,0,0,0, 0,1,0,0, 0,0,1,0, shift.x,shift.y,shift.z,1],
                          positions:surface.positions.map { $0-shift },indices:surface.indices,
                          classes:[String](repeating:surface.name,count:surface.triangleCount))
    }
    let colors = Dictionary(uniqueKeysWithValues:SyntheticLightReference.room().map { ($0.name,$0.baseColor) })
    let merged = try RoomScan.merge(anchors,cellSize:0.01,colors:colors)
    #expect(merged.sourceTriangles == 30 && merged.triangles == 30 && merged.surfaces.count == 6)
    let roomFile = folder.appendingPathComponent("room.gltf"), lightsFile = folder.appendingPathComponent("lights.gltf")
    try RoomGLTF.room(merged.surfaces).write(to:roomFile)
    try RoomGLTF.lights(SyntheticLightReference.lamps()).write(to:lightsFile)

    let project = folder.appendingPathComponent("Scan.\(Studio.projectExtension)")
    _ = try Engine.run(["import",roomFile.path,"--out",project.path])
    let lit = folder.appendingPathComponent("Lit.\(Studio.projectExtension)")
    _ = try Engine.run(["lights",project.path,"--from",lightsFile.path,"--out",lit.path])
    let result = try Project.read(Data(contentsOf:lit))
    #expect(result.lights?.map(\.name) == ["Warm lamp","Cool lamp"])
    let scene = try BakeScene(result)
    #expect(scene.surfaces.count == 30 && scene.lights?.count == 2)
    // The imported scan renders from the capture's camera like the built-in room does.
    var quick = result
    quick["rays"] = 4
    let view = try Engine.renderView(quick,camera:SyntheticLightReference.camera(),direct:true)
    #expect(view.hit[24*64+32] && view.hit.filter { $0 }.count > 1500)
}

@Test func scanMergingDecimatesToTheTriangleLimit() throws {
    // A 40 × 40 grid of 2.5 cm quads on the floor: 3,200 triangles.
    var positions = [SIMD3<Float>](), indices = [UInt32]()
    for z in 0...40 { for x in 0...40 { positions.append(SIMD3(Float(x)*0.025,0,Float(z)*0.025)) } }
    for z in 0..<40 {
        for x in 0..<40 {
            let i = UInt32(z*41+x)
            indices += [i,i+41,i+1, i+1,i+41,i+42]
        }
    }
    let anchor = ScanAnchor(positions:positions,indices:indices,classes:[String](repeating:"floor",count:3200))
    let full = try RoomScan.merge([anchor],cellSize:0.01)
    #expect(full.triangles == 3200 && full.cellSize == 0.01)
    #expect(full.surfaces.first?.baseColor == RoomScan.defaultBaseColor)
    let reduced = try RoomScan.merge([anchor],cellSize:0.01,maximumTriangles:400)
    #expect(reduced.sourceTriangles == 3200 && reduced.triangles <= 400 && reduced.triangles > 0 && reduced.cellSize > 0.01)
    // Decimation keeps the floor's outline.
    let xs = reduced.surfaces.flatMap(\.positions).map(\.x)
    #expect((xs.min() ?? 1) < 0.1 && (xs.max() ?? 0) > 0.9)
    #expect(try RoomGLTF.readRoom(RoomGLTF.room(reduced.surfaces)).reduce(0) { $0+$1.triangleCount } == reduced.triangles)
    #expect(RoomScan.baseColor(sample:SIMD3(0.4,0.2,0.1),card:SIMD3(0.2,0.2,0.2)) == SIMD3(0.36,0.18,0.09))
    #expect(RoomScan.baseColor(sample:SIMD3(1,1,1),card:.zero) == nil)
}

@Test func photoInspectorMatchesAllFourCLIOutputs() throws {
    let folder = try workFolder("inspector")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("Room.nlightproject")
    let project = quickProject()
    try project.encoded().write(to: file)
    let source = try SyntheticLightReference.write(to: folder.appendingPathComponent("Room.lightreference"))
    let pin = try HistoryReference.make(file: source.url, relativeTo: file, kind: "capture", role: "room")
    let checked = try PhotoOptions.resolve(pin, relativeTo: file)
    #expect(checked.standardizedFileURL.path == source.url.standardizedFileURL.path)
    let command = folder.appendingPathComponent("command")
    let inspector = folder.appendingPathComponent("inspector")
    _ = try Engine.run(["compare-photo", file.path, source.url.path, "--shot", "01", "--width", "32", "--out", command.path])
    let selection = try PhotoOptions.Selection(capture: checked, reference: pin)
    #expect(selection.shots == ["01"])
    let result = try PhotoOptions(shot: "01", width: 32).compare(project, capture: checked, selection: selection)
    try result.export(to: inspector)
    for name in ["report.json", "error.png", "render.f32", "error.f32"] {
        let expected = try Data(contentsOf: command.appendingPathComponent(name))
        let saved = try Data(contentsOf: inspector.appendingPathComponent(name))
        #expect(expected == saved)
    }
    #expect(throws: StudioError.self) { try result.export(to: inspector) }
    #expect(try result.errorImagePNG() == Data(contentsOf: inspector.appendingPathComponent("error.png")))
    #expect(throws: StudioError.self) { try PhotoOptions(width: 2049).compare(project, capture: checked) }
    #expect(throws: StudioError.self) { try PhotoOptions(shot: "77").compare(project, capture: checked) }
    let manifest = checked.appendingPathComponent("manifest.json")
    try (Data(contentsOf: manifest) + Data("\n".utf8)).write(to: manifest)
    #expect(throws: StudioError.self) { try PhotoOptions.resolve(pin, relativeTo: file) }
    // Replacement after URL resolution must also be detected at listing time.
    #expect(throws: StudioError.self) { try PhotoOptions.Selection(capture: checked, reference: pin) }
}

@Test func photoInspectorRejectsChangedLampAssignmentsUntilReselection() throws {
    let folder = try workFolder("changed-shot")
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try SyntheticLightReference.write(to: folder.appendingPathComponent("Room.lightreference"))
    let original = try PhotoOptions.Selection(capture: source.url)
    let options = PhotoOptions(shot: "01", width: 32)

    // Files replaced the package at the same URL. Both versions are valid,
    // with identical capture IDs, shot names and camera and radiance bytes.
    var changed = source.manifest
    changed.studio.lampsOn["01"] = ["Lamp 1"]
    try changed.encoded().write(to: source.url.appendingPathComponent("manifest.json"), options: .atomic)
    let replacement = try CaptureBundle(url: source.url)
    #expect(replacement.manifest.captureId == source.manifest.captureId)
    #expect(LightReferenceInfo.shots(replacement.manifest) == original.shots)
    #expect(throws: StudioError.self) {
        try options.compare(quickProject(), capture: source.url, selection: original)
    }
    let updated = try PhotoOptions.Selection(capture: source.url)
    let result = try options.compare(quickProject(), capture: source.url, selection: updated)
    #expect(result.report.layers.map(\.lit) == [true, false])
}

@Test func photoInspectorListsFromManifestButVerifiesEvenUnusedPayloadsBeforeFitting() throws {
    let folder = try workFolder("changed-payload")
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try SyntheticLightReference.write(to: folder.appendingPathComponent("Room.lightreference"))
    // Editing geometry in place leaves the manifest and the selected shot
    // unchanged. The camera renderer uses the project geometry instead.
    let url = source.url.appendingPathComponent(LightReferenceInfo.roomPath)
    var room = try Data(contentsOf: url)
    room[0] ^= 1
    try room.write(to: url, options: .atomic)
    let selection = try PhotoOptions.Selection(capture: source.url)
    #expect(selection.shots == ["01"])
    #expect(throws: CaptureError.self) {
        try PhotoOptions(width: 32).compare(quickProject(), capture: source.url, selection: selection)
    }
}

/// This fixture uses the public room and light importers, the CPU camera path,
/// three quantized sensor exposures and the same HDR merge as Light Reference.
/// The fit sees neither the truth file nor the injected gains until it returns.
private func writeLampCalibration(to folder: URL) throws {
    let fm = FileManager.default
    guard !fm.fileExists(atPath: folder.path) else { throw StudioError("Choose a new calibration folder.") }
    let scratch = try workFolder("calibration")
    defer { try? fm.removeItem(at: scratch) }
    let room = try RoomGLTF.room(SyntheticLightReference.room())
    let lamps = try RoomGLTF.lights(SyntheticLightReference.lamps())
    let roomURL = scratch.appendingPathComponent("room.gltf")
    let lampURL = scratch.appendingPathComponent("lights.gltf")
    let shapeURL = scratch.appendingPathComponent("Shape.nlightproject")
    let litURL = scratch.appendingPathComponent("Room.nlightproject")
    try room.write(to: roomURL)
    try lamps.write(to: lampURL)
    _ = try Engine.run(["import", roomURL.path, "--out", shapeURL.path])
    _ = try Engine.run(["lights", shapeURL.path, "--from", lampURL.path, "--out", litURL.path])
    var project = try Project.read(Data(contentsOf: litURL))
    project.name = "Lamp calibration"
    project["rays"] = 16
    let projectData = try project.encoded()
    var camera = SyntheticLightReference.camera()
    camera.exposureTimes = [1.0 / 32, 0.25, 2]
    let view = try Engine.renderView(project, camera: camera, direct: true)
    let saturated = try #require(view.hit.firstIndex(of: true))
    let dark = try #require(view.hit.lastIndex(of: true))
    var payloads: [(path: String, role: String, data: Data)] = [
        (LightReferenceInfo.roomPath, CaptureBundle.Role.geometry, room),
        (LightReferenceInfo.lightsPath, CaptureBundle.Role.lights, lamps)
    ]
    var manifest = SyntheticLightReference.manifest()
    manifest.captureId = "AD34D64A-DA26-48DC-91B7-54587CC86163"
    manifest.notes = "Synthetic lamp scale check. No physical camera or measured lux."
    manifest.studio.notes = "01 both lamps, 02 warm only, 03 cool only. The exposures carry 2% sensor noise."
    let truth = ["01": [2.5, 0.4], "02": [2.5, 0.0], "03": [0.0, 0.4]]
    var noise = Noise()
    for shot in truth.keys.sorted() {
        let scales = try #require(truth[shot])
        let scene = try view.image(gains: scales.map(Float.init))
        manifest.studio.lampsOn[shot] = scales.indices.compactMap { scales[$0] == 0 ? nil : SyntheticLightReference.lampNames[$0] }
        var brackets = [HDRMerge.Bracket]()
        for (index, seconds) in camera.exposureTimes.enumerated() {
            var image = try RadianceImage(width: view.width, height: view.height)
            for i in view.hit.indices {
                for channel in 0..<3 {
                    let p = 4 * i + channel
                    let sensor = scene.pixels[p] * Float(seconds) * (1 + 0.02 * noise.next())
                    image.pixels[p] = i == saturated ? 1 : (i == dark ? 0 : (min(1, max(0, sensor)) * 65535).rounded() / 65535)
                }
            }
            brackets.append(.init(image: image, exposure: seconds))
            payloads.append((LightReferenceInfo.bracketPath(shot, index, extension: "f32"), CaptureBundle.Role.raw, try image.encoded()))
        }
        let merged = try HDRMerge.merge(brackets)
        payloads.append((LightReferenceInfo.cameraPath(shot), CaptureBundle.Role.camera, try camera.encoded()))
        payloads.append((LightReferenceInfo.radiancePath(shot), CaptureBundle.Role.hdr, try merged.encoded()))
    }
    let truthData = try JSONSerialization.data(withJSONObject: [
        "format": "neurallight.synthetic-scales", "schemaVersion": 1,
        "projectSHA256": CaptureBundle.sha256(projectData), "scalesByShot": truth
    ], options: [.sortedKeys, .prettyPrinted])
    payloads.append(("calibration.json", "synthetic-truth", truthData))
    let staged = scratch.appendingPathComponent("Calibration", isDirectory: true)
    try fm.createDirectory(at: staged, withIntermediateDirectories: false)
    try projectData.write(to: staged.appendingPathComponent("Room.nlightproject"))
    try CaptureBundle.write(to: staged.appendingPathComponent("Room.lightreference"), files: payloads, manifest: manifest)
    try fm.moveItem(at: staged, to: folder)
}

@Test func pairedLampCalibrationReplaysThreeShots() throws {
    let temp = try workFolder("paired-example")
    defer { try? FileManager.default.removeItem(at: temp) }
    let folder = ProcessInfo.processInfo.environment["NEURAL_LIGHT_CALIBRATION_OUT"].map {
        URL(fileURLWithPath: $0, isDirectory: true)
    } ?? temp.appendingPathComponent("Calibration", isDirectory: true)
    try writeLampCalibration(to: folder)
    let photo = folder.appendingPathComponent("Room.lightreference")
    let project = try Project.read(Data(contentsOf: folder.appendingPathComponent("Room.nlightproject")))
    for shot in ["01", "02", "03"] {
        let result = try PhotoOptions(shot: shot).compare(project, capture: photo)
        let r = result.report
        print("Calibration \(shot) · \(r.layers.map(\.scale)) · \(r.pixels) pixels · \(r.medianAbsLog2Error) stops · warnings \(r.warnings)")
        #expect(r.warnings.isEmpty)
        #expect(r.maskedClipped > 0 && r.maskedBlack > 0)
        let check = try #require(r.calibration)
        #expect(check.passed && check.maximumRelativeScaleError < 0.01)
        #expect(r.medianAbsLog2Error < 0.05 && r.pixels > 2000)
    }
}

private let lampFolder = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Examples/LampCalibration", isDirectory: true)

@Test func pairedLampExampleFitsThePublishedBracketsAndBenchmarksEachShot() throws {
    let temp = try workFolder("published")
    defer { try? FileManager.default.removeItem(at: temp) }
    let projectURL = lampFolder.appendingPathComponent("Room.nlightproject")
    let project = try Project.read(Data(contentsOf: projectURL))
    let bundle = try CaptureBundle(url: lampFolder.appendingPathComponent("Room.lightreference"))
    let room = try bundle.data(LightReferenceInfo.roomPath)
    #expect(project.input == room)
    #expect(project.lights?.map(\.name) == ["Warm lamp", "Cool lamp"])
    #expect(LightReferenceInfo.shots(bundle.manifest) == ["01", "02", "03"])
    let bench = temp.appendingPathComponent("history.jsonl")
    let truth = ["01": [2.5, 0.4], "02": [2.5, 0.0], "03": [0.0, 0.4]]
    for shot in truth.keys.sorted() {
        let expected = try #require(truth[shot])
        let camera = try ShotCamera(bundle.data(LightReferenceInfo.cameraPath(shot)))
        let brackets = try camera.exposureTimes.enumerated().map { index, seconds in
            let path = LightReferenceInfo.bracketPath(shot, index, extension: "f32")
            return HDRMerge.Bracket(image: try RadianceImage(bundle.data(path)), seconds: seconds, iso: camera.iso[index])
        }
        let merged = try HDRMerge.merge(brackets)
        let recorded = try RadianceImage(bundle.data(LightReferenceInfo.radiancePath(shot)))
        #expect(merged.width == 64 && merged.height == 48)
        let peak = zip(merged.pixels, recorded.pixels).map { abs($0 - $1) }.max() ?? 1
        #expect(peak < 1e-5)

        let output = temp.appendingPathComponent(shot)
        let json = try Engine.run(["compare-photo", projectURL.path, bundle.url.path, "--shot", shot,
                                   "--out", output.path, "--bench", bench.path])
        let report = try JSONDecoder().decode(PhotoComparison.self, from: Data(json.utf8))
        let check = try #require(report.calibration)
        #expect(check.passed && report.status == "exploratory" && report.warnings.isEmpty)
        #expect(report.notice.contains("synthetic check"))
        #expect(check.expectedScales == ["lamp0": expected[0], "lamp1": expected[1]])
        #expect(report.layers.map(\.lit) == expected.map { $0 > 0 })
        for (i, layer) in report.layers.enumerated() {
            if expected[i] == 0 {
                #expect(layer.scale == nil && check.relativeScaleErrors[layer.id] == nil)
            } else {
                let fitted = try #require(layer.scale)
                let error = abs(fitted / expected[i] - 1)
                #expect(error < 0.01 && check.relativeScaleErrors[layer.id] == error)
            }
        }
        #expect(check.maximumRelativeScaleError == check.relativeScaleErrors.values.max())
        #expect(report.pixels > 2000 && report.medianAbsLog2Error < 0.05 && report.shareWithinOneStop > 0.99)
        let exported = try Data(contentsOf: output.appendingPathComponent("report.json"))
        #expect(exported == Data(json.utf8))
    }
    let rows = try StudioBench.read(Data(contentsOf: bench))
    #expect(rows.count == 12 && rows.allSatisfy { $0.threshold == nil && $0.gate == "photo-compare" })
    let scales = rows.filter { $0.metric == "light.photo.maxRelativeScaleError" }
    #expect(scales.map(\.item) == ["synthetic-01", "synthetic-02", "synthetic-03"])
    #expect(scales.allSatisfy { $0.value < 0.01 && $0.unit == "fraction" })
}

@Test func pairedLampChecksRemainIndependentOfTheFitAndRejectUnrelatedInputs() throws {
    let temp = try workFolder("truth")
    defer { try? FileManager.default.removeItem(at: temp) }
    let project = try Project.read(Data(contentsOf: lampFolder.appendingPathComponent("Room.nlightproject")))
    let bundle = try CaptureBundle(url: lampFolder.appendingPathComponent("Room.lightreference"))
    let fit = try PhotoOptions().compare(project, capture: bundle.url)
    let reference = try #require(fit.report.calibration)
    #expect(reference.passed)
    // Changing the targets cannot feed the fit. The estimator must retain its
    // original images and coefficients and flag the deliberately wrong value.
    let wrong = try JSONSerialization.data(withJSONObject: [
        "format": "neurallight.synthetic-scales", "schemaVersion": 1,
        "projectSHA256": CaptureBundle.sha256(try project.encoded()), "scalesByShot": ["01": [1.0, 0.4]]
    ])
    let files = try bundle.manifest.files.map { f in
        (path: f.path, role: f.role, data: f.path == "calibration.json" ? wrong : try bundle.data(f.path))
    }
    let changed = try CaptureBundle.write(to: temp.appendingPathComponent("Wrong.lightreference"),
                                          files: files, manifest: bundle.manifest)
    let rerun = try PhotoOptions().compare(project, capture: changed.url)
    let scored = try #require(rerun.report.calibration)
    #expect(!scored.passed && scored.maximumRelativeScaleError > 1)
    #expect(rerun.fitted == fit.fitted && rerun.error == fit.error)
    #expect(rerun.report.layers.map(\.scale) == fit.report.layers.map(\.scale))

    var real = bundle.manifest
    real.clock.source = "ARFrame.timestamp"
    let unverified = try CaptureBundle.write(to: temp.appendingPathComponent("Photo.lightreference"),
                                             files: files, manifest: real)
    var edited = project
    edited["rays"] = 8
    for (options, p, capture) in [(PhotoOptions(width: 32), project, bundle.url),
                                  (PhotoOptions(direct: false), project, bundle.url),
                                  (PhotoOptions(), edited, bundle.url),
                                  (PhotoOptions(), project, unverified.url)] {
        let report = try options.compare(p, capture: capture).report
        #expect(report.calibration == nil && report.status == "exploratory")
        #expect(!report.warnings.isEmpty)
    }
}
