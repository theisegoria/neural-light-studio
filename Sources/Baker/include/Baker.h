#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Input rows: normalized position, normal, then three irradiance channels per layer. */
void nl_train(const float *rows, int count, int side, int layers, int passes, uint32_t seed, unsigned char *result);
#ifdef __cplusplus
}
#endif
