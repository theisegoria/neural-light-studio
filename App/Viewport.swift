import MetalKit
import SwiftUI
import StudioKit

struct Camera: Equatable {
    var yaw = Studio.yaw
    var pitch = Studio.pitch
    var zoom = 1.0
}

struct Viewport: NSViewRepresentable {
    struct Wipe {
        let right: Mesh
        let revision: Int
        let fraction: Double
    }

    let mesh: Mesh
    let revision: Int
    let camera: Camera
    var unlit = false
    var comparison: Wipe? = nil
    let onError: @MainActor (String) -> Void

    func makeCoordinator() -> Renderer { Renderer() }
    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColorMake(0.009, 0.013, 0.022, 1)
        do {
            try context.coordinator.prepare(view, unlit: unlit, comparing: comparison != nil)
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in onError(message) }
        }
        return view
    }
    func updateNSView(_ view: MTKView, context: Context) {
        do {
            try context.coordinator.update(mesh, revision: revision, camera: camera, comparison: comparison, in: view)
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in onError(message) }
        }
    }
}

@MainActor final class Renderer: NSObject, MTKViewDelegate {
    private var camera = Camera()
    private var revision = -1
    private var rightRevision: Int?
    private var fraction: Double?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var vertices: MTLBuffer?
    private var rightVertices: MTLBuffer?
    private var depthState: MTLDepthStencilState?
    private var count = 0

