#include "Baker.h"
#include <algorithm>
#include <cmath>
#include <vector>

namespace {
// All geometry, visibility tests and sums use double precision. The angular
// sequence intentionally starts in binary32 to match the Metal sequence.
struct Vec {
    double x, y, z;
    double axis(int i) const { return i == 0 ? x : i == 1 ? y : z; }
    Vec operator+(Vec v) const { return {x+v.x, y+v.y, z+v.z}; }
    Vec operator-(Vec v) const { return {x-v.x, y-v.y, z-v.z}; }
    Vec operator*(double a) const { return {x*a,y*a,z*a}; }
    Vec operator*(Vec v) const { return {x*v.x,y*v.y,z*v.z}; }
    double dot(Vec v) const { return x*v.x + y*v.y + z*v.z; }
    Vec cross(Vec v) const { return {y*v.z-z*v.y,z*v.x-x*v.z,x*v.y-y*v.x}; }
    Vec unit() const { return *this * (1.0/std::sqrt(dot(*this))); }
};
Vec read3(const float *v) { return {v[0],v[1],v[2]}; }
struct Bounds {
    Vec lo{1e30,1e30,1e30}, hi{-1e30,-1e30,-1e30};
    void include(Vec p) {
        lo = {std::min(lo.x,p.x),std::min(lo.y,p.y),std::min(lo.z,p.z)};
        hi = {std::max(hi.x,p.x),std::max(hi.y,p.y),std::max(hi.z,p.z)};
    }
    bool intersects(Vec origin, Vec dir, double limit) const {
        double nearT = 0;
        for (int k = 0; k < 3; ++k) {
            double a = lo.axis(k)-origin.axis(k), b = hi.axis(k)-origin.axis(k);
            const double d = dir.axis(k);
            if (std::abs(d)<1e-15) {
                if (a > 0 || b < 0) return false;
                continue;
            }
            a /= d; b /= d;
            nearT = std::max(nearT,std::min(a,b));
            limit = std::min(limit,std::max(a,b));
            if (nearT > limit) return false;
        }
        return true;
    }
};

struct Surface {
    Vec a, cross, normal, dualU, dualV, color, center;
    Bounds bounds;
    int id;

    // Intersect the supporting plane and evaluate the two dual-basis coordinates.
    // This does not call the Metal triangle test or use its escape-index tree.
    bool intersect(Vec o, Vec d, double &limit) const {
        double det = cross.dot(d);
        if (std::abs(det)<1e-10) return false;
        Vec offset = o-a;
        double t = -cross.dot(offset)/det;
        if (t <= .00005 || t >= limit) return false;
        Vec point = offset + d*t;
        double u = dualU.dot(point), v = dualV.dot(point);
        if (u < 0 || v < 0 || u+v > 1) return false;
        limit = t;
        return true;
    }
};

struct Node {
    Bounds bounds;
    int first, end, left = -1, right = -1;
};
struct Scene {
    std::vector<Surface> faces;
    std::vector<Node> nodes;

    int build(int first, int end) {
        Node node;
        node.first = first;
        node.end = end;
        Bounds centers;
        for (int i=first; i<end; ++i) {
            node.bounds.include(faces[i].bounds.lo);
            node.bounds.include(faces[i].bounds.hi);
            centers.include(faces[i].center);
        }
        if (end-first > 4) {
            Vec size = centers.hi-centers.lo;
            int axis = size.x > size.y ? 0 : 1;
            if (size.z > size.axis(axis)) axis = 2;
            int mid = first + (end-first)/2;
            std::nth_element(faces.begin()+first,faces.begin()+mid,faces.begin()+end,
                [axis](const Surface &a, const Surface &b) {
                    double x = a.center.axis(axis), y = b.center.axis(axis);
                    return x == y ? a.id < b.id : x < y;
                });
            node.left = build(first,mid);
            node.right = build(mid,end);
        }
        nodes.push_back(node);
        return int(nodes.size())-1;
    }

    int trace(int index, Vec o, Vec d, double &limit, bool any) const {
        const Node &node = nodes[index];
        if (!node.bounds.intersects(o,d,limit)) return -1;
        if (node.left >= 0) {
            int a = trace(node.left,o,d,limit,any);
            if (any && a >= 0) return a;
            int b = trace(node.right,o,d,limit,any);
            return b >= 0 ? b : a;
        }
        int hit = -1;
        for (int i=node.first; i<node.end; ++i) {
            if (faces[i].intersect(o,d,limit)) {
                hit = i;
                if (any) break;
            }
        }
        return hit;
    }
};
}

