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

inline device const float* nlight_hidden_state(device const uchar* data, float3 position, float3 n, thread float *b) {
    device const NLHeader& h=*reinterpret_cast<device const NLHeader*>(data);
    float3 p=(position-float3(h.origin))/h.extent;
    float x[39]={},a[32];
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
    return w+2336;
}

inline float3 nlight_decode(device const uchar* data, float3 position, float3 n, constant float* gains) {
    device const NLHeader& h=*reinterpret_cast<device const NLHeader*>(data);
    float b[32];
    device const float* w=nlight_hidden_state(data,position,n,b);
    float3 rgb=0;
    for(uint i=0;i<h.layers;i++) {
        device const float* layer=w+99*i;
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

// Optional NLRC v1/v2. Validate and bind only with the matching field.
inline void nlight_correct(device const NLHeader& h,device const uchar* data,
        device const uchar* extra,constant float* weights,float3 q,float3 n,uint cell,
        thread float3* layers) {
    const bool v2=reinterpret_cast<device const uint*>(extra)[1]==2;
    uint active[3],selected=0;
    for(uint k=0;k<h.reserved[1];k++) {
        if(!(weights[k]>0)) continue;
        device const uint* row=reinterpret_cast<device const uint*>(data+h.reserved[0]+144*k);
        if(!row[3]) continue;
        if(selected==(v2 ? 3u:2u)) return;
        active[selected++]=k;
    }
    if(!selected) return;
    uint a=0;
    if(abs(n.y)>abs(n.x)) a=1;
    if(abs(n.z)>abs(n[a])) a=2;
    uint3 uv=min(uint3(q*4),uint3(3));
    uint key=16*(2*a+uint(n[a]<0))+uv[(a+1)%3]+4*uv[(a+2)%3];
    if(v2 && q[a]>=0.25f && q[a]<0.75f) key+=96;
    uint rows=reinterpret_cast<device const uint*>(extra)[3], stride=1+3*h.layers;
    device const uchar* entry=extra+32;
    for(uint r=0;r<rows;r++) {
        device const uint* row=reinterpret_cast<device const uint*>(entry);
        uint i=row[0],j=row[1],third=v2 ? row[2]:j,bins=row[v2 ? 3:2];
        float scale=as_type<float>(row[v2 ? 4:3]);
        device const uchar* values=entry+(v2 ? 20:16);
        entry=values+((bins*stride+3u)&~3u);
        float weight=i==j ? 4*weights[i]*(1-weights[i]) : weights[i]*weights[j];
        if(j!=third) weight*=weights[third];
        if(!(weight>0)) continue;
        device const uint* left=reinterpret_cast<device const uint*>(data+h.reserved[0]+144*i);
        device const uint* right=reinterpret_cast<device const uint*>(data+h.reserved[0]+144*j);
        if(!(data[left[2]+40+(cell>>3)] & data[right[2]+40+(cell>>3)] & (1u<<(cell&7)))) continue;
        uint mask=left[4]&right[4];
        if(j!=third) {
            device const uint* back=reinterpret_cast<device const uint*>(data+h.reserved[0]+144*third);
            if(!(data[back[2]+40+(cell>>3)] & (1u<<(cell&7)))) continue;
            mask&=back[4];
        }
        uint lo=0,hi=bins;
        while(lo<hi) {
            uint mid=(lo+hi)/2;
            if(values[mid*stride]<key) lo=mid+1; else hi=mid;
        }
        if(lo==bins || values[lo*stride]!=key) continue;
        uint fade[3]={0};
        if(j==third) for(uint t=0;t<selected;t++) {
            uint other=active[t];
            if(i==j ? other<=i : (other==i || other==j)) continue;
            device const uint* replacement=reinterpret_cast<device const uint*>(data+h.reserved[0]+144*other);
            if(data[replacement[2]+40+(cell>>3)] & (1u<<(cell&7))) fade[t]=replacement[4];
        }
        device const char* v=reinterpret_cast<device const char*>(values+lo*stride+1);
        for(uint k=0;k<h.layers;k++) if(mask&(1u<<k)) {
            float factor=scale*weight;
            for(uint t=0;t<selected;t++) if(fade[t]&(1u<<k)) factor*=1-weights[active[t]];
            layers[k]+=factor*float3(v[3*k],v[3*k+1],v[3*k+2]);
        }
    }
    for(uint k=0;k<h.layers;k++) layers[k]=max(float3(0),layers[k]);
}

inline float3 nlight_state_color(device const uchar* data,device const float3* points,
                                constant float* gains,device const uchar* fields,
                                constant float* weights,device const uchar* extra,uint i) {
    device const NLHeader& h=*reinterpret_cast<device const NLHeader*>(data);
    float3 p=points[2*i], n=points[2*i+1], q=(p-float3(h.origin))/h.extent;
    if(!all(q>=0) || !all(q<=1)) return nlight_decode(fields,p,n,gains);
    uint3 c=min(uint3(q*h.side),uint3(h.side-1));
    uint cell=c.x+h.side*(c.y+h.side*c.z);
    float3 layers[32];
    uint first=0, last=0, fullMask=0xffffffffu>>(32-h.layers);
    for(uint k=h.reserved[1];k>0;k--) {
        if(!(weights[k-1]>0)) continue;
        device const uint* row=reinterpret_cast<device const uint*>(data+h.reserved[0]+144*(k-1));
        if(!row[3] || !(data[row[2]+40+(cell>>3)] & (1u<<(cell&7)))) continue;
        if(!last) last=k;
        if(weights[k-1]==1 && row[4]==fullMask) { first=k; break; }
    }
    if(first==last && !extra) return nlight_decode(fields+first*h.reserved[0],p,n,gains);
    for(uint k=first;k<=last;k++) {
        float amount=1;
        uint mask=~0u;
        if(k!=first) {
            amount=weights[k-1];
            if(!(amount>0)) continue;
            device const uint* row=reinterpret_cast<device const uint*>(data+h.reserved[0]+144*(k-1));
            if(!row[3] || !(data[row[2]+40+(cell>>3)] & (1u<<(cell&7)))) continue;
            mask=row[4];
        }
        float hidden[32];
        device const float* head=nlight_hidden_state(fields+k*h.reserved[0],p,n,hidden);
        for(uint j=0;j<h.layers;j++) if(mask&(1u<<j)) {
            device const float* w=head+99*j;
            float3 y=float3(nlight_row<32>(w,hidden),nlight_row<32>(w+33,hidden),nlight_row<32>(w+66,hidden));
            float3 value=max(float3(0),exp(y)-1);
            layers[j]=amount==1 ? value : mix(layers[j],value,amount);
        }
    }
    if(extra) nlight_correct(h,data,extra,weights,q,n,cell,layers);
    float3 sum=0;
    for(uint j=0;j<h.layers;j++) sum+=layers[j]*gains[j];
    return sum;
}

// The CPU validates the 144-byte table, cell maps, weights and prepared slots.
kernel void decodeStateSamples(device const uchar* data [[buffer(0)]],device const float3* points [[buffer(1)]],
                               constant float* gains [[buffer(2)]],device float3* results [[buffer(3)]],
                               device const uchar* fields [[buffer(4)]],constant float* weights [[buffer(5)]],
                               uint i [[thread_position_in_grid]]) {
    results[i]=nlight_state_color(data,points,gains,fields,weights,nullptr,i);
}

kernel void decodeCorrectedStateSamples(device const uchar* data [[buffer(0)]],device const float3* points [[buffer(1)]],
                               constant float* gains [[buffer(2)]],device float3* results [[buffer(3)]],
                               device const uchar* fields [[buffer(4)]],constant float* weights [[buffer(5)]],
                               device const uchar* extra [[buffer(6)]],uint i [[thread_position_in_grid]]) {
    results[i]=nlight_state_color(data,points,gains,fields,weights,extra,i);
}

// NLPG v1. Validate on the CPU with nl_probe_validate. Use the same bindings
// and world-space inputs as decodeSamples. Both precisions are read in place.
struct NLProbeHeader {
    uint magic,version,nx,ny,nz,layers,bands,visibility,scalars,wide;
    packed_float3 origin;
    float extent;
    uint bytes,checksum;
};
inline float nlight_plane(device const uchar *payload,uint wide,uint index) {
    if(index<wide) return reinterpret_cast<device const float*>(payload)[index];
    return float(reinterpret_cast<device const half*>(payload)[wide+index]);
}
kernel void decodeProbeSamples(device const uchar* data [[buffer(0)]],
                               device const float3* points [[buffer(1)]],
                               constant float* gains [[buffer(2)]],
                               device float3* results [[buffer(3)]],
                               uint i [[thread_position_in_grid]]) {
    device const NLProbeHeader& h=*reinterpret_cast<device const NLProbeHeader*>(data);
    device const uchar* payload=data+64;
    uint3 shape=uint3(h.nx,h.ny,h.nz);
    float3 p=saturate((points[2*i]-float3(h.origin))/h.extent),n=points[2*i+1];
    float3 q=clamp(p*float3(shape)-.5f,0.f,float3(shape-1));
    uint3 base=uint3(q);
    float3 f=q-float3(base);
    uint cells=h.nx*h.ny*h.nz;
    float basis[9]={1,n.x,n.y,n.z,n.x*n.y,n.y*n.z,3*n.z*n.z-1,n.x*n.z,n.x*n.x-n.y*n.y};
    float3 rgb=0;
    float total=0;
    for (uint v=0;v<8;v++) {
        uint3 delta=uint3(v&1,(v>>1)&1,(v>>2)&1),c=base+delta;
        float3 w=select(1-f,f,delta!=0);
        float weight=w.x*w.y*w.z;
        if (weight<=0 || any(c>=shape)) continue;
        uint index=c.x+h.nx*(c.y+h.ny*c.z);
        if (h.visibility) {
            float3 mean;
            for(uint a=0;a<3;a++) mean[a]=nlight_plane(payload,h.wide,index+a*cells);
            weight*=exp(-8.f*h.ny*abs(dot(p-mean,n)));
        }
        for (uint k=0;k<h.layers;k++) {
            float3 value=0;
            uint id=(h.visibility+k)*3*cells+index;
            for(uint b=0;b<h.bands;b++,id+=h.layers*3*cells) {
                for(uint a=0;a<3;a++) value[a]+=basis[b]*nlight_plane(payload,h.wide,id+a*cells);
            }
            rgb+=max(0.f,value)*weight*gains[k];
        }
        total+=weight;
    }
    results[i]=rgb/max(1e-8f,total);
}
