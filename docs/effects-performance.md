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
