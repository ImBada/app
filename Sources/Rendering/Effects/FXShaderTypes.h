#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef metal::float2 FXFloat2;
typedef metal::float4 FXFloat4;
#else
#include <simd/simd.h>
typedef simd_float2 FXFloat2;
typedef simd_float4 FXFloat4;
#endif

#define FX_PARAMETER_COUNT 8
// ASCII Art's glyph atlas holds this many tones per character set, from the
// least ink to the most (FXASCIIArt.swift).
#define FX_ASCII_TONES 10
// Clamped frame edge around level 0 of a pyramid, in level 0 texels on every
// side: one texel of the deepest level, so each level clamps like the frame.
#define FX_PYRAMID_MARGIN 64
// Most past frames one step can keep (FXDefinition.frames).
#define FX_FRAME_CAPACITY 16
// Most ages an effect resolves once per frame (FXFrameHistory.taps).
#define FX_FRAME_TAPS 8

// Shader time, split so a frame interval stays exact at any uptime. A single
// float would step in 1/16 s after six days. Shaders read it through fxPhase
// and fxTick (FXCommon.h). For an effect whose speed is set in beats
// (FXBeatSnap) it counts cycles, which wrap below 0, and that speed is 1 or -1.
typedef struct {
    unsigned int seconds;
    // 0 up to, not including, 1.
    float fraction;
} FXTime;

typedef struct {
    float mix;
    unsigned int blendMode;
    FXTime time;
    float aspect;
    FXFloat2 resolution;
    // Pyramid level the scratch passes of the current step render at.
    unsigned int level;
    // Seconds since a Feedback step last wrote its history, clamped to
    // 0...0.1. 0 on its first frame and for steps without history.
    float historyAge;
#ifndef __METAL_VERSION__
    // One slot per parameter, in definition order. Shaders do not see them here:
    // each effect reads them by name from its own struct at buffer 1 (FXCommon.h).
    FXFloat4 parameters[FX_PARAMETER_COUNT];
#endif
} FXUniforms;

// The past inputs an effect with FXDefinition.frames reads at texture 4, a
// texture2d_array, from buffer 2. Newest first: slices[i] was stored ages[i]
// seconds before this frame. There is always at least one. taps[i] is the
// slice closest to the definition's i-th tap age, found on the CPU.
typedef struct {
    float ages[FX_FRAME_CAPACITY];
    unsigned int slices[FX_FRAME_CAPACITY];
    unsigned int taps[FX_FRAME_TAPS];
    unsigned int count;
} FXFrames;