// Both studies use the full-resolution scene, including thin occluders that
// have no receiver in a subsampled display mesh.
static int populate(Scene &scene, const float *faces, int count, NLCancelled cancelled) {
    scene.faces.reserve(count);
    for (int i=0; i<count; ++i) {
        if ((i&1023)==0 && cancelled && cancelled()) return -1;
        const float *p = faces + 12ull*i;
        for (int j=0; j<12; ++j) if (!std::isfinite(p[j])) return -1;
        Vec a=read3(p), b=read3(p+3), c=read3(p+6), u=b-a, v=c-a, n=u.cross(v);
        double square = n.dot(n);
        if (square < 1e-30) continue;
        Surface face;
        face.id=i; face.a=a; face.color=read3(p+9); face.center=(a+b+c)*(1./3.);
        face.cross=n; face.normal=n.unit();
        face.dualU=v.cross(n)*(1./square);
        face.dualV=n.cross(u)*(1./square);
        face.bounds.include(a); face.bounds.include(b); face.bounds.include(c);
        scene.faces.push_back(face);
    }
    if (scene.faces.empty()) return -1;
    return scene.build(0,int(scene.faces.size()));
}

extern "C" int nl_visibility_stencil(const float *faces, int count, const float *queries,
                                     int samples, int side, float *blocked, NLCancelled cancelled) {
    if (!faces || !queries || !blocked || count<1 || samples<1 || side<2 || side>128) return 0;
    try {
        Scene scene;
        const int root=populate(scene,faces,count,cancelled);
        if (root<0) return 0;
        // Centre-sampled virtual probes give every method the same cohort.
        // Trace real distances to avoid classifying the originating triangle.
        for (int i=0;i<samples;++i) {
            if (cancelled && cancelled()) return 0;
            const Vec p=read3(queries+3ull*i);
            int cell[3]; double fraction[3];
            for (int a=0;a<3;++a) {
                if (!std::isfinite(p.axis(a))) return 0;
                const double q=std::min(double(side-1),std::max(0.,p.axis(a)*side-.5));
                cell[a]=int(q); fraction[a]=q-cell[a];
            }
            double mass=0;
            for (int k=0;k<8;++k) {
                double weight=1, v[3];
                for (int a=0;a<3;++a) {
                    int bit=(k>>a)&1;
                    weight*=bit ? fraction[a] : 1.-fraction[a];
                    v[a]=(cell[a]+bit+.5)/side;
                }
                if (weight<=0) continue;
                Vec delta=Vec{v[0],v[1],v[2]}-p;
                double distance=std::sqrt(delta.dot(delta)), limit=distance-0.00005;
                if (limit>0.00005 && scene.trace(root,p,delta*(1./distance),limit,true)>=0)
                    mass+=weight;
            }
            blocked[i]=float(std::min(1.,mass));
        }
        return 1;
    } catch (...) { return 0; }
}

extern "C" int nl_trace_reference(const float *faces, int count, const float *queries,
                                   const uint32_t *ids, int queryCount, int rays, int layers,
                                   float *rows, NLCancelled cancelled) {
    return nl_trace_reference_lights(faces,count,queries,ids,queryCount,rays,layers,nullptr,0,rows,cancelled);
}

extern "C" int nl_trace_reference_lights(const float *faces, int count, const float *queries,
                                          const uint32_t *ids, int queryCount, int rays, int layers,
                                          const float *rig, int rigCount,
                                          float *rows, NLCancelled cancelled) {
    if (!rig) return rigCount==0 ? nl_trace_reference_rig(faces,count,queries,ids,queryCount,rays,layers,nullptr,0,rows,cancelled) : 0;
    if (rigCount<1 || rigCount>256) return 0;
    try {
        // Seven floats per point light, widened to the 13-float layout.
        std::vector<float> wide(13ull*rigCount,0.f);
        for (int k=0;k<rigCount;++k) std::copy(rig+7ull*k,rig+7ull*k+7,wide.begin()+13ull*k);
        return nl_trace_reference_rig(faces,count,queries,ids,queryCount,rays,layers,wide.data(),rigCount,rows,cancelled);
    } catch (...) { return 0; }
}

