import Foundation
import Metal
import simd

/// One cosine-weighted path segment followed by next-event estimation.
/// Each layer has its own radiance channel triplet so it can be reweighted after training.
/// An explicit rig supplies four float4 values per light: position with its layer index, colour with
/// its kind (0 point, 1 spot, 2 directional), the direction it points along, then the cone scale and offset.
enum Sampler {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Face { float3 a,b,c,color; };
    struct Node { float3 lo,hi; uint first,count,escape,pad; };
    struct Hit { float distance; int face; };
    Hit trace(float3 o,float3 d, float limit, device const Node *nodes, device const Face *faces) {
        float3 inv = 1.0f/select(d,float3(1.e-8f),abs(d)<1.e-8f);
        Hit hit = {limit,-1};
        for (uint i=0; i<nodes[0].escape;) {
            Node box = nodes[i];
            float3 a=(box.lo-o)*inv,b=(box.hi-o)*inv, nearT=min(a,b),farT=max(a,b);
            if (max(0.f,max(nearT.x,max(nearT.y,nearT.z)))>min(hit.distance,min(farT.x,min(farT.y,farT.z)))) {
                i=box.escape;
                continue;
            }
            i++;
            for(uint j=box.first;j<box.first+box.count;j++) {
                Face f=faces[j];
                float3 u=f.b-f.a,v=f.c-f.a,p=cross(d,v);
                float det=dot(u,p);
                if(abs(det)<1e-10f) continue;
                float3 t=o-f.a;
                float s=dot(t,p)/det;
                if(s<0 || s>1)continue;
                float3 q=cross(t,u);
                float w=dot(d,q)/det;
                if(w<0 || s+w>1)continue;
                float distance=dot(v,q)/det;
                if(distance>0.00005f && distance<hit.distance)hit={distance,int(j)};
            }
        }
        return hit;
    }
    kernel void sampleField(device const Node *nodes [[buffer(0)]], device const Face *scene [[buffer(1)]],
        device const Face *queries [[buffer(2)]], device float *output [[buffer(3)]],
        constant uint4 &params [[buffer(4)]], device const float4 *rig [[buffer(5)]],
        uint localID [[thread_position_in_grid]]) {
        uint gid = params.z + localID;
        Face f=queries[gid];
        float3 n=normalize(cross(f.b-f.a,f.c-f.a)), p=(f.a+f.b+f.c)/3.f;
        float3 u=normalize(cross(n,abs(n.y)<.9f ? float3(0,1,0):float3(1,0,0))), v=cross(n,u);
        float3 accum[32]={};
        uint samples=params.x, layers=params.y, rigCount=params.w;
        uint lightCount=rigCount>0 ? rigCount : layers;
        const float pi=3.14159265f;
        for(uint i=0;i<samples;i++) {
            float r2=(i+0.5f)/samples, angle=2*pi*fract(0.61803398875f*i+0.75487766f*(gid%101));
            float3 d=n*sqrt(1-r2)+sqrt(r2)*(u*cos(angle)+v*sin(angle));
            Hit hit=trace(p+0.0001f*n,d,10,nodes,scene);
            if(hit.face<0) continue; // omit direct light
            Face other=scene[hit.face];
            float3 q=p+0.0001f*n+d*hit.distance;
            float3 normal=normalize(cross(other.b-other.a,other.c-other.a));
            if(dot(normal,d)>0)normal=-normal;
            for(uint k=0;k<lightCount;k++) {
                float3 lamp, tint, axis=float3(0);
                float2 cone=float2(0);
                uint slot=k, kind=0;
                if(rigCount>0) {
                    float4 head=rig[4*k], body=rig[4*k+1];
                    lamp=head.xyz;
                    slot=min(uint(head.w),layers-1);
                    tint=body.xyz;
                    kind=uint(body.w);
                    axis=rig[4*k+2].xyz;
                    cone=rig[4*k+3].xy;
                } else {
                    float a=2*pi*float(k)/layers;
                    lamp=float3(.5f+.29f*cos(a),.91f,.48f+.27f*sin(a));
                    tint=(k%2==0)?float3(1,.78,.51):float3(.57,.81,1);
                }
                float3 l;
                float cosine, weight, reach;
                if(kind==2) {
                    // Parallel rays: no position and no distance falloff.
                    l=-axis;
                    cosine=saturate(dot(normal,l));
                    weight=cosine*.34f;
                    reach=10;
                } else {
                    l=lamp-q;
                    float distance=max(.001f,length(l)); l/=distance;
                    cosine=saturate(dot(normal,l));
                    weight=cosine*.34f/(.08f+distance*distance);
                    if(kind==1) {
                        float spot=saturate(-dot(axis,l)*cone.x+cone.y);
                        weight*=spot*spot;
                    }
                    reach=distance-.0002f;
                }
                if(cosine<=0 || weight<=0 || trace(q+normal*.0001f,l,reach,nodes,scene).face>=0)continue;
                accum[slot]+=tint*other.color*weight;
            }
        }
        device float *row=output+gid*(6+3*layers);
        for(int i=0;i<3;i++){row[i]=p[i];row[i+3]=n[i];}
        for(uint k=0;k<layers;k++)for(int c=0;c<3;c++)row[6+3*k+c]=accum[k][c]/samples;
    }
    """

    static func run(_ scene: BakeScene, _ queries: [Triangle], rays: Int, layers: Int,
                    batchLimit: Int = 4096) throws -> [Float] {
        guard !queries.isEmpty, (1...256).contains(rays), (1...32).contains(layers), batchLimit > 0 else {
            throw StudioError("Invalid sample count, ray budget or number of lights.")
        }
        try Task.checkCancellation()
        guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue()
        else { throw StudioError("A Metal device is required for light baking.") }
        let library = try gpu.makeLibrary(source: source, options: nil)
        guard let kernel = library.makeFunction(name: "sampleField") else { throw StudioError("Sampler kernel unavailable.") }
        let pipeline = try gpu.makeComputePipelineState(function: kernel)
        var tree = BVH()
        tree.build(scene.surfaces)
        try Task.checkCancellation()
        let size = queries.count * (6 + 3*layers)
        func buffer<T>(_ values: [T]) throws -> MTLBuffer {
            try values.withUnsafeBytes { b in
                guard let ptr = b.baseAddress, let result = gpu.makeBuffer(bytes: ptr, length: b.count, options: .storageModeShared)
                else { throw StudioError("Could not allocate scene buffer.") }
                return result
            }
        }
        guard let output = gpu.makeBuffer(length: size * 4, options: .storageModeShared) else { throw StudioError("Could not allocate irradiance buffer.") }
        // The shader consumes four aligned float3 values. The mesh node index
        // belongs to authoring and must never change the shader's array stride.
        func geometry(_ tris: [Triangle]) throws -> MTLBuffer {
            let stride = MemoryLayout<V3>.stride
            guard let result = gpu.makeBuffer(length:tris.count*4*stride,options:.storageModeShared) else {
                throw StudioError("Could not allocate triangle storage.")
            }
            let target = result.contents().bindMemory(to:V3.self,capacity:tris.count*4)
            for (i,f) in tris.enumerated() {
                target[i*4] = f.a
                target[i*4+1] = f.b
                target[i*4+2] = f.c
                target[i*4+3] = f.color
            }
            return result
        }
        let nodes = try buffer(tree.nodes), faces = try geometry(tree.faces), samples = try geometry(queries)
        // The kernel always receives a rig buffer. A zero count selects the built-in ring.
        var rig = [SIMD4<Float>](repeating:.zero,count:4)
        if let lights = scene.lights {
            _ = try RigLight.packed(lights,layers:layers)
            rig = lights.flatMap {
                [SIMD4($0.position,Float($0.layer)),SIMD4($0.color,Float($0.kind)),SIMD4($0.direction,0),
                 SIMD4($0.cone.x,$0.cone.y,0,0)]
            }
        }
        let rigBuffer = try buffer(rig), rigCount = scene.lights?.count ?? 0
        // Keep individual submissions short even at the highest ray and layer counts.
        // The global row index also seeds the sample direction, independent of tile boundaries.
        let chunk = min(batchLimit, max(64, 524_288 / (rays * (max(layers,rigCount) + 1))))
        for start in stride(from: 0, to: queries.count, by: chunk) {
            try Task.checkCancellation()
            guard let command = queue.makeCommandBuffer(), let compute = command.makeComputeCommandEncoder()
            else { throw StudioError("Could not submit a Metal sampling batch.") }
            compute.setComputePipelineState(pipeline)
            compute.setBuffer(nodes, offset: 0, index: 0)
            compute.setBuffer(faces, offset: 0, index: 1)
            compute.setBuffer(samples, offset: 0, index: 2)
            compute.setBuffer(output, offset: 0, index: 3)
            var params = SIMD4<UInt32>(UInt32(rays), UInt32(layers), UInt32(start), UInt32(rigCount))
            compute.setBytes(&params, length: MemoryLayout.size(ofValue: params), index: 4)
            compute.setBuffer(rigBuffer, offset: 0, index: 5)
            compute.dispatchThreads(MTLSize(width: min(chunk, queries.count-start),height: 1,depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth,height: 1,depth: 1))
            compute.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            guard command.status == .completed else { throw StudioError("Incomplete irradiance batch.") }
        }
        try Task.checkCancellation()
        let rows = Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: Float.self), count: size))
        guard rows.allSatisfy(\.isFinite) else { throw StudioError("Nonfinite result in irradiance sample.") }
        return rows
    }
}
