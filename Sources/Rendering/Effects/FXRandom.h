#pragma once
#include "FXCommon.h"

// Random patterns hash the shared clock with integer PCG, which gives the same
// bits on every GPU and at any uptime, unlike sin-based hashes, so a deck
// preview and Master match.

// PCG hash (Jarzynski and Olano, "Hash Functions for GPU Rendering", 2020).
inline uint fxHash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline uint fxHash(uint a, uint b, uint c) {
    return fxHash(a ^ fxHash(b ^ fxHash(c)));
}

// Uniform in [0, 1).
inline float fxRandom(uint hash) {
    return float(hash >> 8) * (1.0f / 16777216.0f);
}

// Whole periods of the clock at the given rate. A rate of 0 holds period 0.
inline uint fxTick(float time, float rate) {
    return as_type<uint>(int(floor(time * rate)));
}
