#include <metal_stdlib>
using namespace metal;
struct Vertex { float3 position, normal, color; };
struct Surface { float4 position [[position]]; float3 normal, color; };

float3 rotateScene(float3 p, float4 camera) {
    float s = sin(camera.x), c = cos(camera.x);
    float3 q = float3(c*p.x+s*p.z, p.y, -s*p.x+c*p.z);
    s = sin(camera.y); c = cos(camera.y);
    return float3(q.x, c*q.y-s*q.z, s*q.y+c*q.z);
}

float4 projectScene(float3 point, float4 camera) {
    float3 pos = rotateScene(point, camera);
    float scale = min(0.78f, 0.61f * camera.w) * camera.z;
    float w = 1.0f - 0.105f * pos.z;
    return float4(pos.x * scale / camera.w, pos.y * scale, 0.5f - 0.18f*pos.z, w);
}

vertex Surface sceneVertex(const device Vertex *vertices [[buffer(0)]], constant float4 &camera [[buffer(1)]],
                          uint index [[vertex_id]]) {
    Vertex in = vertices[index];
    return { projectScene(in.position, camera), rotateScene(in.normal, camera), in.color };
}

// Every method uses the same triangle order, including optional leak markers.
// Select the measured colour in drawable pixels after a single projection.
struct ComparisonSurface { float4 position [[position]]; float3 leftColor, rightColor; };

vertex ComparisonSurface comparisonVertex(const device Vertex *left [[buffer(0)]],
                                           constant float4 &camera [[buffer(1)]],
                                           const device Vertex *right [[buffer(2)]],
                                           uint index [[vertex_id]]) {
    return { projectScene(left[index].position, camera), left[index].color, right[index].color };
}

fragment float4 comparisonFragment(ComparisonSurface in [[stage_in]], constant float &divider [[buffer(0)]]) {
    return float4(max(in.position.x < divider ? in.leftColor : in.rightColor, 0.0f), 1);
}

// Keep the measured colour independent of the orbit camera and normal.
fragment float4 inspectionFragment(Surface in [[stage_in]]) {
    // Let the user look through the near wall of an enclosed room.
    if (in.normal.z <= 0.0f) discard_fragment();
    return float4(max(in.color, 0.0f), 1);
}

fragment float4 sceneFragment(Surface in [[stage_in]]) {
    float3 n = normalize(in.normal);
    if (n.z < 0) n = -n;
    float3 l = normalize(float3(-0.4, 0.75, 0.55));
    float diffuse = 0.48f + 0.54f * saturate(dot(n,l));
    float spec = 0.11f * pow(saturate(dot(n, normalize(l + float3(0,0,1)))), 30.0f);
    return float4(max(in.color,0.0f) * diffuse + spec,1);
}
