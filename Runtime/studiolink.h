/* Studio Link 1.0 · C99 single-consumer receiver. See STUDIOLINK.md.
 * Include once per translation unit. macOS 27 or POSIX.1-2008 with openat. */
#ifndef STUDIO_LINK_H
#define STUDIO_LINK_H
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { SL_INVALID = -3, SL_REJECTED = -2, SL_IO = -1, SL_IDLE = 0, SL_READY = 1 };
enum { SL_MAX_SLOTS = 4096, SL_NAME = 65, SL_PATH = 64, SL_BUFFER = 32768 };

typedef struct {
    char assetId[SL_NAME], assetKind[24], authority[16], path[SL_PATH];
    char tool[32], toolVersion[24];
    uint64_t seq, bytes;
    uint32_t crc32, formatVersion;
} sl_ticket;

typedef struct {
    void *context;
    void *(*allocate)(void *, size_t);
    void (*release)(void *, void *);
} sl_allocator;

typedef struct {
    int dir, payload;
    sl_allocator allocator;
    uint64_t position, pending;
    size_t cursor, count;
    uint64_t seqs[SL_MAX_SLOTS];
    struct stat stamp;
    uint32_t table[256];
    unsigned char buffer[SL_BUFFER];
    int cached;
} sl_link;

static inline sl_link *sl_open(const char *dir, const sl_allocator *alloc) {
    if (!dir || (alloc && (!alloc->allocate || !alloc->release))) return NULL;
    int fd = open(dir, O_RDONLY|O_CLOEXEC|O_DIRECTORY|O_NOFOLLOW);
    struct stat st;
    if (fd < 0) return NULL;
    if (fstat(fd,&st) || st.st_uid != geteuid() || (st.st_mode & 0022)) { close(fd); return NULL; }
    sl_link *link = (sl_link *)(alloc ? alloc->allocate(alloc->context,sizeof(sl_link)) : malloc(sizeof(sl_link)));
    if (!link) { close(fd); return NULL; }
    memset(link,0,sizeof(*link));
    if (alloc) link->allocator = *alloc;
    link->dir = fd;
    link->payload = -1;
    for (unsigned i=0; i<256; ++i) {
        uint32_t v = i;
        for (int bit=0;bit<8;++bit) v=(v>>1) ^ ((v&1u) ? 0xedb88320u : 0u);
        link->table[i]=v;
    }
    return link;
}

static inline void sl_close(sl_link *link) {
    if (!link) return;
    if (link->payload >= 0) close(link->payload);
    close(link->dir);
    if (link->allocator.release) link->allocator.release(link->allocator.context,link); else free(link);
}

static inline int sl_regular(int dir, const char *name, off_t max) {
    int fd=openat(dir,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC);
    struct stat st;
    if (fd<0) return -1;
    if (fstat(fd,&st) || !S_ISREG(st.st_mode) || st.st_size<0 || st.st_size>max) {
        close(fd); errno=EINVAL; return -1;
    }
    return fd;
}

static inline int sl_bytes(int fd, void *dst, size_t size, off_t start) {
    unsigned char *p=(unsigned char *)dst;
    while (size) {
        ssize_t n=pread(fd,p,size,start);
        if (n<0 && errno==EINTR) continue;
        if (n<=0) return 0;
        p+=n; size-=(size_t)n; start+=n;
    }
    return 1;
}

