#include "VJDeckSnappy.h"

#include <string.h>

// https://github.com/google/snappy/blob/main/format_description.txt
// In C, and optimized in Debug too (project.yml): every frame of a HAP video goes through it.

/// The size at the start: 7 bits a byte, lowest first. Returns the bytes it takes, or 0.
static size_t readSize(const uint8_t *input, size_t inputSize, uint32_t *size) {
    uint64_t value = 0;
    for (size_t i = 0; i < 5 && i < inputSize; i++) {
        value |= (uint64_t)(input[i] & 0x7F) << (7 * i);
        if (input[i] & 0x80) continue;
        if (value > UINT32_MAX) return 0;
        *size = (uint32_t)value;
        return i + 1;
    }
    return 0;
}

int64_t VJDeckSnappyDecodedSize(const uint8_t *input, size_t inputSize) {
    uint32_t size;
    return readSize(input, inputSize, &size) ? (int64_t)size : -1;
}

bool VJDeckSnappyDecode(const uint8_t *input, size_t inputSize, uint8_t *output, size_t outputSize) {
    uint32_t size;
    const size_t header = readSize(input, inputSize, &size);
    if (header == 0 || size != outputSize) return false;

    const uint8_t *in = input + header;
    const uint8_t *const inEnd = input + inputSize;
    uint8_t *out = output;
    uint8_t *const outEnd = output + outputSize;

    while (in < inEnd) {
        const uint8_t tag = *in++;
        size_t length = (tag >> 2) + 1;

        if ((tag & 3) == 0) {
            if (length > 60) {
                const size_t bytes = length - 60;
                if ((size_t)(inEnd - in) < bytes) return false;
                length = 0;
                for (size_t i = 0; i < bytes; i++) length |= (size_t)in[i] << (8 * i);
                length += 1;
                in += bytes;
            }
            if ((size_t)(inEnd - in) < length || (size_t)(outEnd - out) < length) return false;
            if (length <= 16 && inEnd - in >= 16 && outEnd - out >= 16) {
                memcpy(out, in, 16);
            } else {
                memcpy(out, in, length);
            }
            in += length;
            out += length;
            continue;
        }

        size_t offset;
        switch (tag & 3) {
        case 1:
            if (inEnd - in < 1) return false;
            length = ((tag >> 2) & 7) + 4;
            offset = (size_t)(tag >> 5) << 8 | in[0];
            in += 1;
            break;
        case 2:
            if (inEnd - in < 2) return false;
            offset = (size_t)in[0] | (size_t)in[1] << 8;
            in += 2;
            break;
        default:
            if (inEnd - in < 4) return false;
            offset = (size_t)in[0] | (size_t)in[1] << 8 | (size_t)in[2] << 16 | (size_t)in[3] << 24;
            in += 4;
            break;
        }
        if (offset == 0 || offset > (size_t)(out - output) || length > (size_t)(outEnd - out)) return false;

        // At most 64 bytes, which may repeat what they write themselves. In steps no longer than the
        // offset, which can write up to 15 bytes too many where there is room for them.
        const uint8_t *from = out - offset;
        if (offset >= 16 && (size_t)(outEnd - out) >= length + 15) {
            for (size_t i = 0; i < length; i += 16) memcpy(out + i, from + i, 16);
        } else if (offset >= 8 && (size_t)(outEnd - out) >= length + 7) {
            for (size_t i = 0; i < length; i += 8) memcpy(out + i, from + i, 8);
        } else {
            for (size_t i = 0; i < length; i++) out[i] = from[i];
        }
        out += length;
    }
    return out == outEnd;
}
