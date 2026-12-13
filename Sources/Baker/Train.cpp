#include "Baker.h"
#include "nlight_decoder.h"
#include <algorithm>
#include <cmath>
#include <random>
#include <vector>
#include <numeric>

namespace {
// Back-propagate one affine layer. Derivatives use the unmodified batch weights.
void backward(const float *w, float *gw, int a, int b, const float *x,
              float *dx, const float *y, const float *dy, bool activation) {
    for(int j=0;j<b;++j) {
        const float d=dy[j]*(activation && y[j]<0 ? 0.05f:1.f);
        for(int i=0;i<a;++i) { dx[i]+=w[i]*d; gw[i]+=x[i]*d; }
        gw[a]+=d; w+=a+1; gw+=a+1;
    }
}
}
static int train(bool frozen, const float *rows, int count, int side, int layers,
                         int passes, uint32_t seed, unsigned char *result, NLEpoch progress, void *context) {
    if (!rows || !result || count<1 || layers<1 || layers>32 || passes<1 ||
        side<4 || side>128 || (side & (side-1))) return 0;
    const int cells=(int)nl_grid_bytes(side), nw=nl_weights(layers), total=nw+cells, outputs=layers*3;
    std::vector<float> params(total), grad(total), mean(total), var(total);
    float *g=params.data(), *w=g+cells, *dw=grad.data()+cells;
    std::mt19937 rng(seed);
    std::uniform_real_distribution<float> rand(-1.f,1.f);
    for(int i=0;i<cells;i++) g[i]=rand(rng)*0.08f;
    for(int i=0;i<nw;i++) w[i]=rand(rng)*(i>=2336 ? 0.12f:0.27f);

    if (frozen) {
        for (int i=0;i<cells;i++) g[i]=result[i]/127.5f-1;
        memcpy(w,result+cells,nw*sizeof(float));
    }
    std::vector<int> order(count);
    std::iota(order.begin(),order.end(),0);
    for(int epoch=0;epoch<passes;++epoch) {
        double loss=0;
        std::shuffle(order.begin(),order.end(),rng);
        for(int sample=0;sample<count;++sample) {
            const float *row=rows+order[sample]*(6+outputs);
            float x[39]={}, a[32], b[32], y[96], da[32]={}, db[32]={}, dx[39]={}, dy[96];
            unsigned ids[24],offset=0; float blend[24];
            for(int l=0;l<3;++l) {
                int r=side>>l;
                nl_corners(r,row,ids+8*l,blend+8*l);
                for(int i=0;i<8;i++){
                    unsigned j=8*l+i;
                    ids[j]+=offset;
                    for(int c=0;c<8;++c) {
                        float q=roundf((g[ids[j]+c]+1)*127.5f)/127.5f-1;
                        x[l*8+c]+=q*blend[j];
                    }
                }
                offset+=8*(r+1)*(r+1)*(r+1);
            }
            nl_features(row,row+3,x);
            nl_dense(w,39,32,x,a,1);nl_dense(w+1280,32,32,a,b,1);nl_dense(w+2336,32,outputs,b,y,0);
            for(int c=0;c<outputs;c++) dy[c]=(y[c]-log1pf(row[6+c]))/(0.25f+row[6+c]);
            for(int c=0;c<outputs;c++) loss+=double(dy[c])*dy[c];
            backward(w+2336,dw+2336,32,outputs,b,db,y,dy,false);
            backward(w+1280,dw+1280,32,32,a,da,b,db,true);
            backward(w,dw,39,32,x,dx,a,da,true);
            for(int j=0;j<24;j++) for(int c=0;c<8;++c) grad[ids[j]+c]+=blend[j]*dx[(j/8)*8+c];
            if((sample+1)%32==0 || sample+1==count) {
                if (frozen) std::fill(dw,dw+nw,0.f);
                const float decay=1.f-0.82f*epoch/passes;
                for(int i=0;i<(frozen?cells:total);i++) {
                    float v=grad[i]/32.f;
                    mean[i]=0.9f*mean[i]+0.1f*v;
                    var[i]=0.999f*var[i]+0.001f*v*v;
                    params[i]-=(i<cells?0.006f:0.0015f)*decay*mean[i]/(sqrtf(var[i])+1e-7f);
                    if (i<cells) params[i]=std::max(-1.f,std::min(1.f,params[i]));
                    grad[i]=0;
                }
            }
        }
        if(progress && !progress(context,epoch+1,float(loss/(count*outputs)))) return 0;
    }
    for(int i=0;i<cells;i++) result[i]=(unsigned char)roundf((1+g[i])*127.5f);
    memcpy(result+cells,w,nw*sizeof(float));
    return 1;
}

extern "C" int nl_train(const float *rows, int count, int side, int layers,
                        int passes, uint32_t seed, unsigned char *result, NLEpoch progress, void *context) {
    return train(false,rows,count,side,layers,passes,seed,result,progress,context);
}
extern "C" int nl_fit_grids(const float *rows, int count, int side, int layers,
                            int passes, unsigned char *payload, NLEpoch progress) {
    return train(true,rows,count,side,layers,passes,1729,payload,progress,nullptr);
}
