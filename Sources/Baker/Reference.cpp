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

extern "C" int nl_trace_reference(const float *faces, int count, const float *queries,
                                   const uint32_t *ids, int queryCount, int rays, int layers,
                                   float *rows, NLCancelled cancelled) {
    if (!faces || !queries || !ids || !rows || count<1 || queryCount<1 ||
        rays<1 || rays>256 || layers<1 || layers>32) return 0;
    try {
        Scene scene;
        scene.faces.reserve(count);
        for (int i=0; i<count; ++i) {
            if ((i&1023)==0 && cancelled && cancelled()) return 0;
            const float *p = faces + 12ull*i;
            for (int j=0; j<12; ++j) if (!std::isfinite(p[j])) return 0;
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
        if (scene.faces.empty()) return 0;
        const int root=scene.build(0,int(scene.faces.size()));
        constexpr double tau = 6.283185307179586;
        Vec lights[32], colors[32];
        for (int k=0;k<layers;++k) {
            const double theta=tau*k/layers;
            lights[k]={.5+.29*std::cos(theta),.91,.48+.27*std::sin(theta)};
            colors[k]=(k%2) ? Vec{.57,.81,1} : Vec{1,.78,.51};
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
                for (int k=0; k<layers; ++k) {
                    Vec light=lights[k]-q;
                    const double d=std::max(.001,std::sqrt(light.dot(light)));
                    light=light*(1./d);
                    const double cosTheta=std::min(1.,normal.dot(light));
                    if (cosTheta<=0) continue;
                    double maxT=d-.0002;
                    if (scene.trace(root,q+normal*.0001,light,maxT,true)>=0) continue;
                    total[k]=total[k]+other.color*colors[k]*(.34*cosTheta/(.08+d*d));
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
