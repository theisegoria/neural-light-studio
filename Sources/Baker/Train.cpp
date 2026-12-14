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

// Positions in training rows are already normalized. The scratch header
// maps them directly to the portable decoder's unit cube.
double checkRGB(const float *field,const float *rows,int count,int layers,uint32_t mask) {
    double sum=0;
    int channels=0;
    for(int i=0;i<count;i+=5) {
        const float *row=rows+i*(6+3*layers);
        float y[96];
        nl_logits(field,row,row+3,y);
        for(int c=0;c<3*layers;++c) if(mask&(1u<<(c/3))) {
            const double error=std::max(0.f,expm1f(y[c]))-row[6+c];
            sum+=error*error;
            ++channels;
        }
    }
    return sum/channels;
}
}
template<bool linear=false>
static int train(bool frozen, const float *rows, int count, int side, int layers,
                 int passes, uint32_t seed, unsigned char *result, NLEpoch progress, void *context,
                 uint32_t mask=0, const unsigned char *base=nullptr, NLRefinement *report=nullptr) {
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
    std::vector<unsigned char> editable;
    std::vector<float> scratch;
    unsigned char *candidate=nullptr;
    if(linear) {
        order.erase(std::remove_if(order.begin(),order.end(),[](int i){ return i%5==0; }),order.end());
        editable.resize(cells/8);
        for(int i=0;i<cells;i+=8) editable[i/8]=memcmp(base+i,result+i,8)!=0;
        scratch.resize(16+cells/4+nw);
        NLHeader h{};
        h.side=side; h.layers=layers; h.extent=1.f;
        memcpy(scratch.data(),&h,sizeof(h));
        candidate=reinterpret_cast<unsigned char*>(scratch.data()+16);
        memcpy(candidate,result,cells+4*nw);
        report->fit_count=int(order.size());
        report->check_count=count-report->fit_count;
        report->selected_pass=0;
        report->before_mse=report->after_mse=checkRGB(scratch.data(),rows,count,layers,mask);
        if(!std::isfinite(report->before_mse)) return 0;
    }
    const int fitCount=int(order.size());
    for(int epoch=0;epoch<passes;++epoch) {
        double loss=0;
        std::shuffle(order.begin(),order.end(),rng);
        for(int sample=0;sample<fitCount;++sample) {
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
            if(linear) {
                for(int c=0;c<outputs;++c) {
                    // Straight-through at black lets a newly lit surface
                    // recover from an initially negative output logit.
                    const float logValue=std::max(0.f,std::min(16.f,y[c]));
                    const float gradient=(expm1f(logValue)-row[6+c])*expf(logValue);
                    dy[c]=mask&(1u<<(c/3)) ? std::max(-16.f,std::min(16.f,gradient)):0.f;
                }
            } else {
                for(int c=0;c<outputs;c++) dy[c]=(y[c]-log1pf(row[6+c]))/(0.25f+row[6+c]);
            }
            for(int c=0;c<outputs;c++) loss+=double(dy[c])*dy[c];
            backward(w+2336,dw+2336,32,outputs,b,db,y,dy,false);
            backward(w+1280,dw+1280,32,32,a,da,b,db,true);
            backward(w,dw,39,32,x,dx,a,da,true);
            for(int j=0;j<24;j++) for(int c=0;c<8;++c) grad[ids[j]+c]+=blend[j]*dx[(j/8)*8+c];
            if((sample+1)%32==0 || sample+1==fitCount) {
                if (frozen) std::fill(dw,dw+nw,0.f);
                const float decay=1.f-0.82f*epoch/passes;
                for(int i=0;i<(frozen?cells:total);i++) {
                    if(linear) {
                        if(!editable[i/8]) { grad[i]=0; continue; }
                    }
                    float v=grad[i]/32.f;
                    mean[i]=0.9f*mean[i]+0.1f*v;
                    var[i]=0.999f*var[i]+0.001f*v*v;
                    const float rate=linear ? 0.003f:(i<cells?0.006f:0.0015f);
                    params[i]-=rate*decay*mean[i]/(sqrtf(var[i])+1e-7f);
                    if (i<cells) params[i]=std::max(-1.f,std::min(1.f,params[i]));
                    grad[i]=0;
                }
            }
        }
        if(linear) {
            for(int i=0;i<cells;++i) candidate[i]=(unsigned char)roundf((1+g[i])*127.5f);
            const double score=checkRGB(scratch.data(),rows,count,layers,mask);
            if(score<report->after_mse) {
                memcpy(result,candidate,cells);
                report->selected_pass=epoch+1;
                report->after_mse=score;
            }
        }
        if(progress && !progress(context,epoch+1,float(loss/(fitCount*outputs)))) return 0;
    }
    if(linear) return 1;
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

extern "C" int nl_refine_grids_rgb(const float *rows,int count,int side,int layers,int passes,
                                   uint32_t mask,const unsigned char *base,unsigned char *payload,
                                   NLRefinement *report,NLEpoch progress) {
    if(!base || !report || !mask || count<5 || count>65000 || side>16 || passes>18 ||
       layers<1 || layers>32 || (mask&~(UINT32_MAX>>(32-layers)))) return 0;
    try {
        return train<true>(true,rows,count,side,layers,passes,1729,payload,progress,nullptr,mask,base,report);
    } catch(...) { return 0; }
}
