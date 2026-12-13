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
| Transform (before mips) | 1 | 0.120 / 0.168 | 0.570 / 1.406 | MacBook Air M5 | 2026-12-13 |
| Mirror | 1 | 0.111 / 0.180 | 0.594 / 1.405 | MacBook Air M5 | 2026-12-13 |
| Kaleidoscope | 1 | 0.125 / 0.243 | 0.568 / 1.316 | MacBook Air M5 | 2026-12-13 |
| Tile (before mips) | 1 | 0.611 / 0.821 | 2.447 / 4.537 | MacBook Air M5 | 2026-12-13 |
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
- The Transform and Tile rows were measured as plain single passes. Both now
  take the mip path below at these settings.

Pixelate is the cheapest Geometry effect because neighbouring pixels in a block
read the same texel. The 4K p95 values in this table are much lower than in the
Color run, with the same method, which again points to scheduling noise on a
shared GPU rather than per-effect cost.

### Tile and Transform with mips

Tile with more than one column or row and Transform below scale 1 sample a mip
chain of their input. After another effect, the processor generates mips on
that effect's output in place. As the first step, it does the same on an input
that already has mip levels. It draws any other input into a mipmapped pair
texture first. This table measured the copy path for every first step. The
anisotropic Tile below renders square counts the same as when this table was
measured (bit-identical at powers of two, within 1/255 otherwise), so these
timings still apply.

| Case | Work per frame | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) | Before, single pass, 1080p / 4K median (ms) |
| --- | --- | ---: | ---: | ---: |
| Invert alone (reference) | 1 pass | 0.196 / 1.416 | 0.660 / 8.383 | |
| Tile 2 × 2, first step | copy + mips + pass | 0.378 / 6.928 | 1.997 / 10.738 | — |
| Tile 2 × 2, after Invert | Invert + mips + pass | 0.437 / 7.052 | 2.030 / 10.823 | |
| Tile 4 × 4, first step | copy + mips + pass | 0.417 / 6.910 | 1.817 / 10.787 | 1.232 / 4.269 |
| Tile 4 × 4, after Invert | Invert + mips + pass | 0.409 / 6.442 | 1.815 / 10.532 | |
| Tile 8 × 8, first step | copy + mips + pass | 0.402 / 7.387 | 1.743 / 10.578 | 3.713 / 17.913 |
| Tile 8 × 8, after Invert | Invert + mips + pass | 0.402 / 7.291 | 1.739 / 10.500 | |
| Tile 16 × 16, first step | copy + mips + pass | 0.402 / 6.976 | 1.715 / 10.488 | 10.328 / 74.073 |
| Tile 16 × 16, after Invert | Invert + mips + pass | 0.397 / 7.286 | 1.726 / 10.393 | |
| Transform scale 0.5, first step | copy + mips + pass | 0.391 / 7.190 | 1.698 / 10.382 | |
| Transform scale 0.5, after Invert | Invert + mips + pass | 0.387 / 7.157 | 1.727 / 10.507 | |
| Transform table settings, first step | copy + mips + pass | 0.390 / 7.249 | 2.002 / 10.386 | 0.120 / 0.570 |

- Same harness, input and statistics, from the Release Metal library of the mip
  commit. One `FXProcessor` per case, so changing chains never reallocates.
  Tiles have Mirror off and equal columns and rows. "After Invert" chains are
  Invert (RGB) then the effect, so they include the Invert pass.
- The last row is a separate set of three runs, with Invert alone at
  0.214 / 0.638 ms in that set. The Tile "before" medians come from a
  single-pass check of the #125 commit on the same machine (shared input,
  200 frames). The Transform one is its row in the table above.
- `generateMipmaps` alone on a 4K private texture holding the same noise took
  0.37–0.44 ms median in two 600-frame runs (0.08–0.11 ms at 1080p).

The pass itself no longer depends on the tile count, because each level
is read at roughly one texel per output pixel. At 4K, the cost splits into the
copy or preceding effect (about 0.6 ms), mip generation (about 0.4 ms) and the
pass (0.7–1.0 ms, slowest at 2 × 2, which reads the largest level). The
1080p p95 values in this run were much higher than in the main table with
the same method. Only one of the three runs had a clean 1080p tail, so treat
these p95 values as scheduling noise.

### In-place mips and anisotropic Tile

DeckFXOutput's conversion texture has mip levels while the chain contains Tile
or Transform, so NV12, P010 and Syphon decks skip the copy. BGRA pixel buffers
(swizzled views) and the Master composite still go through the copy.

| First step, 3840 × 2160 unless noted | Converted input, in place: median / p95 (ms) | BGRA input, copy: median / p95 (ms) |
| --- | ---: | ---: |
| Invert alone (reference) | 0.783 / 9.233 | |
| Tile 16 × 16 | 1.089 / 9.739 | 1.611 / 10.676 |
| Transform scale 0.75 | 1.063 / 9.946 | 1.589 / 10.551 |
| Tile 3 × 1 | 1.460 / 10.417 | 2.091 / 11.107 |
| Tile 16 × 1 | 4.232 / 12.376 | 5.659 / 13.303 |
| Tile 16 × 16, 1920 × 1080 | 0.274 / 6.968 | 0.377 / 6.757 |
| Transform scale 0.75, 1920 × 1080 | 0.285 / 6.331 | 0.365 / 5.802 |
| Tile 3 × 1, 1920 × 1080 | 0.348 / 7.367 | 0.435 / 7.672 |
| Tile 16 × 1, 1920 × 1080 | 0.707 / 6.742 | 0.798 / 7.974 |

- Same harness and statistics, from the Release Metal library of the in-place
  commit. Each in-place case used its own private mipmapped texture holding the
  noise, standing in for the conversion texture. The conversion pass itself is
  not included, because those decks run it with or without FX.
- A first set of three runs, under heavier desktop load (load average up to
  22), was slower across the board: Invert alone took 0.915 ms and Tile 16 × 1
  in place 9.1 ms at 4K. The table uses the second set. Invert alone here was
  also slower than in the earlier tables (0.66 ms), so compare rows within
  this table.

Skipping the copy saves about 0.5–0.6 ms per 4K frame. Master FX still pays it
for a first-step Tile or shrinking Transform, because its composite has no mip
levels.

Non-square tiles filter anisotropically with constant gradients. The level
comes from the shorter axis, so 3 × 1 keeps full vertical resolution. The cost
grows with the ratio, because each output pixel then reads up to 16 full-level
texels along the longer axis, about 16 times the frame for 16 × 1. That case
is also the most sensitive to memory contention. Medians of three alternating
rounds, 100 frames each, converted input at 4K, with the anisotropy limit
compiled in at 4, 8 and 16:

| `max_anisotropy` | 3 × 1 (ms) | 8 × 1 (ms) | 16 × 1 (ms) | 16 × 16 (ms) | Vertical resolution at 16 × 1 |
| ---: | ---: | ---: | ---: | ---: | --- |
| 16 (shipped) | 1.38–1.47 | 1.94–2.04 | 3.10–3.45 | 1.08–1.15 | full |
| 8 | 1.36–1.49 | 1.90–2.07 | 1.71–1.84 | 1.05–1.12 | half |
| 4 | 1.32–1.59 | 1.16–1.34 | 1.11–1.29 | 0.93–1.10 | quarter (half at 8 × 1) |

