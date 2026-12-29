#ifndef VJDeckSnappy_h
#define VJDeckSnappy_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// How many bytes `input` (raw Snappy, as HAP has it) makes, or -1 when it does not say.
int64_t VJDeckSnappyDecodedSize(const uint8_t *input, size_t inputSize);

/// Decodes `input` to `output`. False when it is damaged or does not make exactly `outputSize` bytes.
/// Reads and writes nothing outside of the two.
bool VJDeckSnappyDecode(const uint8_t *input, size_t inputSize, uint8_t *output, size_t outputSize);

#endif
