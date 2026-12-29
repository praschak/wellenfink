#ifndef ApolloLiveRadio_Bridging_Header_h
#define ApolloLiveRadio_Bridging_Header_h

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int apollo_stft_roundtrip(const float *input, int frame_count, float *output, float *max_absolute_error);
void *apollo_stft_create(void);
void apollo_stft_destroy(void *plan);
int apollo_stft_analyze(void *plan, const float *input, int channels, int frame_count, float *real, float *imaginary);
int apollo_stft_synthesize(void *plan, const float *real, const float *imaginary, int channels, int frame_count, float *output);
int apollo_benchmark_physical_footprint(uint64_t *current, uint64_t *lifetimeMaximum, uint64_t *intervalMaximum);

#ifdef __cplusplus
}
#endif

#endif
