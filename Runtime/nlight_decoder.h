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
static inline int nl_plain_header(NLHeader h, size_t size) {
    if(h.magic!=0x54474c4eu || h.version!=(h.layers<=8?1u:2u) || h.side<4 || h.side>128 || (h.side&(h.side-1)) ||
       !h.layers || h.layers>32 || !(h.extent>0) || !isfinite(h.extent)) return 0;
    for(int i=0;i<3;i++) if(!isfinite(h.origin[i])) return 0;
    return h.grid_bytes==nl_grid_bytes(h.side) && h.weight_count==nl_weights(h.layers) &&
           size==64+h.grid_bytes+4*h.weight_count;
}
static inline int nl_validate(const void *data,size_t size);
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
static inline void nl_logits(const void *data,const float *position,const float *normal,float *out) {
    NLHeader h; memcpy(&h,data,64);
    const unsigned char *g=(const unsigned char*)data+64;
    float p[3],x[39]={0},a[32],b[32];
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
}
static inline void nl_decode(const void *data,const float *position,const float *normal,const float *gains,float *rgb) {
    NLHeader h; memcpy(&h,data,64);
    float out[96]; nl_logits(data,position,normal,out);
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
/* NLPG v1. A byte-matched baseline, independent of the NLGT field.
   Coefficient planes use X-fastest probe order. Binary32 planes and a
   possible partial plane precede the remaining binary16 coefficients. */
typedef struct {
    uint32_t magic, version, nx, ny, nz, layers, bands, visibility, scalars, wide;
    float origin[3], extent;
    uint32_t bytes, checksum;
} NLProbeHeader;
typedef char NLProbeHeaderHas64Bytes[sizeof(NLProbeHeader)==64 ? 1 : -1];

static inline float nl_probe_read(const uint8_t *payload, unsigned wide, unsigned index) {
    if (index<wide) {
        float f; memcpy(&f,payload+4*index,4);
        return f;
    }
    uint16_t v; memcpy(&v,payload+2*(wide+index),2);
    unsigned e=(v>>10)&31, mantissa=v&1023;
    if (!e) return (v&32768 ? -1.f : 1.f)*(float)mantissa*0x1p-24f;
    if (e==31) return NAN;
    uint32_t bits=((uint32_t)(v&32768)<<16)|((e+112)<<23)|(mantissa<<13);
    float f; memcpy(&f,&bits,4);
    return f;
}

static inline uint32_t nl_probe_checksum(const void *data, size_t bytes) {
    if (!data || bytes<64) return 0;
    uint32_t hash=nl_fingerprint(data,60);
    const uint8_t *p=(const uint8_t*)data;
    for(size_t i=64;i<bytes;++i) hash=(hash^p[i])*16777619u;
    return hash;
}

static inline int nl_probe_validate(const void *data, size_t bytes) {
    if (!data || bytes<64) return 0;
    NLProbeHeader h; memcpy(&h,data,64);
    if (h.magic!=0x47504c4eu || h.version!=1 || h.bytes!=bytes ||
        h.nx<2 || h.ny<2 || h.nz<2 || h.nx>32 || h.ny>32 || h.nz>32 ||
        !h.layers || h.layers>32 || (h.bands!=4 && h.bands!=9) || h.visibility>1 ||
        !isfinite(h.extent) || h.extent<=0 || h.wide>h.scalars) return 0;
    for (unsigned a=0;a<3;a++) if (!isfinite(h.origin[a])) return 0;
    if (h.scalars!=h.nx*h.ny*h.nz*3*(h.layers*h.bands+h.visibility) ||
        bytes!=64+2*(h.scalars+h.wide) || h.checksum!=nl_probe_checksum(data,bytes)) return 0;
    const uint8_t *p=(const uint8_t*)data+64;
    for (uint32_t i=0;i<h.scalars;i++) {
        float f=nl_probe_read(p,h.wide,i);
        if (!isfinite(f) || fabsf(f)>65504.f) return 0;
    }
    return 1;
}

/* Validate once before sampling. World-space point, unit normal, one gain
   per lamp or NULL for unit gains. Keep the file immutable during playback. */
static inline void nl_probe_decode(const void *data,const float *position,
                                   const float *normal,const float *gains,float *rgb) {
    NLProbeHeader h; memcpy(&h,data,64);
    const uint8_t *p=(const uint8_t*)data+64;
    unsigned dim[3]={h.nx,h.ny,h.nz}, base[3], cells=h.nx*h.ny*h.nz;
    float point[3], fraction[3];
    float x=normal[0], y=normal[1], z=normal[2];
    float basis[9]={1,x,y,z,x*y,y*z,3*z*z-1,x*z,x*x-y*y};
    for (unsigned a=0;a<3;a++) {
        rgb[a]=0;
        point[a]=fminf(1.f,fmaxf(0.f,(position[a]-h.origin[a])/h.extent));
        float q=fminf((float)(dim[a]-1),fmaxf(0.f,point[a]*dim[a]-.5f));
        base[a]=(unsigned)q; fraction[a]=q-base[a];
    }
    float total=0;
    for (unsigned i=0;i<8;i++) {
        unsigned dx=i&1,dy=(i>>1)&1,dz=i>>2;
        float weight=(dx?fraction[0]:1-fraction[0])*(dy?fraction[1]:1-fraction[1])*
                     (dz?fraction[2]:1-fraction[2]);
        if (weight<=0) continue;
        unsigned cell=base[0]+dx+h.nx*(base[1]+dy+h.ny*(base[2]+dz));
        if (h.visibility) {
            float depth=0;
            for (unsigned a=0;a<3;a++)
                depth+=(point[a]-nl_probe_read(p,h.wide,a*cells+cell))*normal[a];
            weight*=expf(-8.f*h.ny*fabsf(depth));
        }
        for (unsigned k=0;k<h.layers;k++) for (unsigned c=0;c<3;c++) {
            float value=0;
            unsigned id=(3*(h.visibility+k)+c)*cells+cell;
            for (unsigned b=0;b<h.bands;b++,id+=3*h.layers*cells)
                value+=basis[b]*nl_probe_read(p,h.wide,id);
            rgb[c]+=fmaxf(0,value)*weight*(gains?gains[k]:1.f);
        }
        total+=weight;
    }
    for (unsigned c=0;c<3;c++) rgb[c]/=fmaxf(1.e-8f,total);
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
    if(h.version==3) return 0;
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
/* NLGT v3. Validate once at load. All scalar words are little endian. */
typedef struct {
    uint32_t group, variant, offset, bytes, mask, lo[3], hi[3], reserved;
    char group_name[32], base_name[32], variant_name[32];
} NLStateRow;
typedef char NLStateRowHas144Bytes[sizeof(NLStateRow)==144?1:-1];

static inline NLStateRow nl_state_row(const void *data, uint32_t index) {
    NLHeader h;
    NLStateRow row;
    memcpy(&h,data,64);
    memcpy(&row,(const uint8_t*)data+h.reserved[0]+index*sizeof(row),sizeof(row));
    return row;
}
static inline int nl_state_name(const char *s) {
    const uint8_t *p=(const uint8_t *)s;
    unsigned i=0, visible=0;
    while(i<32 && p[i]) {
        uint32_t code=p[i++];
        if(code<32 || code==127) return 0;
        if(code>32) visible=1;
        if(code<128) continue;
        if(code<194 || code>244) return 0;
        unsigned extra=code<224 ? 1 : code<240 ? 2 : 3;
        if(i+extra>=32) return 0;
        code&=127u>>(extra+1);
        for(unsigned k=0;k<extra;k++) {
            if((p[i]&192)!=128) return 0;
            code=(code<<6)|(p[i++]&63);
        }
        if((extra==2 && code<2048) || (extra==3 && code<65536) ||
           (code>=0xd800 && code<=0xdfff) || code>0x10ffff) return 0;
    }
    if(!visible || i==32) return 0;
    for(;i<32;i++) if(p[i]) return 0;
    return 1;
}
static inline NLHeader nl_state_plain(NLHeader h) {
    h.version=h.layers<=8?1:2;
    memset(h.reserved,0,sizeof(h.reserved));
    return h;
}
static inline int nl_validate_states(const void *data,size_t size) {
    NLHeader h;
    if(!data || ((uintptr_t)data&3) || size<64) return 0;
    memcpy(&h,data,64);
    const uint32_t base=h.reserved[0], n=h.reserved[1], groups=h.reserved[2];
    if(h.version!=3 || h.side>16 || !n || n>64 || !groups || groups>n ||
       size!=h.reserved[3] || base<64 || base>size || n*sizeof(NLStateRow)>size-base) return 0;
    NLHeader plain=nl_state_plain(h);
    if(!nl_plain_header(plain,base)) return 0;
    const uint8_t *p=(const uint8_t*)data;
    uint32_t hash=nl_fingerprint(&plain,64);
    for(uint32_t i=64;i<base;++i) hash=(hash^p[i])*16777619u;
    if(h.reserved[4]!=hash || h.reserved[5]!=nl_fingerprint(p+base,size-base)) return 0;
    uint32_t group=0, next=1;
    size_t offset=base+n*sizeof(NLStateRow);
    for(uint32_t i=0;i<n;i++) {
        const NLStateRow row=nl_state_row(data,i);
        if(!nl_state_name(row.group_name) || !nl_state_name(row.base_name) ||
           !nl_state_name(row.variant_name) || !strcmp(row.variant_name,row.base_name) ||
           row.reserved || row.group>=groups) return 0;
        if(i && row.group==group+1) { ++group; next=1; }
        if(row.group!=group || row.variant!=next++) return 0;
        for(uint32_t j=0;j<i;j++) {
            const NLStateRow prior=nl_state_row(data,j);
            if(prior.group==group) {
                if(strcmp(prior.group_name,row.group_name) || strcmp(prior.base_name,row.base_name) ||
                   !strcmp(prior.variant_name,row.variant_name)) return 0;
            } else if(!strcmp(prior.group_name,row.group_name)) return 0;
        }
        if(!row.bytes) {
            if(row.offset || row.mask) return 0;
            for(int k=0;k<3;k++) if(row.lo[k] || row.hi[k]) return 0;
            continue;
        }
        const unsigned all=0xffffffffu>>(32-h.layers);
        if(!row.mask || (row.mask&~all) || row.offset!=offset ||
           row.bytes>size-offset || row.bytes<40) return 0;
        for(int k=0;k<3;k++) if(row.lo[k]>=row.hi[k] || row.hi[k]>h.side) return 0;
        const uint8_t *patch=p+offset;
        const unsigned cells=h.side*h.side*h.side, nodes=h.grid_bytes/8;
        const unsigned start=40+cells/8+(nodes+7)/8;
        uint32_t meta[10]; memcpy(meta,patch,sizeof(meta));
        if(meta[0]!=0x31504c4eu || meta[1]!=1 || meta[2]!=hash || meta[3]!=h.side ||
           meta[4]!=h.layers || meta[5]!=all || !meta[6] || meta[6]>cells || !meta[7] ||
           meta[7]>nodes || meta[8]!=start || row.bytes!=start+8*meta[7] ||
           meta[9]!=nl_fingerprint(patch+40,row.bytes-40)) return 0;
        unsigned active=0,changed=0;
        for(unsigned j=0;j<cells;j++) if(nl_enabled(patch+40,j)) {
            unsigned id=j;
            for(int k=0;k<3;k++,id/=h.side) if(id%h.side<row.lo[k] || id%h.side>=row.hi[k]) return 0;
            active++;
        }
        for(unsigned j=0;j<((nodes+7)/8)*8;j++) if(nl_enabled(patch+40+cells/8,j)) {
            if(j>=nodes) return 0;
            changed++;
        }
        if(active!=meta[6] || changed!=meta[7]) return 0;
        offset+=row.bytes;
    }
    return offset==size && group+1==groups;
}
static inline int nl_validate(const void *data,size_t size) {
    if(!data || ((uintptr_t)data&3) || size<64) return 0;
    NLHeader h; memcpy(&h,data,64);
    return h.version==3 ? nl_validate_states(data,size) : nl_plain_header(h,size);
}
static inline size_t nl_state_bytes(const void *data,size_t size) {
    if(!nl_validate_states(data,size)) return 0;
    NLHeader h; memcpy(&h,data,64);
    return (size_t)h.reserved[0]*(h.reserved[1]+1);
}
/* Weights are indexed by zero-based table row. Call after validation. */
static inline int nl_state_weights(const void *data,const float *weights,size_t count) {
    if(!data || !weights || !count || count>64) return 0;
    NLHeader h; memcpy(&h,data,64);
    if(h.version!=3 || h.reserved[1]!=count) return 0;
    unsigned last=64;
    for(uint32_t i=0;i<count;++i) {
        if(!(weights[i]>=0 && weights[i]<=1)) return 0;
        if(weights[i]>0) {
            unsigned group=nl_state_row(data,i).group;
            if(group==last) return 0;
            last=group;
        }
    }
    return 1;
}
/* Pass NULL for latentWeights to prepare endpoints for normal output blending.
   The output buffer must be independent, writable and four-byte aligned. */
static inline int nl_state_prepare(const void *data,size_t size,const float *latentWeights,
                                   void *out,size_t capacity) {
    size_t required=nl_state_bytes(data,size);
    if(!required || !out || ((uintptr_t)out&3) || required>capacity) return 0;
    uintptr_t a=(uintptr_t)data,b=(uintptr_t)out;
    if(a<=b ? b-a<size : a-b<required) return 0;
    NLHeader h; memcpy(&h,data,64);
    if(latentWeights && !nl_state_weights(data,latentWeights,h.reserved[1])) return 0;
    uint8_t *plain=(uint8_t*)out;
    size_t span=h.reserved[0];
    NLHeader first=nl_state_plain(h);
    memcpy(plain,&first,64);
    memcpy(plain+64,(const uint8_t*)data+64,span-64);
    for(uint32_t i=0;i<h.reserved[1];++i) {
        NLStateRow row=nl_state_row(data,i);
        uint8_t *target=plain+(i+1)*span;
        if(!row.bytes) { memcpy(target,plain,span); continue; }
        if(!nl_prepare_door(plain,span,(const uint8_t*)data+row.offset,row.bytes,
                            latentWeights?latentWeights[i]:1.f,target,span)) return 0;
    }
    return 1;
}
/* Both NLRC versions belong to exactly one NLGT v3 byte stream.
   Read a checked 16- or 20-byte row without assuming input alignment. */
typedef struct { uint32_t i,j,k,bins; float scale; } NLCorrectionRow;
static inline NLCorrectionRow nl_correction_row(const uint8_t *p,unsigned version) {
    NLCorrectionRow r;
    memcpy(&r.i,p,4); memcpy(&r.j,p+4,4);
    if(version==2) { memcpy(&r.k,p+8,4); p+=4; }
    else r.k=r.j;
    memcpy(&r.bins,p+8,4); memcpy(&r.scale,p+12,4);
    return r;
}
static inline int nl_validate_corrections(const void *field,size_t fieldSize,
                                           const void *correction,size_t size) {
    if(!correction || size<32 || size>65536 || !nl_validate_states(field,fieldSize)) return 0;
    NLHeader h; memcpy(&h,field,64);
    const uint8_t *p=(const uint8_t *)correction;
    uint32_t header[8]; memcpy(header,p,32);
    const unsigned version=header[1],rowSize=version==2 ? 20 : 16;
    const unsigned keyCount=version==2 ? 192 : 96;
    if(header[0]!=0x43524c4eu || (version!=1 && version!=2) || header[2]!=nl_fingerprint(field,fieldSize) ||
       !header[3] || header[3]>(version==2 ? 10u:8u) || header[4]!=h.layers || header[5]!=size ||
       header[6]!=nl_fingerprint(p+32,size-32) || header[7] || size>h.reserved[0]/4) return 0;
    size_t offset=32;
    const unsigned stride=1+3*h.layers;
    unsigned visited[10],triples=0;
    for(unsigned r=0;r<header[3];++r) {
        if(size-offset<rowSize) return 0;
        NLCorrectionRow row=nl_correction_row(p+offset,version);
        offset+=rowSize;
        if(row.i>row.j || row.j>row.k || (row.i==row.j && row.j!=row.k) ||
           row.k>=h.reserved[1] || !row.bins || row.bins>keyCount ||
           !(row.scale>0 && row.scale<=1e20f) || row.bins*stride>size-offset) return 0;
        const NLStateRow a=nl_state_row(field,row.i),b=nl_state_row(field,row.j);
        if(!a.bytes || !b.bytes || !(a.mask&b.mask) || (row.i!=row.j && a.group==b.group)) return 0;
        if(row.j!=row.k) {
            const NLStateRow c=nl_state_row(field,row.k);
            if(!c.bytes || !(a.mask&b.mask&c.mask) || c.group==a.group || c.group==b.group) return 0;
            ++triples;
        }
        visited[r]=(64*row.i+row.j)*64+row.k;
        for(unsigned j=0;j<r;j++) if(visited[j]==visited[r]) return 0;
        for(unsigned i=0;i<row.bins;i++,offset+=stride) {
            if(p[offset]>=keyCount || (i && p[offset]<=p[offset-stride])) return 0;
            for(unsigned j=1;j<stride;j++) if(p[offset+j]==128) return 0;
        }
        while(offset%4) { if(offset>=size || p[offset]) return 0; ++offset; }
    }
    return offset==size && (version==1 || triples>0);
}

/* Position is in world units. Use only for in-bounds queries. */
static inline unsigned nl_correction_key_version(const void *data,const float *point,const float *normal,unsigned version) {
    NLHeader h; memcpy(&h,data,64);
    unsigned a=0;
    for(unsigned i=1;i<3;i++) if(fabsf(normal[i])>fabsf(normal[a])) a=i;
    unsigned key=16*(2*a+(normal[a]<0));
    if(version==2) {
        float depth=(point[a]-h.origin[a])/h.extent;
        if(depth>=.25f && depth<.75f) key+=96;
    }
    for(unsigned i=0;i<2;i++) {
        unsigned j=(a+1+i)%3;
        float q=(point[j]-h.origin[j])/h.extent;
        key+=((unsigned)fminf(3,fmaxf(0,4*q)))<<(2*i);
    }
    return key;
}
static inline unsigned nl_correction_key(const void *data,const float *point,const float *normal) {
    return nl_correction_key_version(data,point,normal,1);
}

static inline void nl_correct_layers(const void *data,const void *corrections,
        const float *weights,const float *p,const float *normal,float *values) {
    NLHeader h; memcpy(&h,data,64);
    const uint8_t *file=(const uint8_t *)data,*bytes=(const uint8_t *)corrections;
    uint32_t active[3],count=0,rows,version;
    memcpy(&version,bytes+4,4);
    for(unsigned i=0;i<h.reserved[1];i++) if(weights[i]>0) {
        NLStateRow row=nl_state_row(data,i);
        if(!row.bytes) continue;
        if(count==(version==2 ? 3u:2u)) return;
        active[count++]=i;
    }
    if(!count) return;
    memcpy(&rows,bytes+12,4);
    const unsigned key=nl_correction_key_version(data,p,normal,version),stride=1+3*h.layers;
    const uint8_t *entry=bytes+32;
    for(unsigned r=0;r<rows;r++) {
        const NLCorrectionRow row=nl_correction_row(entry,version);
        const uint8_t *bins=entry+(version==2 ? 20:16);
        entry=bins+((stride*row.bins+3u)&~3u);
        const unsigned i=row.i,j=row.j;
        float weight=i==j ? 4*weights[i]*(1-weights[i]) : weights[i]*weights[j];
        if(j!=row.k) weight*=weights[row.k];
        if(!(weight>0)) continue;
        NLStateRow a=nl_state_row(data,i),b=nl_state_row(data,j);
        if(!nl_door_active(data,file+a.offset,p) || !nl_door_active(data,file+b.offset,p)) continue;
        unsigned mask=a.mask&b.mask;
        if(j!=row.k) {
            NLStateRow c=nl_state_row(data,row.k);
            if(!nl_door_active(data,file+c.offset,p)) continue;
            mask&=c.mask;
        }
        unsigned lo=0,hi=row.bins;
        while(lo<hi) {
            unsigned mid=(lo+hi)/2;
            if(bins[mid*stride]<key) lo=mid+1; else hi=mid;
        }
        if(lo==row.bins || bins[lo*stride]!=key) continue;
        const uint8_t *v=bins+lo*stride+1;
        /* A midpoint yields to later replacements. A pair yields to a triple. */
        unsigned fade[3]={0};
        if(j==row.k) for(unsigned t=0;t<count;t++) {
            const unsigned other=active[t];
            if(i==j ? other<=i : (other==i || other==j)) continue;
            NLStateRow replacement=nl_state_row(data,other);
            if(nl_door_active(data,file+replacement.offset,p)) fade[t]=replacement.mask;
        }
        for(unsigned k=0;k<h.layers;k++) if(mask&(1u<<k)) {
            float factor=row.scale*weight;
            for(unsigned t=0;t<count;t++) if(fade[t]&(1u<<k)) factor*=1-weights[active[t]];
            for(unsigned c=3*k;c<3*k+3;c++) values[c]+=factor*(v[c]<128 ? (int)v[c] : (int)v[c]-256);
        }
    }
    for(unsigned c=0;c<3*h.layers;c++) values[c]=fmaxf(0,values[c]);
}

/* Only use validated file, weights and matching prepared storage. */
static inline void nl_state_components(const void *data,const void *prepared,const float *weights,
        const float *position,const float *normal,const float *gains,float *rgb,
        const void *corrections,float *layer_output) {
    NLHeader h; memcpy(&h,data,64);
    const uint8_t *file=(const uint8_t*)data, *fields=(const uint8_t*)prepared;
    float values[96], other[96];
    int changed=0;
    /* A full replacement of every lamp supersedes all previous rows.
       In particular, a prepared all-lamp latent blend needs one decode. */
    uint32_t first=0;
    const uint32_t all=0xffffffffu>>(32-h.layers);
    for(uint32_t k=h.reserved[1];k>0;k--) {
        if(weights[k-1]!=1.f) continue;
        NLStateRow row=nl_state_row(data,k-1);
        if(row.mask==all && nl_door_active(fields,file+row.offset,position)) {
            first=k;
            break;
        }
    }
    const uint8_t *initial=fields+first*h.reserved[0];
    for(uint32_t i=first;i<h.reserved[1];i++) {
        if(!(weights[i]>0)) continue;
        NLStateRow row=nl_state_row(data,i);
        if(!row.bytes || !nl_door_active(fields,file+row.offset,position)) continue;
        if(!changed) {
            nl_logits(initial,position,normal,values);
            for(unsigned k=0;k<h.layers*3;k++) values[k]=fmaxf(0,expm1f(values[k]));
            changed=1;
        }
        nl_logits(fields+(i+1)*h.reserved[0],position,normal,other);
        for(unsigned k=0;k<h.layers;k++) if(row.mask&(1u<<k)) for(unsigned c=0;c<3;c++) {
            unsigned j=k*3+c;
            float target=fmaxf(0,expm1f(other[j]));
            values[j]=weights[i]==1 ? target : values[j]+weights[i]*(target-values[j]);
        }
    }
    if(!changed) {
        if(!corrections && !layer_output) { nl_decode(initial,position,normal,gains,rgb); return; }
        nl_logits(initial,position,normal,values);
        for(unsigned k=0;k<h.layers*3;k++) values[k]=fmaxf(0,expm1f(values[k]));
    }
    if(corrections) nl_correct_layers(data,corrections,weights,position,normal,values);
    if(layer_output) { memcpy(layer_output,values,3*h.layers*sizeof(float)); return; }
    for(unsigned c=0;c<3;c++) {
        rgb[c]=0;
        for(unsigned k=0;k<h.layers;k++) {
            volatile float value=(gains?gains[k]:1.f)*values[3*k+c];
            rgb[c]+=value;
        }
    }
}

static inline void nl_decode_states(const void *data,const void *prepared,const float *weights,
        const float *position,const float *normal,const float *gains,float *rgb) {
    nl_state_components(data,prepared,weights,position,normal,gains,rgb,NULL,NULL);
}

/* Validate companion and weights first. Use ordinary, unblended prepared fields. */
static inline void nl_decode_corrected_states(const void *data,const void *prepared,const void *corrections,
        const float *weights,const float *position,const float *normal,const float *gains,float *rgb) {
    nl_state_components(data,prepared,weights,position,normal,gains,rgb,corrections,NULL);
}

#ifdef __cplusplus
}
#endif
#endif
