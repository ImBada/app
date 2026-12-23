#include "../../FXClockFace.h"

struct FXClockParameters {
    FX_SLOT float font;
    FX_SLOT float2 center;
    FX_SLOT float size;
    FX_SLOT float format;
    FX_SLOT float seconds;
    FX_SLOT float milliseconds;
    FX_SLOT float4 color;
    FX_SLOT float glow;
    FX_SLOT float dim;
};

static FXClockLine clockLine(FXTime time, constant FXClockParameters &params) {
    FXClockLine line;
    uint seconds_of_day = time.seconds;
    int hour = int(seconds_of_day / 3600 % 24);
    bool twelve = params.format > 0.5f;
    line.letter = twelve ? (hour < 12 ? 10 : 11) : 0;
    line.fields[0] = twelve ? (hour + 11) % 12 + 1 : hour;
    line.fields[1] = int(seconds_of_day / 60 % 60);
    line.fields[2] = int(seconds_of_day % 60);
    line.field_count = params.seconds > 0.5f ? 3 : 2;
    line.leading_zero = !twelve;
    line.decimals = params.seconds > 0.5f ? int(params.milliseconds + 0.5f) : 0;
    int milliseconds = clockThousandths(time);
    line.fraction = line.decimals == 1 ? milliseconds / 100 : line.decimals == 2 ? milliseconds / 10 : milliseconds;
    return line;
}

fragment float4 fxClock(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        texture2d<float> sheet [[texture(3)]],
                        constant FXUniforms &u [[buffer(0)]],
                        constant FXClockParameters &params [[buffer(1)]]) {
    // Without seconds the colon fades out and in once a second, so the clock still looks alive.
    float t = u.time.fraction;
    float colon = params.seconds > 0.5f ? 1 : 1 - 0.8f * smoothstep(0.45f, 0.6f, t) * (1 - smoothstep(0.88f, 1.0f, t));
    return clockDraw(in, input, sheet, u, clockLine(u.time, params), colon, params.center, params.size, params.color,
                     params.glow, params.dim);
}
