# Effects GPU timings

Times are milliseconds per frame for one enabled effect. The two values in each
resolution column are the median and the 95th percentile of command-buffer GPU
elapsed time.

## Color

| Effect | Passes | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) | Machine | Date |
| --- | ---: | ---: | ---: | --- | --- |
| Color Adjust | 1 | 0.138 / 0.755 | 0.706 / 10.329 | MacBook Air M5 | 2026-12-13 |
| Duotone | 1 | 0.112 / 0.783 | 0.647 / 10.011 | MacBook Air M5 | 2026-12-13 |
| Invert (RGB) | 1 | 0.115 / 0.676 | 0.702 / 10.207 | MacBook Air M5 | 2026-12-13 |
| Posterize | 1 | 0.122 / 3.148 | 0.699 / 9.765 | MacBook Air M5 | 2026-12-13 |
| Luma Key | 1 | 0.132 / 1.249 | 0.758 / 9.541 | MacBook Air M5 | 2026-12-13 |
| Invert (Luma only) | 1 | 0.129 / 0.800 | 0.700 / 9.934 | MacBook Air M5 | 2026-12-13 |

### Method

- Apple M5, 10 GPU cores, 24 GB unified memory, macOS 27.2.1. A temporary
  optimized Swift harness used the app's Release Metal library and `FXProcessor`.
- Each case rendered the same opaque, seeded pseudorandom `.bgra8Unorm` texture
  into a reusable private texture at source resolution. Each command buffer
  contained one pass. The harness waited for completion before submitting the
  next buffer and measured `(gpuEndTime - gpuStartTime) * 1000`. The interval
  excludes input generation, decoding, presentation, Syphon and CPU readback.
- Three runs interleaved the six cases in table order at each resolution.
  Each run discarded 40 warm-up frames per case and recorded the next 200.
  The table pools all 600 samples per cell, taking the mean of the middle
  pair for the median and the 570th sorted value for p95. No outliers were removed.
- All cases used Normal blend and 100% Mix. Color Adjust used brightness +0.1,
  contrast 1.2, saturation 0.75, gamma 1.2 and hue +45° to exercise every stage.
  Other effects used their defaults except for the second Invert channel.

At 4K, every case had a median below 0.8 ms and a p95 above 9 ms. The GPU was
shared with the desktop. These elapsed times include any scheduling interruptions
during execution, and the measurements do not isolate the cause of the spikes.
Measure a whole chain separately when estimating the live frame budget.

## Geometry

| Effect | Passes | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) | Machine | Date |
| --- | ---: | ---: | ---: | --- | --- |
| Transform | 1 | 0.120 / 0.168 | 0.570 / 1.406 | MacBook Air M5 | 2026-12-13 |
| Mirror | 1 | 0.111 / 0.180 | 0.594 / 1.405 | MacBook Air M5 | 2026-12-13 |
| Kaleidoscope | 1 | 0.125 / 0.243 | 0.568 / 1.316 | MacBook Air M5 | 2026-12-13 |
| Tile | 1 | 0.611 / 0.821 | 2.447 / 4.537 | MacBook Air M5 | 2026-12-13 |
| Wave Warp | 1 | 0.108 / 0.177 | 0.509 / 1.358 | MacBook Air M5 | 2026-12-13 |
| Pixelate | 1 | 0.099 / 0.162 | 0.350 / 0.973 | MacBook Air M5 | 2026-12-13 |

### Method

- Same machine, harness, input texture, warm-up, run count and statistics as
  the Color table above (three interleaved runs, 600 pooled samples per cell,
  no outliers removed), using the Release Metal library built from the #125
  commit.
- Settings: Transform position (0.55, 0.5), scale 0.75, rotation 30°;
  Mirror Quad; Kaleidoscope defaults (6 segments); Tile 3 × 3 with Mirror on;
  Wave Warp amount 0.05 with other defaults; Pixelate default (0.02).
  Normal blend and 100% Mix throughout.

Tile is the outlier. At n × n, neighbouring output pixels read source texels n
apart in each axis, so texture-cache reuse falls roughly with n². The cost comes
from memory access, not shader math, and a GPU-private (tiled) input helps only
slightly. Medians from a separate 200-frame check (shared input unless noted):

| Tile n × n | 1920 × 1080 (ms) | 3840 × 2160 (ms) | 3840 × 2160, private input (ms) |
| --- | ---: | ---: | ---: |
| 1 × 1 | — | 0.540 | 0.442 |
| 3 × 3 | — | 2.940 | 2.315 |
| 4 × 4 | 1.232 | 4.269 | — |
| 8 × 8 | 3.713 | 17.913 | 15.687 |
| 16 × 16 | 10.328 | 74.073 | 60.432 |

High tile counts at 4K exceed a 60 Hz frame on their own. Fixing this needs a
downscaled copy of the input (or a mip chain) before the tile pass, which the
single-pass Tile does not have yet. Pixelate is the cheapest Geometry effect
because neighbouring pixels in a block read the same texel. The 4K p95 values
in the main table are much lower than in the Color run, with the same method,
which again points to scheduling noise on a shared GPU rather than per-effect
cost.
