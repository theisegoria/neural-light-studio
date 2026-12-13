#include <metal_stdlib>
using namespace metal;

// Validate the file on the CPU with nl_validate before dispatching.
struct NLHeader {
    uint magic, version, side, layers;
    packed_float3 origin;
    float extent;
    uint gridBytes, weightCount, reserved[6];
};

template<int width>
inline float nlight_row(device const float* w, thread const float* x) {
    float v=w[width];
    #pragma clang loop unroll(full)
    for (int i=0;i<width;i++) v+=w[i]*x[i];
    return v;
}

template<int width>
inline void nlight_hidden(device const float* w, thread const float* x, thread float* y) {
    #pragma clang loop unroll_count(8)
    for (int j=0;j<32;j+=4) {
        constexpr int r=width+1;
        device const float* z=w+r*j;
        float4 acc=float4(z[width],z[width+r],z[width+r*2],z[width+r*3]);
        #pragma clang loop unroll(full)
        for (int i=0; i<width; i++) acc+=x[i]*float4(z[i],z[i+r],z[i+r*2],z[i+r*3]);
        acc=select(acc,acc*0.05f,acc<0);
        y[j]=acc.x; y[j+1]=acc.y; y[j+2]=acc.z; y[j+3]=acc.w;
    }
}

inline float3 nlight_decode(device const uchar* data, float3 position, float3 n, constant float* gains) {
    device const NLHeader& h=*reinterpret_cast<device const NLHeader*>(data);
    float3 p=(position-float3(h.origin))/h.extent;
    float x[39]={},a[32],b[32];
    device const uchar* g=data+64;
    for(uint level=0;level<3;level++) {
        uint r=h.side>>level;
        float3 location=saturate(p)*r;
        uint3 base=min(uint3(location),uint3(r-1));
        float3 f=location-float3(base);
        float4 lo=0, hi=0;
        #pragma clang loop unroll(full)
        for(uint i=0;i<8;i++) {
            uint3 d=uint3(i&1,(i>>1)&1,i>>2);
            float3 t=select(1-f,f,d!=0);
            uint3 corner=base+d;
            uint offset=8*(corner.x+(r+1)*(corner.y+(r+1)*corner.z));
            float weight=t.x*t.y*t.z;
            device const packed_uchar4* cell=reinterpret_cast<device const packed_uchar4*>(g+offset);
            lo+=weight*(float4(uchar4(cell[0]))/127.5f-1);
            hi+=weight*(float4(uchar4(cell[1]))/127.5f-1);
        }
        for (int j=0;j<4;j++) {
            x[8*level+j]=lo[j];
            x[8*level+4+j]=hi[j];
        }
        g+=8*(r+1)*(r+1)*(r+1);
    }
    x[24]=1; x[25]=n.x; x[26]=n.y; x[27]=n.z;
    x[28]=n.x*n.y; x[29]=n.y*n.z; x[30]=3*n.z*n.z-1; x[31]=n.z*n.x; x[32]=n.x*n.x-n.y*n.y;
    for(int i=0;i<3;i++){x[33+i*2]=sin(6.2831853f*p[i]);x[34+i*2]=cos(6.2831853f*p[i]);}
    device const float* w=reinterpret_cast<device const float*>(g);
    nlight_hidden<39>(w,x,a);
    nlight_hidden<32>(w+1280,a,b);
    float3 rgb=0;
    for(uint i=0;i<h.layers;i++) {
        device const float* layer=w+2336+99*i;
        float3 y=float3(nlight_row<32>(layer,b),nlight_row<32>(layer+33,b),nlight_row<32>(layer+66,b));
        rgb+=gains[i]*max(float3(0),exp(y)-1);
    }
    return rgb;
}

kernel void decodeSamples(device const uchar* data [[buffer(0)]],device const float3* points [[buffer(1)]],
                           constant float* gains [[buffer(2)]],device float3* results [[buffer(3)]],
                           uint i [[thread_position_in_grid]]) {
    results[i]=nlight_decode(data,points[2*i],points[2*i+1],gains);
}

// Prepare and validate the endpoint once with nl_prepare_door on the host.
inline float3 nlight_door(device const uchar* base, device const uchar* prepared,
                         device const uchar* patch, float weight, float3 p, float3 n,
                         constant float* gains) {
    device const NLHeader& h=*reinterpret_cast<device const NLHeader*>(base);
    float3 q=(p-float3(h.origin))/h.extent;
    if (!(weight>0) || !all(q>=0) || !all(q<=1)) return nlight_decode(base,p,n,gains);
    uint3 c=min(uint3(q*h.side),uint3(h.side-1));
    uint id=c.x+h.side*(c.y+h.side*c.z);
    if (!(patch[40+(id>>3)] & (1u<<(id&7)))) return nlight_decode(base,p,n,gains);
    float3 lit=nlight_decode(prepared,p,n,gains);
    if (weight>=1) return lit;
    return mix(nlight_decode(base,p,n,gains),lit,weight);
}

kernel void decodeDoorSamples(device const uchar* base [[buffer(0)]],device const float3* points [[buffer(1)]],
                              constant float* gains [[buffer(2)]],device float3* results [[buffer(3)]],
                              device const uchar* prepared [[buffer(4)]],device const uchar* patch [[buffer(5)]],
                              constant float& weight [[buffer(6)]],uint i [[thread_position_in_grid]]) {
    results[i]=nlight_door(base,prepared,patch,weight,points[2*i],points[2*i+1],gains);
}
