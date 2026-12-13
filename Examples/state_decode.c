/* Sample a validated NLGT 3 file at a floor receiver in Shutters.gltf.
   cc -std=c99 -I Runtime Examples/state_decode.c -lm -o state_decode
   ./state_decode States.nlight 1 0 0.5 0 */
#include "nlight_decoder.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc < 3 || argc > 66) {
        fputs("usage: state_decode States.nlight weight [weight ...]\n", stderr);
        return 2;
    }
    float weights[64], rgb[3];
    for (int i = 2; i < argc; ++i) {
        char *end;
        errno = 0;
        weights[i - 2] = strtof(argv[i], &end);
        if (errno || end == argv[i] || *end) return 2;
    }
    FILE *file = fopen(argv[1], "rb");
    if (!file) { perror(argv[1]); return 1; }
    int status = 1;
    void *data = NULL, *storage = NULL;
    if (fseek(file, 0, SEEK_END)) goto done;
    long length = ftell(file);
    if (length < 64 || length > 64 * 1024 * 1024 || fseek(file, 0, SEEK_SET)) goto done;
    size_t size = (size_t)length;
    data = malloc(size);
    if (!data || fread(data, 1, size, file) != size) goto done;
    size_t capacity = nl_state_bytes(data, size);
    if (!capacity || !nl_state_weights(data, weights, (size_t)argc - 2)) goto done;
    storage = malloc(capacity);
    if (!storage || !nl_state_prepare(data, size, NULL, storage, capacity)) goto done;

    /* Keep storage alive between frames. NULL gains give each lamp unit gain. */
    const float p[3] = {0.7f, 0, 1}, n[3] = {0, 1, 0};
    nl_decode_states(data, storage, weights, p, n, NULL, rgb);
    printf("%.9g %.9g %.9g\n", rgb[0], rgb[1], rgb[2]);
    status = 0;
done:
    if (status) fputs("Check the lighting file and supply one weight per variant.\n", stderr);
    free(storage);
    free(data);
    fclose(file);
    return status;
}
