#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Input rows: normalized position, normal, then three irradiance channels per layer. */
typedef int (*NLEpoch)(void *, int, float);
int nl_train(const float *rows, int count, int side, int layers, int passes, uint32_t seed, unsigned char *result, NLEpoch progress, void *context);

/* Matching training rows for the base and one alternate pose. The shared
   decoder and base grids use the same output layout as nl_train. */
int nl_train_conditioned(const float *rows, const float *condition, int count, int side, int layers,
                         int passes, unsigned char *result, NLEpoch progress);

/* Warm start from a validated NLGT payload (after its 64-byte header).
   Only the three latent grids are optimized. Decoder weights remain identical. */
int nl_fit_grids(const float *rows, int count, int side, int layers, int passes, unsigned char *payload, NLEpoch progress);

/* Optional polish of a validated state patch. Both payloads omit their
   64-byte header. Supply only training rows in stable receiver order. */
typedef struct {
    int fit_count, check_count, selected_pass;
    double before_mse, after_mse;
} NLRefinement;
int nl_refine_grids_rgb(const float *rows, int count, int side, int layers, int passes,
                        uint32_t mask, const unsigned char *base, unsigned char *payload,
                        NLRefinement *report, NLEpoch progress);

/* Optional, bounded second stage for a refined multi-layer endpoint.
   The same training split checks each layer and their sum at unit gain. */
typedef struct {
    NLRefinement individual;
    double before_mix_mse, after_mix_mse;
} NLBalance;
int nl_balance_passes(int count, int layers);
int nl_balance_grids_rgb(const float *rows, int count, int side, int layers,
                         uint32_t mask, const unsigned char *base, unsigned char *payload,
                         NLBalance *report, NLEpoch progress);

/* Independent CPU reference. Each face has 12 floats (A, B, C, albedo). Each
   query has six (center, normal). Global IDs keep subsampled rays identical.
   Output uses the same 6 + 3*layers row layout as the Metal sampler. */
typedef int (*NLCancelled)(void);
/* For each normalized XYZ point, sum trilinear weights of virtual probe
   centres occluded by an intervening triangle. One output float per point. */
int nl_visibility_stencil(const float *faces, int face_count, const float *queries,
                          int samples, int side, float *blocked, NLCancelled cancelled);
int nl_trace_reference(const float *faces, int face_count, const float *queries,
                       const uint32_t *ids, int query_count, int rays, int layers,
                       float *rows, NLCancelled cancelled);
/* The same tracer with an explicit rig. Each light has seven floats: XYZ in
   bake-cube units, linear RGB and a layer index below `layers`. Lights that
   share a layer are summed. A null `lights` selects the built-in ring. */
int nl_trace_reference_lights(const float *faces, int face_count, const float *queries,
                              const uint32_t *ids, int query_count, int rays, int layers,
                              const float *lights, int light_count,
                              float *rows, NLCancelled cancelled);
/* The same tracer with point, spot and directional lights. Each light has 13
   floats: XYZ in bake-cube units, linear RGB, a layer index below `layers`, a
   kind (0 point, 1 spot, 2 directional), the unit direction the light points
   along, then the cone scale and offset of KHR_lights_punctual:
   scale = 1 / max(0.001, cos(inner) - cos(outer)), offset = -cos(outer) * scale.
   A point light ignores the last five values. A directional light ignores its
   position and has no distance falloff. */
int nl_trace_reference_rig(const float *faces, int face_count, const float *queries,
                           const uint32_t *ids, int query_count, int rays, int layers,
                           const float *lights, int light_count,
                           float *rows, NLCancelled cancelled);
#ifdef __cplusplus
}
#endif