static inline int sl_word(char c) {
    return (c>='0' && c<='9') || (c>='a' && c<='z') || (c>='A' && c<='Z') || c=='-' || c=='_';
}
static inline int sl_expect(const char **p,const char *lit) {
    while (*lit) if (*(*p)++ != *lit++) return 0;
    return 1;
}
static inline int sl_string(const char **p,char *dst,size_t cap,int dot) {
    size_t count=0;
    while (sl_word(**p) || (dot && **p=='.')) {
        if (count+1>=cap) return 0;
        dst[count++]=*(*p)++;
    }
    dst[count]=0;
    return count && *(*p)++=='"';
}
static inline int sl_number(const char **p,uint64_t *value) {
    if (**p<'0' || **p>'9') return 0;
    uint64_t n=0;
    if (**p=='0' && (*p)[1]>='0' && (*p)[1]<='9') return 0;
    do {
        unsigned int d=(unsigned)(**p-'0');
        if (n>(UINT64_MAX-d)/10u) return 0;
        n=n*10u+d;
        ++*p;
    } while (**p>='0' && **p<='9');
    *value=n;
    return 1;
}

/* Only the canonical protocol grammar is accepted. No paths are taken on trust. */
static inline int sl_decode(const char *p,sl_ticket *t) {
    uint64_t crc,version;
    if (!(sl_expect(&p,"{\"assetId\":\"") && sl_string(&p,t->assetId,sizeof(t->assetId),0)
       && sl_expect(&p,",\"assetKind\":\"") && sl_string(&p,t->assetKind,sizeof(t->assetKind),0)
       && sl_expect(&p,",\"authority\":\"") && sl_string(&p,t->authority,sizeof(t->authority),0)
       && sl_expect(&p,",\"bytes\":") && sl_number(&p,&t->bytes)
       && sl_expect(&p,",\"crc32\":") && sl_number(&p,&crc) && crc<=UINT32_MAX
       && sl_expect(&p,",\"format\":\"studiolink.ticket\",\"formatVersion\":")
       && sl_number(&p,&version) && version<=UINT32_MAX
       && sl_expect(&p,",\"path\":\"") && sl_string(&p,t->path,sizeof(t->path),1)
       && sl_expect(&p,",\"schemaVersion\":1,\"seq\":") && sl_number(&p,&t->seq)
       && sl_expect(&p,",\"tool\":\"") && sl_string(&p,t->tool,sizeof(t->tool),0)
       && sl_expect(&p,",\"toolVersion\":\"") && sl_string(&p,t->toolVersion,sizeof(t->toolVersion),1)
       && sl_expect(&p,"}") && !*p)) return 0;
    t->crc32=(uint32_t)crc;
    t->formatVersion=(uint32_t)version;
    char expected[SL_PATH];
    snprintf(expected,sizeof(expected),"asset-%llu.%s",(unsigned long long)t->seq,t->assetKind);
    return !strcmp(expected,t->path) && t->bytes>0 && t->bytes<=1073741824u &&
           !strcmp(t->authority,!strcmp(t->assetKind,"terrain_bundle") ? "simulation" : "presentation");
}

/* Hosts with only the original SVOB and SVOE decoders can opt out before
 * including the header. This affects just these two presentation kinds. */
#ifndef SL_SVO_MAX_VERSION
#define SL_SVO_MAX_VERSION 2
#endif
#if SL_SVO_MAX_VERSION != 1 && SL_SVO_MAX_VERSION != 2
#error "Set SL_SVO_MAX_VERSION to 1 or 2."
#endif

static inline unsigned sl_version_max(const sl_ticket *t) {
#define SL_MATCH(K,T,V) if (!strcmp(t->assetKind,K) && !strcmp(t->tool,T)) return V
    SL_MATCH("nmotion","neural-motion",3);
    SL_MATCH("nskinmodel","neural-skin",4);
    SL_MATCH("hapticrules","haptic-composer",2);
    SL_MATCH("nlight","neural-light",3);
    SL_MATCH("nlightcurves","neural-light",1);
    SL_MATCH("terrain_bundle","terrain-studio",1);
    SL_MATCH("terrain_scatter","terrain-studio",1);
    SL_MATCH("svo","svo-bake",SL_SVO_MAX_VERSION);
    SL_MATCH("svoedits","svo-bake",SL_SVO_MAX_VERSION);
    SL_MATCH("facetrack","face-animation",3);
    SL_MATCH("facestyle","face-animation",3);
#undef SL_MATCH
    return 0;
}

