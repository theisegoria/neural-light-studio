#ifndef NLIGHT_DECODER_H
#define NLIGHT_DECODER_H
#include <stdint.h>
#include <stddef.h>
#include <math.h>
#include <string.h>
#ifdef __cplusplus
extern "C" {
#endif

/* Read from aligned little-endian storage. Positions in metres, unit normals. */
typedef struct {
    uint32_t magic, version, side, layers;
    float origin[3], extent;
    uint32_t grid_bytes, weight_count;
    uint32_t reserved[6];
} NLHeader;
typedef char NLHeaderHas64Bytes[sizeof(NLHeader) == 64 ? 1 : -1];

/* Shared by the authoring kit and the host. The key count is a count of pairs.
   Callers validate increasing key times and gains in [0, 3] when loading a file. */
static inline float nl_gain(uint32_t kind, float time, float gain, float rate, float depth,
                            float duration, uint32_t seed, const float *keys, uint32_t count) {
    if (!isfinite(time) || !isfinite(gain) || time < 0 || gain < 0 || gain > 3) return 0;
    if (kind == 0) return gain;
    if (kind == 4) {
        if (!keys || !count || count > 1048576) return 0;
        if (time <= keys[0]) return keys[1];
        if (time >= keys[2*count-2]) return keys[2*count-1];
        uint32_t lo=0, hi=count-1;
        while (hi-lo > 1) {
            uint32_t mid=(hi+lo)/2;
            if (keys[2*mid] <= time) lo=mid;
            else hi=mid;
        }
        float span=keys[2*hi]-keys[2*lo];
        if (!(span > 0)) return 0;
        float t=(time-keys[2*lo])/span;
        return keys[2*lo+1]+t*(keys[2*hi+1]-keys[2*lo+1]);
    }
    if ((kind == 2 || kind == 3) && (!isfinite(duration) || duration <= 0)) return 0;
    if (kind == 3) return gain*fminf(1,time/duration);
    if (kind == 2 && time >= duration) return 0;
    if ((kind != 1 && kind != 2) || !(rate > 0) || !isfinite(rate) ||
        !(depth >= 0 && depth <= 1)) return 0;
    uint32_t x=seed+(uint32_t)fmod((double)time*rate,4294967296.0)+0x9e3779b9u;
    x^=x>>16; x*=0x7feb352du; x^=x>>15; x*=0x846ca68bu; x^=x>>16;
    return gain*(1-depth*((float)(x>>8)/16777216.f));
}

static inline size_t nl_grid_bytes(unsigned r) {
    size_t total=0;
    for(int l=0;l<3;l++,r>>=1) total+=8*(r+1)*(r+1)*(r+1);
    return total;
}
static inline unsigned nl_weights(unsigned layers) { return 40*32+33*32+33*layers*3; }
static inline int nl_validate(const void *data, size_t size) {
    NLHeader h;
    if(!data || size<64 || ((uintptr_t)data & 3)) return 0;
    memcpy(&h,data,64);
    if(h.magic!=0x54474c4eu || h.version!=(h.layers<=8?1u:2u) || h.side<4 || h.side>128 || (h.side&(h.side-1)) ||
       !h.layers || h.layers>32 || !(h.extent>0) || !isfinite(h.extent)) return 0;
    for(int i=0;i<3;i++) if(!isfinite(h.origin[i])) return 0;
    return h.grid_bytes==nl_grid_bytes(h.side) && h.weight_count==nl_weights(h.layers) &&
           size==64+h.grid_bytes+4*h.weight_count;
}
static inline void nl_corners(unsigned r, const float *p, unsigned *id, float *weight) {
    unsigned base[3]; float frac[3];
    for(int i=0;i<3;++i) {
        float x=fminf(1,fmaxf(0,p[i]))*r;
        base[i]=x>=r ? r-1 : (unsigned)x;
        frac[i]=x-base[i];
    }
    for(int i=0;i<8;i++){
        unsigned x=i&1, y=(i>>1)&1, z=i>>2;
        id[i]=8*(base[0]+x+(r+1)*(base[1]+y+(r+1)*(base[2]+z)));
        weight[i]=(x?frac[0]:1-frac[0])*(y?frac[1]:1-frac[1])*(z?frac[2]:1-frac[2]);
    }
}
static inline void nl_features(const float *p,const float *n,float *x) {
    x[24]=1;
    x[25]=n[0]; x[26]=n[1]; x[27]=n[2];
    x[28]=n[0]*n[1]; x[29]=n[1]*n[2]; x[30]=3*n[2]*n[2]-1;
    x[31]=n[2]*n[0]; x[32]=n[0]*n[0]-n[1]*n[1];
    for(int i=0;i<3;i++) {x[33+i*2]=sinf(6.2831853f*p[i]);x[34+i*2]=cosf(6.2831853f*p[i]);}
}
static inline void nl_dense(const float *w,int a,int b,const float *x,float *y,int relu) {
    for(int j=0;j<b;j++,w+=a+1){
        float v=w[a];
        for(int i=0;i<a;i++) v+=w[i]*x[i];
        y[j]=relu && v<0 ? v*0.05f:v;
    }
}
/* Call nl_validate once before using the field. A null gains array enables all lights. */
static inline void nl_decode(const void *data,const float *position,const float *normal,const float *gains,float *rgb) {
    NLHeader h; memcpy(&h,data,64);
    const unsigned char *g=(const unsigned char*)data+64;
    float p[3],x[39]={0},a[32],b[32],out[96];
    for(int i=0;i<3;i++) p[i]=(position[i]-h.origin[i])/h.extent;
    for(unsigned l=0;l<3;l++) {
        unsigned r=h.side>>l, id[8]; float wt[8];
        nl_corners(r,p,id,wt);
        for(int c=0;c<8;c++)for(int i=0;i<8;i++) x[l*8+c]+=wt[i]*((float)g[id[i]+c]/127.5f-1);
        g+=8*(r+1)*(r+1)*(r+1);
    }
    nl_features(p,normal,x);
    const float *w=(const float*)g;
    nl_dense(w,39,32,x,a,1);nl_dense(w+1280,32,32,a,b,1);nl_dense(w+2336,32,h.layers*3,b,out,0);
    for(int c=0;c<3;c++) {
        rgb[c]=0;
        for(unsigned k=0;k<h.layers;k++) {
            /* Round each channel before accumulation, as in an isolated layer decode.
               Fusing this product with the sum changes the last bit of the mix. */
#if defined(__clang__)
            #pragma clang fp contract(off)
            const float layer = (gains ? gains[k] : 1) * fmaxf(0, expm1f(out[3*k+c]));
#else
            volatile float layer = (gains ? gains[k] : 1) * fmaxf(0, expm1f(out[3*k+c]));
#endif
            rgb[c] += layer;
        }
    }
}

/* NLP1 is an optional single-variant sidecar. A cell bitset gates the effect;
   a node bitset identifies the following tightly packed 8-byte replacements.
   All addressing is derived from the validated field. See NLIGHT_FORMAT.md. */
static inline uint32_t nl_fingerprint(const void *bytes, size_t size) {
    const uint8_t *p=(const uint8_t*)bytes;
    uint32_t h=2166136261u;
    for(size_t i=0;i<size;i++) h=(h^p[i])*16777619u;
    return h;
}
static inline int nl_enabled(const uint8_t *bits, unsigned i) {
    return (bits[i>>3]>>(i&7))&1;
}
/* Validate before writing. The caller supplies distinct, 4-byte aligned output
   storage of fieldSize bytes. Use weight=1 for normal decoded-output blending.
   Fractional weights implement experimental requantized latent blending. */
static inline int nl_prepare_door(const void *base, size_t fieldSize,
        const void *patch, size_t patchSize, float weight, void *out, size_t capacity) {
    if(!nl_validate(base,fieldSize) || !patch || patchSize<40 || !out ||
       ((uintptr_t)out&3) || out==base || out==patch || capacity<fieldSize ||
       !(weight>=0 && weight<=1)) return 0;
    NLHeader h; memcpy(&h,base,64);
    uint32_t t[10]; memcpy(t,patch,40);
    unsigned cells=h.side*h.side*h.side, nodes=h.grid_bytes/8;
    unsigned offset=40+cells/8+(nodes+7)/8;
    if(t[0]!=0x31504c4eu || t[1]!=1 || t[2]!=nl_fingerprint(base,fieldSize) ||
       t[3]!=h.side || t[4]!=h.layers || t[5]!=(0xffffffffu>>(32-h.layers)) ||
       t[6]>cells || t[7]>nodes || t[8]!=offset || patchSize!=offset+8*t[7]) return 0;
    const uint8_t *bits=(const uint8_t*)patch+40, *map=bits+cells/8;
    if(t[9]!=nl_fingerprint(bits,patchSize-40)) return 0;
    unsigned active=0, changed=0;
    for(unsigned i=0;i<cells;i++) active+=nl_enabled(bits,i);
    for(unsigned i=0;i<nodes;i++) changed+=nl_enabled(map,i);
    for(unsigned i=nodes;i<((nodes+7)/8)*8;i++) if(nl_enabled(map,i)) return 0;
    if(active!=t[6] || changed!=t[7] || (!active && changed)) return 0;
    memcpy(out,base,fieldSize);
    uint8_t *g=(uint8_t*)out+64;
    const uint8_t *src=(const uint8_t*)patch+offset;
    for(unsigned i=0;i<nodes;i++) if(nl_enabled(map,i)) {
        for(unsigned c=0;c<8;c++,src++) {
            uint8_t *v=g+8*i+c;
            *v=(uint8_t)roundf(*v+weight*((float)*src-*v));
        }
    }
    return 1;
}
/* Use only with a patch successfully prepared above. The positive outside
   boundary belongs to the final cell. Positions outside the field use base. */
static inline int nl_door_active(const void *base,const void *patch,const float *position) {
    NLHeader h; memcpy(&h,base,64);
    unsigned cell=0;
    for(int i=2;i>=0;i--) {
        float p=(position[i]-h.origin[i])/h.extent;
        if(!(p>=0 && p<=1)) return 0;
        cell=cell*h.side+(p>=1?h.side-1:(unsigned)(p*h.side));
    }
    return nl_enabled((const uint8_t*)patch+40,cell);
}
static inline void nl_decode_door(const void *base,const void *prepared,const void *patch,
        float weight,const float *position,const float *normal,const float *gains,float *rgb) {
    if(!(weight>0) || !nl_door_active(base,patch,position)) {
        nl_decode(base,position,normal,gains,rgb);
    } else if(weight>=1) {
        nl_decode(prepared,position,normal,gains,rgb);
    } else {
        float open[3];
        nl_decode(base,position,normal,gains,rgb);
        nl_decode(prepared,position,normal,gains,open);
        for(int c=0;c<3;c++) rgb[c]+=weight*(open[c]-rgb[c]);
    }
}
#ifdef __cplusplus
}
#endif
#endif