extern "C" int nl_trace_reference_rig(const float *faces, int count, const float *queries,
                                       const uint32_t *ids, int queryCount, int rays, int layers,
                                       const float *rig, int rigCount,
                                       float *rows, NLCancelled cancelled) {
    constexpr int maxLights = 256;
    if (!faces || !queries || !ids || !rows || count<1 || queryCount<1 ||
        rays<1 || rays>256 || layers<1 || layers>32) return 0;
    if (rig ? (rigCount<1 || rigCount>maxLights) : rigCount!=0) return 0;
    try {
        Scene scene;
        const int root=populate(scene,faces,count,cancelled);
        if (root<0) return 0;
        constexpr double tau = 6.283185307179586;
        const int lightCount = rig ? rigCount : layers;
        std::vector<Vec> lights(lightCount), colors(lightCount), axes(lightCount);
        std::vector<double> coneScale(lightCount), coneOffset(lightCount);
        std::vector<int> slot(lightCount), kind(lightCount);
        for (int k=0;k<lightCount;++k) {
            if (rig) {
                const float *item=rig+13ull*k;
                for (int a=0;a<13;++a) if (!std::isfinite(item[a])) return 0;
                if (item[6]<0 || item[6]>=layers || item[6]!=std::floor(item[6])) return 0;
                if (item[7]!=0 && item[7]!=1 && item[7]!=2) return 0;
                lights[k]=read3(item);
                colors[k]=read3(item+3);
                slot[k]=int(item[6]);
                kind[k]=int(item[7]);
                axes[k]=read3(item+8);
                if (kind[k]!=0 && std::abs(axes[k].dot(axes[k])-1)>1e-3) return 0;
                coneScale[k]=item[11];
                coneOffset[k]=item[12];
                continue;
            }
            const double theta=tau*k/layers;
            lights[k]={.5+.29*std::cos(theta),.91,.48+.27*std::sin(theta)};
            colors[k]=(k%2) ? Vec{.57,.81,1} : Vec{1,.78,.51};
            slot[k]=k;
        }
        for (int id=0; id<queryCount; ++id) {
            if (cancelled && cancelled()) return 0;
            const float *query=queries+6ull*id;
            const Vec p=read3(query), n=read3(query+3);
            if (!(std::abs(n.dot(n)-1)<1e-4)) return 0;
            const Vec u=n.cross(std::abs(n.y)<.9 ? Vec{0,1,0} : Vec{1,0,0}).unit();
            const Vec v=n.cross(u), origin=p+n*.0001;
            Vec total[32]={};
            for (int j=0; j<rays; ++j) {
                const float phase=.61803398875f*j+.75487766f*(ids[id]%101);
                const double angle=tau*(phase-std::floor(phase)), r2=(j+.5)/rays;
                const Vec ray=n*std::sqrt(1-r2)+(u*std::cos(angle)+v*std::sin(angle))*std::sqrt(r2);
                double t=10;
                const int hit=scene.trace(root,origin,ray,t,false);
                if (hit < 0) continue;
                const Surface &other=scene.faces[hit];
                const Vec q=origin+ray*t;
                Vec normal=other.normal;
                if (normal.dot(ray)>0) normal=normal*(-1);
                for (int k=0; k<lightCount; ++k) {
                    Vec light; double weight, maxT;
                    if (kind[k]==2) {
                        // Parallel rays: no position and no distance falloff.
                        light=axes[k]*(-1);
                        const double cosTheta=std::min(1.,normal.dot(light));
                        if (cosTheta<=0) continue;
                        weight=.34*cosTheta;
                        maxT=10;
                    } else {
                        light=lights[k]-q;
                        const double d=std::max(.001,std::sqrt(light.dot(light)));
                        light=light*(1./d);
                        const double cosTheta=std::min(1.,normal.dot(light));
                        if (cosTheta<=0) continue;
                        weight=.34*cosTheta/(.08+d*d);
                        if (kind[k]==1) {
                            const double cone=std::min(1.,std::max(0.,-axes[k].dot(light)*coneScale[k]+coneOffset[k]));
                            if (cone<=0) continue;
                            weight*=cone*cone;
                        }
                        maxT=d-.0002;
                    }
                    if (scene.trace(root,q+normal*.0001,light,maxT,true)>=0) continue;
                    total[slot[k]]=total[slot[k]]+other.color*colors[k]*weight;
                }
            }
            float *row=rows+size_t(id)*(6+3*layers);
            std::copy(query,query+6,row);
            for (int k=0;k<layers;++k)
                for (int c=0;c<3;++c) row[6+3*k+c]=float(total[k].axis(c)/rays);
        }
        return 1;
    } catch (...) { return 0; }
}