    func prepare(_ view: MTKView, multisample: Bool = true, unlit: Bool = false, comparing: Bool = false) throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
              let library = gpu.makeDefaultLibrary() else { throw StudioError("Metal is unavailable on this Mac.") }
        self.queue = queue
        view.device = gpu
        view.sampleCount = multisample && gpu.supportsTextureSampleCount(4) ? 4 : 1
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: comparing ? "comparisonVertex" : "sceneVertex")
        desc.fragmentFunction = library.makeFunction(name: comparing ? "comparisonFragment" :
            (unlit ? "inspectionFragment" : "sceneFragment"))
        desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
        desc.depthAttachmentPixelFormat = view.depthStencilPixelFormat
        desc.rasterSampleCount = view.sampleCount
        pipeline = try gpu.makeRenderPipelineState(descriptor: desc)
        let z = MTLDepthStencilDescriptor()
        z.depthCompareFunction = .less
        z.isDepthWriteEnabled = true
        depthState = gpu.makeDepthStencilState(descriptor: z)
        if multisample { view.delegate = self }
    }

    func update(_ mesh: Mesh, revision: Int, camera: Camera, comparison: Viewport.Wipe?, in view: MTKView) throws {
        guard self.revision != revision || rightRevision != comparison?.revision ||
                self.camera != camera || fraction != comparison?.fraction else { return }
        guard comparison == nil || comparison?.right.vertices.count == mesh.vertices.count else {
            throw StudioError(String(localized: "The comparison surfaces have different vertex counts."))
        }
        // Keep both buffers when moving the wipe or orbiting, and reuse either
        // side when the user selects one method or swaps the two methods.
        func buffer(_ source: Mesh, _ key: Int) throws -> MTLBuffer? {
            if self.revision == key { return vertices }
            if rightRevision == key { return rightVertices }
            guard !source.vertices.isEmpty else { return nil }
            let result = source.vertices.withUnsafeBytes { bytes in
                view.device?.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
            }
            guard let result else { throw StudioError(String(localized: "Could not allocate the preview geometry.")) }
            return result
        }
        let primary = try buffer(mesh, revision)
        let secondary: MTLBuffer?
        if let comparison, comparison.revision != revision {
            secondary = try buffer(comparison.right, comparison.revision)
        } else {
            secondary = comparison == nil ? nil : primary
        }
        vertices = primary
        rightVertices = secondary
        self.revision = revision
        rightRevision = comparison?.revision
        fraction = comparison?.fraction
        self.camera = camera
        count = mesh.vertices.count
        view.needsDisplay = true
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.needsDisplay = true }
    func draw(in view: MTKView) {
        let size = view.drawableSize
        guard size.width > 0, size.height > 0, let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encode(encoder, aspect: Float(size.width / size.height), width: drawable.texture.width)
        command.present(drawable)
        command.commit()
    }

    private func encode(_ encoder: MTLRenderCommandEncoder, aspect: Float, width: Int) {
        if let vertices, let pipeline, count > 0 {
            var uniforms = SIMD4<Float>(Float(camera.yaw), Float(camera.pitch), Float(camera.zoom), aspect)
            encoder.setRenderPipelineState(pipeline)
            encoder.setDepthStencilState(depthState)
            encoder.setVertexBuffer(vertices, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            if let rightVertices, let fraction {
                var divider = Float((Double(width) * fraction).rounded())
                encoder.setVertexBuffer(rightVertices, offset: 0, index: 2)
                encoder.setFragmentBytes(&divider, length: MemoryLayout<Float>.stride, index: 0)
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
        }
        encoder.endEncoding()
    }

    // test.sh checks the Debug app and release.sh the app inside the disk image.
    // A background -g launch may never acquire a drawable. Exercise the same vertex buffer,
    // shaders and encoding path in a texture and inspect its contents after GPU completion.
    static func verifySample(_ snapshot: Project) {
        guard let receipt = ProcessInfo.processInfo.environment["STUDIO_SMOKE_RESULT"] else { return }
        let sample = URL(fileURLWithPath: receipt).deletingLastPathComponent().appendingPathComponent("Sample.nlightproject")
        let result: String
        do {
            let expected = try Project.read(Data(contentsOf: sample))
            guard expected == snapshot else { return }
            let preview = try Engine.preview(snapshot, mode: 0, time: 0.25)
            let renderer = Renderer()
            let triangles = try renderer.verify(preview.mesh)
            guard let url = Bundle.main.url(forResource:"Shutters",withExtension:Studio.projectExtension) else {
                throw StudioError("Missing geometry example")
            }
            let states = try GeometryBake(Project.read(Data(contentsOf:url)),study:false)
            let frame = try states.preview(weights:[1,0,0.5,0])
            guard let mesh = frame.surfaces.first else { throw StudioError("Missing geometry frame") }
            let stateRenderer = Renderer()
            let moving = try stateRenderer.verify(mesh)
            result = "Sample: Metal frame completed (\(triangles) triangles, offscreen pixel check)\n" +
                "Shutters: Metal frame completed (\(moving) triangles, door open and shutter half raised)\n"
        } catch {
            result = "Sample failed: \(error.localizedDescription)\n"
        }
        try? String(ProcessInfo.processInfo.processIdentifier).write(toFile: receipt + ".pid", atomically: true, encoding: .utf8)
        try? result.write(toFile: receipt, atomically: true, encoding: .utf8)
        // The script started this process for the copied sample only. AppKit can
        // defer quit requests made during document loading indefinitely.
        exit(result.hasPrefix("Sample: Metal frame completed") ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    private func verify(_ mesh: Mesh) throws -> Int {
        let view = MTKView()
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        try prepare(view, multisample: false)
        try update(mesh, revision: 0, camera: Camera(), comparison: nil, in: view)
        let size = 512
        func target(_ format: MTLPixelFormat, _ storage: MTLStorageMode) throws -> MTLTexture {
            let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size, height: size, mipmapped: false)
            spec.storageMode = storage
            spec.usage = .renderTarget
            guard let texture = view.device?.makeTexture(descriptor: spec) else {
                throw StudioError("Could not allocate the Metal test target.")
            }
            return texture
        }
        let color = try target(view.colorPixelFormat, .shared)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try target(.depth32Float, .private)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard count > 0, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            throw StudioError("Could not encode the Metal test frame.")
        }
        encode(encoder, aspect: 1, width: size)
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { throw StudioError("GPU completion failed.") }
        var pixels = [UInt32](repeating: 0, count: size*size)
        pixels.withUnsafeMutableBytes { dst in
            color.getBytes(dst.baseAddress!, bytesPerRow: 4*size, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        }
        guard pixels.filter({ $0 & 0xffffff != 0 }).count > 1000 else {
            throw StudioError("The scene did not cover enough pixels.")
        }
        return count / 3
    }
}