static inline int sl_same(const struct stat *a,const struct stat *b) {
#if defined(__APPLE__)
    return a->st_ino==b->st_ino && a->st_size==b->st_size && a->st_mtimespec.tv_sec==b->st_mtimespec.tv_sec &&
           a->st_mtimespec.tv_nsec==b->st_mtimespec.tv_nsec;
#else
    return a->st_ino==b->st_ino && a->st_size==b->st_size && a->st_mtim.tv_sec==b->st_mtim.tv_sec &&
           a->st_mtim.tv_nsec==b->st_mtim.tv_nsec;
#endif
}

static inline int sl_refresh(sl_link *l) {
    struct stat st;
    if (fstatat(l->dir,"head",&st,AT_SYMLINK_NOFOLLOW)) return errno==ENOENT ? SL_IDLE : SL_IO;
    if (l->cached && sl_same(&st,&l->stamp)) return SL_IDLE;
    int fd=sl_regular(l->dir,"head",SL_MAX_SLOTS*104);
    if (fd<0) return SL_IO;
    l->cached=0; l->count=0; l->cursor=0;
    char line[105];
    size_t used=0;
    uint64_t last=0, next=0;
    int ok=fstat(fd,&st)==0;
    while (ok) {
        ssize_t n=read(fd,l->buffer,sizeof(l->buffer));
        if (n<0 && errno==EINTR) continue;
        if (n<0) ok=0;
        if (n<=0) break;
        for (ssize_t i=0;i<n;++i) {
            unsigned char c=l->buffer[i];
            if (c!='\n') {
                if (used>=sizeof(line)-1 || (!sl_word((char)c) && c!=' ')) { ok=0; break; }
                line[used++]=(char)c;
                continue;
            }
            line[used]=0; used=0;
            const char *p=line;
            if (!sl_number(&p,&next) || next<=last || *p!=' ' || l->count>=SL_MAX_SLOTS) { ok=0; break; }
            last=next;
            if (next>l->position) l->seqs[l->count++]=next;
        }
    }
    close(fd);
    if (!ok || used || !last) { l->count=0; return SL_INVALID; }
    l->stamp=st; l->cached=1;
    return l->count ? SL_READY : SL_IDLE;
}

/* An outstanding ticket pins an open descriptor until sl_ack or sl_close.
 * It is borrowed. Use pread or dup if the host needs the payload later. */
static inline int sl_asset_fd(const sl_link *link) { return link ? link->payload : -1; }

