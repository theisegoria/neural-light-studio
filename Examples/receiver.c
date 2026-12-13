/* Offline test host. It deliberately never authorises simulation updates. */
#include "studiolink.h"
#include <sys/mman.h>

int main(int argc,char **argv) {
    if (argc!=2) { fprintf(stderr,"usage: receiver /path/to/channel\n"); return 2; }
    sl_link *link=sl_open(argv[1],NULL);
    if (!link) { perror("sl_open"); return 1; }
    int errors=0;
    for (;;) {
        sl_ticket t;
        int result=sl_poll(link,&t);
        if (result==SL_IDLE) break;
        if (result==SL_REJECTED) { ++errors; continue; }
        if (result!=SL_READY) { fprintf(stderr,"poll failed: %d\n",result); ++errors; break; }
        printf("%llu %s %s %s %llu bytes\n",(unsigned long long)t.seq,t.tool,t.assetKind,t.assetId,(unsigned long long)t.bytes);
        if (!strncmp(t.assetKind,"terrain_",8)) {
            void *bytes=mmap(NULL,(size_t)t.bytes,PROT_READ,MAP_PRIVATE,sl_asset_fd(link),0);
            sl_bundle b;
            int valid=bytes!=MAP_FAILED && sl_bundle_open(&b,bytes,(size_t)t.bytes);
            if (valid) {
                sl_member m;
                while (sl_bundle_next(&b,&m)==SL_READY) printf("  %s %zu\n",m.path,m.bytes);
            } else ++errors;
            if (bytes!=MAP_FAILED) munmap(bytes,(size_t)t.bytes);
        }
        /* Replace this diagnostic with your own format reader and frame-boundary swap. */
        const char *why=!strcmp(t.authority,"simulation") ? "simulation requires an authoritative host" : "inspection only";
        if (!sl_ack(link,t.seq,"rejected",why)) { ++errors; break; }
    }
    sl_close(link);
    return errors ? 1 : 0;
}
