#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Input rows: normalized position, normal, then three irradiance channels per layer. */
typedef int (*NLEpoch)(void *, int, float);
int nl_train(const float *rows, int count, int side, int layers, int passes, uint32_t seed, unsigned char *result, NLEpoch progress, void *context);
#ifdef __cplusplus
}
#endif