static inline int sl_ack(sl_link *l,uint64_t seq,const char *status,const char *message) {
    if (!l || !seq || l->pending!=seq || !status || !message ||
        (strcmp(status,"applied") && strcmp(status,"rejected"))) return 0;
    char text[513],name[64],temp[64],json[1024];
    size_t used=0;
    for (size_t i=0;message[i];++i) {
        if (i>=256 || message[i]<32 || message[i]>126) return 0;
        if (message[i]=='"' || message[i]=='\\') text[used++]='\\';
        text[used++]=message[i];
    }
    text[used]=0;
    snprintf(name,sizeof(name),"ack-%llu.json",(unsigned long long)seq);
    snprintf(temp,sizeof(temp),".ack-%llu.tmp",(unsigned long long)seq);
    int size=snprintf(json,sizeof(json),"{\"format\":\"studiolink.ack\",\"message\":\"%s\",\"schemaVersion\":1,\"seq\":%llu,\"status\":\"%s\"}",text,(unsigned long long)seq,status);
    if (size<=0 || (size_t)size>=sizeof(json)) return 0;
    unlinkat(l->dir,temp,0);
    int fd=openat(l->dir,temp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
    if (fd<0) return 0;
    int ok=1, offset=0;
    while (offset<size) {
        ssize_t n=write(fd,json+offset,(size_t)(size-offset));
        if (n<0 && errno==EINTR) continue;
        if (n<=0) { ok=0; break; }
        offset+=(int)n;
    }
    if (ok && fsync(fd)) ok=0;
    if (close(fd)) ok=0;
    if (ok && linkat(l->dir,temp,l->dir,name,0)) ok=0;
    unlinkat(l->dir,temp,0);
    if (!ok) return 0;
    /* Avoid recreating an expired acknowledgement after a slow host swap. */
    snprintf(temp,sizeof(temp),"ticket-%llu.json",(unsigned long long)seq);
    struct stat st;
    if (fstatat(l->dir,temp,&st,AT_SYMLINK_NOFOLLOW) && errno==ENOENT) unlinkat(l->dir,name,0);
    if (l->payload>=0) close(l->payload);
    l->payload=-1; l->pending=0; l->position=seq;
    return 1;
}

static inline int sl_reject(sl_link *l,const char *reason) {
    if (sl_ack(l,l->pending,"rejected",reason)) return SL_REJECTED;
    if (l->payload>=0) close(l->payload);
    l->pending=0; l->payload=-1; l->count=0; l->cached=0;
    return SL_IO;
}

static inline int sl_poll(sl_link *l,sl_ticket *out) {
    if (!l || !out || l->pending) return SL_INVALID;
    memset(out,0,sizeof(*out));
    if (l->cursor>=l->count) {
        int result=sl_refresh(l);
        if (result!=SL_READY) return result;
    }
    while (l->cursor<l->count) {
        uint64_t seq=l->seqs[l->cursor++];
        char name[64],json[1025];
        struct stat st;
        snprintf(name,sizeof(name),"ack-%llu.json",(unsigned long long)seq);
        if (fstatat(l->dir,name,&st,AT_SYMLINK_NOFOLLOW)==0) {
            if (!S_ISREG(st.st_mode)) { --l->cursor; return SL_INVALID; }
            l->position=seq; continue;
        }
        if (errno!=ENOENT) { --l->cursor; return SL_IO; }
        snprintf(name,sizeof(name),"ticket-%llu.json",(unsigned long long)seq);
        int fd=sl_regular(l->dir,name,sizeof(json)-1);
        if (fd<0) {
            if (errno==ENOENT && fstatat(l->dir,"head",&st,AT_SYMLINK_NOFOLLOW)==0 && !sl_same(&st,&l->stamp)) {
                l->count=0; l->cached=0; return SL_IDLE;
            }
            --l->cursor; return SL_IO;
        }
        int ok=fstat(fd,&st)==0 && st.st_size>0 && st.st_size<(off_t)sizeof(json) &&
               sl_bytes(fd,json,(size_t)st.st_size,0);
        close(fd);
        if (!ok) { --l->cursor; return SL_IO; }
        json[st.st_size]=0;
        l->pending=seq;
        if (memchr(json,0,(size_t)st.st_size) || !sl_decode(json,out) || out->seq!=seq)
            return sl_reject(l,"invalid ticket or authority");
        const unsigned maximum=sl_version_max(out);
        if (!out->formatVersion || out->formatVersion>maximum) {
            if (maximum && !strcmp(out->tool,"svo-bake")) {
                char reason[96];
                snprintf(reason,sizeof(reason),"unsupported %s formatVersion %u (maximum %u)",
                         out->assetKind,(unsigned)out->formatVersion,maximum);
                return sl_reject(l,reason);
            }
            return sl_reject(l,"unsupported formatVersion or asset kind");
        }
        fd=sl_regular(l->dir,out->path,1073741824);
        l->payload=fd;
        if (fd<0 || fstat(fd,&st) || (uint64_t)st.st_size!=out->bytes)
            return sl_reject(l,"missing asset or byte count mismatch");
        uint32_t crc=0xffffffffu;
        off_t offset=0;
        while (offset<st.st_size) {
            size_t n=(size_t)(st.st_size-offset);
            if (n>sizeof(l->buffer)) n=sizeof(l->buffer);
            if (!sl_bytes(fd,l->buffer,n,offset)) return sl_reject(l,"asset read failed");
            for (size_t i=0;i<n;++i) crc=(crc>>8)^l->table[(crc^l->buffer[i])&255u];
            offset+=(off_t)n;
        }
        if ((crc^0xffffffffu)!=out->crc32) return sl_reject(l,"CRC32 mismatch");
        return SL_READY;
    }
    return SL_IDLE;
}

/* Iterate a mapped SLB1 envelope without copying or allocating. Use the
 * callback only after a complete, successful validation pass for every entry. */
typedef struct {
    const unsigned char *next;
    size_t remaining;
    uint32_t count;
    char previous[128];
} sl_bundle;
typedef struct {
    char path[128];
    const unsigned char *data;
    size_t bytes;
} sl_member;

static inline uint64_t sl_le(const unsigned char *p,unsigned n) {
    uint64_t v=0;
    for (unsigned i=0;i<n;++i) v|=(uint64_t)p[i]<<(8*i);
    return v;
}

static inline int sl_bundle_next(sl_bundle *b,sl_member *m) {
    if (!b || !m) return SL_INVALID;
    if (!b->count) return b->remaining==0 ? SL_IDLE : SL_INVALID;
    if (b->remaining<10) return SL_INVALID;
    size_t name=(size_t)sl_le(b->next,2);
    uint64_t size=sl_le(b->next+2,8);
    if (!name || name>=sizeof(m->path) || name>b->remaining-10 || size>b->remaining-10-name) return SL_INVALID;
    memcpy(m->path,b->next+10,name); m->path[name]=0;
    size_t start=!strncmp(m->path,"scatter/",8) ? 8 : 0;
    if (!strncmp(m->path,"volume/",7)) {
        if (strcmp(m->path,"volume/bricks.json") && strcmp(m->path,"volume/sdf.i16") &&
            strcmp(m->path,"volume/material.u8")) return SL_INVALID;
        start=7;
    }
    if (start>=name || m->path[start]=='.' || strcmp(m->path,b->previous)<=0) return SL_INVALID;
    for (size_t i=start;i<name;++i) if (!(sl_word(m->path[i]) || m->path[i]=='.')) return SL_INVALID;
    memcpy(b->previous,m->path,name+1);
    m->data=b->next+10+name; m->bytes=(size_t)size;
    b->next=m->data+m->bytes; b->remaining-=10+name+m->bytes; --b->count;
    return SL_READY;
}

static inline int sl_bundle_open(sl_bundle *b,const void *bytes,size_t length) {
    if (!b || !bytes || length<8 || memcmp(bytes,"SLB1",4)) return 0;
    sl_bundle tmp;
    memset(&tmp,0,sizeof(tmp));
    tmp.next=(const unsigned char *)bytes+8;
    tmp.remaining=length-8;
    tmp.count=(uint32_t)sl_le(tmp.next-4,4);
    if (tmp.count<1 || tmp.count>64) return 0;
    sl_member entry;
    sl_bundle cursor=tmp;
    int result,found=0,volumes=0,geometry=0;
    while ((result=sl_bundle_next(&cursor,&entry))==SL_READY) {
        if (!strcmp(entry.path,"manifest.json") && entry.bytes) found=1;
        if ((!strcmp(entry.path,"height.u16") || !strcmp(entry.path,"scene.gltf")) && entry.bytes) ++geometry;
        if (!strncmp(entry.path,"volume/",7)) {
            if (!entry.bytes) return 0;
            ++volumes;
        }
    }
    if (result!=SL_IDLE || !found || (volumes && (volumes!=3 || geometry!=2))) return 0;
    *b=tmp;
    return 1;
}

#ifdef __cplusplus
}
#endif
#endif
