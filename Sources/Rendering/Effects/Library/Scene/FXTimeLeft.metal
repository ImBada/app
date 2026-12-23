#include "../../FXClockFace.h"

struct FXTimeLeftParameters {
    FX_SLOT float until;
    FX_SLOT float font;
    FX_SLOT float2 center;
    FX_SLOT float size;
    FX_SLOT float minus;
    FX_SLOT float milliseconds;
    FX_SLOT float4 color;
    FX_SLOT float glow;
    FX_SLOT float dim;
};

// How long it stays at zero before it counts to the next day's time, in seconds.
constant constexpr int timeLeftHold = 3600;

static FXClockLine timeLeftLine(FXTime time, constant FXTimeLeftParameters &params) {
    constexpr int day = 86400;
    // Whole seconds from the start of this one. A second counts until it is over, so zero comes
    // exactly on time, and this and Clock always add up.
    int left = (int(rint(params.until)) - int(time.seconds % uint(day)) + day) % day;
    bool passed = left == 0 || left > day - timeLeftHold;
    int decimals = int(params.milliseconds + 0.5f);
    int unit = decimals == 0 ? 1 : decimals == 1 ? 10 : decimals == 2 ? 100 : 1000;
    int count = passed ? 0 : left * unit - clockThousandths(time) / (1000 / unit);

    FXClockLine line;
    int seconds = count / unit;
    line.fields[0] = seconds / 3600;
    line.fields[1] = seconds / 60 % 60;
    line.fields[2] = seconds % 60;
    line.field_count = 3;
    line.leading_zero = true;
    line.decimals = decimals;
    line.fraction = count % unit;
    line.letter = 0;
    // Its room stays at zero, so the digits do not move.
    line.sign_room = params.minus > 0.5f;
    line.minus = line.sign_room && count > 0;
    return line;
}

fragment float4 fxTimeLeft(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           texture2d<float> sheet [[texture(3)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXTimeLeftParameters &params [[buffer(1)]]) {
    return clockDraw(in, input, sheet, u, timeLeftLine(u.time, params), 1, params.center, params.size, params.color,
                     params.glow, params.dim);
}
