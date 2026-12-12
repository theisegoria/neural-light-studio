#include <metal_stdlib>
using namespace metal;

// Validate the file on the CPU with nl_validate before dispatching.
struct NLHeader {
    uint magic, version, side, layers;
    packed_float3 origin;
    float extent;
    uint gridBytes, weightCount, reserved[6];
};

inline void nlight_dense(device const float* w, int width, int count,
                         thread const float* x, thread float* y, bool activation) {
    for(int j=0;j<count;j++) {
        float v=w[width];
        for(int i=0;i<width;i++) v+=w[i]*x[i];
        y[j]=activation && v<0 ? v*0.05f:v;
        w+=width+1;
    }
}

inline float3 nlight_decode(device const uchar* data, float3 position, float3 n, constant float* gains) {
    device const NLHeader& h=*reinterpret_cast<device const NLHeader*>(data);
    float3 p=(position-float3(h.origin))/h.extent;
    float x[39]={},a[32],b[32],out[24];
    device const uchar* g=data+64;
    for(uint level=0;level<3;level++) {
        uint r=h.side>>level;
        float3 location=saturate(p)*r;
        uint3 base=min(uint3(location),uint3(r-1));
        float3 f=location-float3(base);
        for(uint i=0;i<8;i++) {
            uint3 d=uint3(i&1,(i>>1)&1,i>>2);
            float3 t=select(1-f,f,d!=0);
            uint3 corner=base+d;
            uint offset=8*(corner.x+(r+1)*(corner.y+(r+1)*corner.z));
            for(int j=0;j<8;j++) x[8*level+j]+=t.x*t.y*t.z*(float(g[offset+j])/127.5f-1);
        }
        g+=8*(r+1)*(r+1)*(r+1);
    }
    x[24]=1; x[25]=n.x; x[26]=n.y; x[27]=n.z;
    x[28]=n.x*n.y; x[29]=n.y*n.z; x[30]=3*n.z*n.z-1; x[31]=n.z*n.x; x[32]=n.x*n.x-n.y*n.y;
    for(int i=0;i<3;i++){x[33+i*2]=sin(6.2831853f*p[i]);x[34+i*2]=cos(6.2831853f*p[i]);}
    device const float* w=reinterpret_cast<device const float*>(g);
    nlight_dense(w,39,32,x,a,true);
    nlight_dense(w+1280,32,32,a,b,true);
    nlight_dense(w+2336,32,h.layers*3,b,out,false);
    float3 rgb=0;
    for(uint i=0;i<h.layers;i++) {
        float3 y=float3(out[i*3],out[i*3+1],out[i*3+2]);
        rgb+=gains[i]*max(float3(0),exp(y)-1);
    }
    return rgb;
}

kernel void decodeSamples(device const uchar* data [[buffer(0)]],device const float3* points [[buffer(1)]],
                           constant float* gains [[buffer(2)]],device float3* results [[buffer(3)]],
                           uint i [[thread_position_in_grid]]) {
    results[i]=nlight_decode(data,points[2*i],points[2*i+1],gains);
}
