# Effects GPU timings

Times are milliseconds per frame for one enabled effect, from command-buffer
GPU elapsed time (`gpuEndTime - gpuStartTime`). The reference table below is
the one to compare against. Later sections keep older measurements.

## Reference: the first 19 effects in one session

Measured with `scripts/fx-bench.sh` (defaults) on 2026-12-14: one session,
every effect of the time at its default settings, frames committed at 60 Hz
without waiting for the GPU, as the app's display links do. Each cell is the
median / 95th percentile of 540 frames. Invert is the usual reference for a
single-pass, one-tap effect. Tile was measured before it skipped its dry read
(see [Skipping the dry read](#skipping-the-dry-read)), which took about 0.1 ms
off its 4K median. Categories are as they were then: Pixelate has since moved to
Stylize.

| Effect | Category | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) |
| --- | --- | ---: | ---: |
| Color Adjust | Color | 0.289 / 9.45 | 1.101 / 6.73 |
| Duotone | Color | 0.227 / 4.69 | 0.856 / 8.97 |
| Invert | Color | 0.278 / 5.75 | 1.050 / 5.69 |
| Posterize | Color | 0.254 / 5.67 | 0.954 / 12.22 |
| Luma Key | Color | 0.240 / 0.39 | 1.770 / 12.24 |
| Transform | Geometry | 0.239 / 7.23 | 0.915 / 13.46 |
| Mirror | Geometry | 0.190 / 4.92 | 0.709 / 4.64 |
| Kaleidoscope | Geometry | 0.339 / 3.40 | 1.296 / 12.82 |
| Tile | Geometry | 0.599 / 0.92 | 2.105 / 11.81 |
| Wave Warp | Geometry | 0.270 / 2.66 | 1.013 / 13.02 |
| Pixelate | Geometry | 0.233 / 9.84 | 0.856 / 8.21 |
| Blur | Blur · Light | 0.777 / 10.81 | 2.348 / 12.96 |
| Glow | Blur · Light | 0.837 / 10.94 | 2.486 / 11.51 |
| Edge Detect | Blur · Light | 0.719 / 3.07 | 2.821 / 12.39 |
| RGB Shift | Glitch · Motion | 0.264 / 9.61 | 0.980 / 12.27 |
| Glitch | Glitch · Motion | 0.527 / 10.32 | 2.028 / 12.92 |
| VHS | Glitch · Motion | 0.910 / 11.43 | 3.610 / 12.97 |
| Feedback | Glitch · Motion | 0.342 / 5.04 | 1.301 / 12.72 |
| Strobe | Glitch · Motion | 0.183 / 7.84 | 0.677 / 9.12 |

The same session also ran the other two paces. Medians only (ms):

| Effect | 60 Hz 1080p | 60 Hz 4K | 120 Hz 1080p | 120 Hz 4K | Waiting 1080p | Waiting 4K |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Color Adjust | 0.289 | 1.101 | 0.300 | 1.139 | 0.099 | 0.306 |
| Duotone | 0.227 | 0.856 | 0.231 | 0.871 | 0.079 | 0.284 |
| Invert | 0.278 | 1.050 | 0.281 | 1.050 | 0.084 | 0.328 |
| Posterize | 0.254 | 0.954 | 0.179 | 0.692 | 0.075 | 0.315 |
| Luma Key | 0.240 | 1.770 | 0.243 | 0.748 | 0.066 | 0.310 |
| Transform | 0.239 | 0.915 | 0.237 | 0.912 | 0.062 | 0.299 |
| Mirror | 0.190 | 0.709 | 0.189 | 0.704 | 0.050 | 0.238 |
| Kaleidoscope | 0.339 | 1.296 | 0.337 | 1.288 | 0.081 | 0.403 |
| Tile | 0.599 | 2.105 | 0.421 | 1.165 | 0.145 | 0.724 |
| Wave Warp | 0.270 | 1.013 | 0.269 | 1.013 | 0.067 | 0.361 |
| Pixelate | 0.233 | 0.856 | 0.235 | 0.645 | 0.060 | 0.310 |
| Blur | 0.777 | 2.348 | 0.780 | 1.255 | 0.197 | 0.839 |
| Glow | 0.837 | 2.486 | 0.816 | 1.381 | 0.231 | 0.962 |
| Edge Detect | 0.719 | 2.821 | 0.719 | 2.810 | 0.212 | 1.081 |
| RGB Shift | 0.264 | 0.980 | 0.257 | 0.726 | 0.081 | 0.369 |
| Glitch | 0.527 | 2.028 | 0.529 | 1.414 | 0.145 | 0.694 |
| VHS | 0.910 | 3.610 | 1.912 | 2.447 | 0.261 | 1.252 |
| Feedback | 0.342 | 1.301 | 0.341 | 1.085 | 0.100 | 0.454 |
| Strobe | 0.183 | 0.677 | 0.382 | 0.670 | 0.054 | 0.235 |

Waiting for each buffer, the older method, gave medians about a third of the
paced ones (a factor of 2.9 at 4K and 3.6 at 1080p, median over the effects)
and a p95 of at most 0.27 ms at 1080p and 1.42 ms at 4K. Paced at 60 or
120 Hz, most effects had a p95 between 5 and 13 ms at either size. Paced
frames leave the GPU idle between short bursts, which plausibly runs it at a
lower clock, and the 120 Hz medians were no lower than the 60 Hz ones. These
measurements do not isolate either cause. For the live frame budget, use the
paced medians. The paced p95 includes the stalls a frame can meet in the app.

Encoding and committing took 0.05–0.19 ms of CPU time per frame at 1080p and
0.07–0.22 ms at 4K (medians), with Tile, Blur and Glow highest.

### Method

- `scripts/fx-bench.sh [--size 1080p|4k|both] [--pace 60|120|none]` builds
  VJDeck in Release for its Metal library, compiles the app's `FXChain`,
  `FXDefinition`, `FXPipelines` and `FXProcessor` with `-O` into a small bench
  app, and prints the tables. It is not part of the test target.
- Input: eight frames of ffmpeg's `testsrc2` pattern (moving color bars, a
  gradient, shapes and a counter), 0.25 s apart, uploaded once into private,
  render-target textures like a deck's conversion texture or Master's
  composite. Frames cycle every draw. Unlike the seeded noise of the older
  tables, this content leaves the GPU's lossless texture compression effective.
- Each case is one effect at its defaults in an otherwise empty chain, with a
  fresh `FXProcessor`. Three runs interleaved all 19 cases at both sizes, in
  table order. Each case discarded 30 warm-up frames per run and recorded the
  next 180. A paced frame is committed on a `mach_wait_until` schedule and
  never waited for; GPU times come from completion handlers. Shader time is
  the wall clock, so animated effects move as they do in the app.
- Median: mean of the middle pair. p95: nearest rank (the 513th of 540
  sorted values). No outliers were removed.
- Apple M5 (Mac17,4), 10 GPU cores, 24 GB, macOS 27.2.1, with two external
  5120 × 2880 displays and the built-in one off. The main display ran at
  60 Hz, the other at 30 Hz. Load average 7.0 → 3.7 during the 60 Hz run, 5.4 → 3.4 at 120 Hz
  and 5.8 → 5.5 waiting. Thermal state `fair` throughout.

### Added later: Chroma Key

Measured on 2026-12-15 at 17:16 with the same tool and defaults, all 20
effects in one session, so not in the reference one. Its GPU clock matched
the reference: the other 19 medians came within 5% of the reference ones at
1080p and within 6% at 4K, apart from Luma Key and Glitch at 4K (0.51 and
0.70 times). The reference's own 120 Hz medians for those two, 0.748 and
1.414 ms, are also far below its 60 Hz ones.

| Effect | 1080p median / p95 (ms) | 4K median / p95 (ms) |
| --- | ---: | ---: |
| Invert | 0.277 / 0.28 | 1.051 / 1.10 |
| Luma Key | 0.238 / 0.25 | 0.897 / 7.46 |
| Chroma Key | 0.353 / 1.78 | 1.349 / 1.54 |

Chroma Key took 1.5 times Luma Key's median and 1.3 times Invert's at both
sizes: one tap, like them, with more arithmetic. The load average was 31 at
the start, from the Release build just before, and 8.4 at the end.

### Added later: ASCII Art and Halftone

Measured on 2026-12-15 between 19:03 and 19:10. Other apps kept the GPU 46–85%
busy all evening (`Device Utilization %` from `ioreg`). Two full 22-effect
runs at 17:56 and 18:04 drifted by up to 9 times on single rows, so they are
not used here. Instead, fx-bench timed five effects with `--runs 20 --frames
30 --warmup 10`, so the cases alternate more often. The Metal library was
compiled from this branch's shaders. The table keeps the two sets where Invert
came within 4% of the reference. Their p95 values, 5–13 ms, show the other
apps' work, so they are left out.

| Effect | 1080p median, two sets (ms) | 4K median, two sets (ms) |
| --- | ---: | ---: |
| Invert | 0.290, 0.283 | 1.091, 1.084 |
| Pixelate | 0.243, 0.243 | 0.910, 0.822 |
| Tile | 0.583, 0.567 | 2.021, 1.590 |
| ASCII Art | 0.728, 0.513 | 2.494, 1.878 |
| Halftone | 0.852, 0.841 | 2.962, 2.693 |

Both effects read a cell's mean from mips of their input, so each frame pays
for the copy and mip generation as Tile does. That puts them at 0.9–1.7 times
Tile's median and in the range of Blur, Glow, Edge Detect and VHS in the
reference table. Halftone's defaults draw the Mono screen. CMYK reads four
screens.

#### Fixed mip levels

The first version sampled the mean and the glyphs with explicit gradients
(anisotropic for ASCII Art's mean), and Halftone's circle computed its
corner caps for every pixel. Removing one piece at a time, in sets alternating
with the first version, found these costs:

- ASCII Art's glyph read: about 1.2 ms at 4K. A cell has the atlas's shape,
  so one fixed level fits both axes and gives the same result as the
  gradients.
- ASCII Art's anisotropic mean: 0.2–0.4 ms at 1080p. At the level of the
  cell's width, linear filtering already reaches the cell's height.
- Halftone's corner caps (`acos` and `sqrt`): about 0.1 ms at 1080p and
  0.4 ms at 4K. They now run only past the cell's sides, where a dot meets its
  neighbours.

| Median (ms) | First version, 1080p | Fixed levels, 1080p | First version, 4K | Fixed levels, 4K |
| --- | ---: | ---: | ---: | ---: |
| ASCII Art | 0.730–1.061 | 0.513–0.728 | 2.931–3.184 | 1.878–2.494 |
| Halftone | 0.892–0.903 | 0.841–0.852 | 2.764–3.229 | 2.693–2.962 |

In a separate 1080p-only check with three alternating rounds, reading the
glyphs and Halftone's mean at a fixed level, with the caps only past the
sides, took ASCII Art from 1.046–1.061 to 0.891–0.901 ms and Halftone from
0.879–0.881 to 0.836–0.847 ms. That check kept the anisotropic mean.

### Added later: Time Glitch and Echo

Measured on 2026-12-15 between 21:19 and 21:32 with the same tool and
defaults (Echo: 4 echoes 100 ms apart, Average; Time Glitch: RGB, 300 ms,
2 Hz). Other builds and test runs kept the machine busy: the load average was
4–12 and Invert's median 1.5–4.5 times the reference one. The paced run at
that load was too noisy to use (Invert 0.52 ms at 1080p), so the table gives
the three runs that waited for each buffer, each a whole session of all 22
effects, as median / p95 (ms). Compare the new effects with Feedback in the
same run, not with the reference table.

| Run (load at start) | Effect | 1920 × 1080 | 3840 × 2160 |
| --- | --- | ---: | ---: |
| 21:19 (11.9) | Feedback | 0.292 / 4.34 | 0.894 / 8.33 |
|  | Time Glitch | 0.314 / 7.03 | 0.727 / 8.25 |
|  | Echo | 0.649 / 6.77 | 1.867 / 11.03 |
| 21:20 (6.6) | Feedback | 0.280 / 5.50 | 0.802 / 9.51 |
|  | Time Glitch | 0.297 / 6.09 | 0.705 / 7.99 |
|  | Echo | 0.555 / 5.81 | 1.585 / 11.84 |
| 21:31 (4.1) | Feedback | 0.363 / 5.67 | 0.831 / 9.43 |
|  | Time Glitch | 0.475 / 5.27 | 0.797 / 8.73 |
|  | Echo | 0.624 / 6.80 | 1.822 / 13.60 |

Time Glitch took 1.1–1.3 times Feedback's median at 1080p and 0.8–1.0 times
at 4K: the input and two stored frames. Echo took 1.7–2.2 times Feedback's
median at either size: the input and four stored frames. Encoding and
committing took at most 0.022 ms of CPU time (medians), like the other
effects. Re-measure both on an idle machine with `scripts/fx-bench.sh`.

Both effects store their input in a ring of frames at most 1920 × 1088, so a
4K source is stored at 1920 × 1080 and every frame they read is a quarter of
the 4K input's size. A stored frame is written once per interval (Echo 0.1 s,
Time Glitch 20 ms), on the display frame closest to a grid of that interval,
so most frames only read. A source halved more than once, such as
8K, is stored with four taps instead of one.

Picking the stored frame closest to each delay matters. With a linear search
over the stored frames in every pixel, Echo's default four echoes took
1.2 ms at 1080p and 5.0 ms at 4K in the same kind of run (Feedback 0.13 and
0.58 ms). Unrolled into selects it took 0.49 and 2.6 ms, and as a binary
search 0.52 and 2.2 ms. Delays that are the same
for the whole frame (`FXFrameHistory.taps`: Echo's echoes, Time Glitch's RGB
delays) are now resolved once a frame on the CPU, and only Time Glitch's
Block mode searches per pixel, with a four-step binary search.

Memory per effect, allocated off the render thread when the effect first
draws, kept while it is bypassed, and freed when it is removed. When the
source size changes, the old ring keeps the effect drawing until one of the
new size is ready, the stored frames are copied over (at most 16 draws, once),
and only one allocation per effect runs at a time. A failed allocation is
tried again a second later.

| Effect | Stored frames | Up to 1920 × 1088 source | 3840 × 2160 source | 1280 × 720 source |
| --- | ---: | ---: | ---: | ---: |
| Echo | 9 | 74.6 MB (1080p) | 74.6 MB | 33.2 MB |
| Time Glitch | 16 | 132.7 MB (1080p) | 132.7 MB | 59.0 MB |

### Added later: Displace

Measured on 2026-12-16 between 02:22 and 02:42 with no other VJDeck or build
running, but other apps kept the GPU 75–92% busy (`Device Utilization %` from
`ioreg`). A full paced run of all 25 effects at 02:22 drifted by up to 14
times on single rows (Glitch 9.9 ms at 4K, Strobe 1.56 ms at 1080p), and
three paced sets of four effects with `--runs 20 --frames 30 --warmup 10`
drifted by up to 6 times, so neither is used. Instead the table gives four
sets of the same four effects that waited for each buffer (`--pace none`),
which kept the GPU clock up: Invert's median there is a quarter to a third of
the reference one, so compare the rows with each other, not with the
reference table. Displace reads the clip four frames on as the other deck's
picture (`scripts/fx-bench` passes it for every deck a chain reads).

| Effect | 1080p median, four sets (ms) | 4K median, four sets (ms) |
| --- | ---: | ---: |
| Invert | 0.074, 0.082, 0.078, 0.079 | 0.277, 0.315, 0.292, 0.309 |
| Wave Warp | 0.070, 0.076, 0.071, 0.074 | 0.261, 0.295, 0.276, 0.287 |
| Displace (Luma, default) | 0.081, 0.089, 0.082, 0.085 | 0.319, 0.354, 0.336, 0.347 |
| Displace (Red/Green) | 0.081, 0.090, 0.083, 0.084 | 0.341, 0.379, 0.364, 0.372 |

Displace took 1.05–1.09 times Invert's median at 1080p and 1.12–1.15 times at
4K in every set, and 1.15–1.21 times Wave Warp's, which computes its offset
from a sine instead of reading it from another texture. Red/Green
matched Luma at 1080p and took 7% more at 4K. In the noisy paced run at 02:22
it came within 8% of Wave Warp at both sizes (0.292 and 0.818 ms against 0.270
and 0.759), which puts it near 0.30 ms at 1080p and 1.15 ms at 4K at the
reference's clock. Encoding and committing took 0.11 ms of CPU time (medians),
like Wave Warp.

A deck without effects that another deck reads also converts its frame to
upright BGRA for the reader, once a frame, in the same buffer. For an NV12
frame that is one draw, timed by a separate harness with the app's
`videoQuadVertex` and `yuvToRGBFragment` on the same clip as NV12, in three
sets of 180 frames waiting for each buffer, alongside the sets above: 0.054,
0.060 and 0.065 ms at 1080p and 0.192, 0.238 and 0.257 ms at 4K, about 0.8
times Invert's median. A deck with effects converts its frame anyway, and a
BGRA frame is read in place, so neither pays this. A deck that no chain reads
pays nothing: chains without Displace take the old path, with no other
deck's lock or frame.

### Added later: Countdown

Measured on 2026-12-23 at 01:10 with other apps keeping the GPU 40–45% busy
(`Device Utilization %` from `ioreg`), by a separate harness with the app's
`FXProcessor`, at the defaults, on a still picture. `scripts/fx-bench` only
reaches the small numbers, which come first. Each cell is the median of 60
frames (90 when paced) held at that moment, in two sets.

| Moment (seconds after it appears) | 1080p, waiting (ms) | 4K, waiting (ms) | 1080p, paced at 60 Hz (ms) |
| --- | ---: | ---: | ---: |
| Invert, for comparison | 0.19, 0.09 | 0.26, 0.25 | 0.28, 0.28 |
| 5.5, a small number | 0.46, 0.21 | 0.77, 0.80 | 0.88, 0.87 |
| 20.1, 10 arriving | 1.71, 0.95 | 3.77, 3.91 | 3.98, 4.01 |
| 22.1, 8 arriving | 0.95, 0.94 | 3.65, 3.96 | 3.88, 3.86 |
| 29.8, the end of 1 | 0.88, 0.98 | 3.69, 3.69 | 3.92, 3.90 |
| 30.3, the text arriving | 1.03, 1.12 | 4.29, 4.24 | 4.35, 4.34 |
| 32, the most sparks and paper | 1.38, 1.48 | 5.91, 5.39 | 5.68, 5.63 |
| 40, the text later on | 0.95, 0.99 | 3.84, 3.78 | 3.97, 3.99 |

It is the most expensive effect: about 10 to 16 times Invert once the big
numbers start. The paced column is higher because the GPU clock drops between
frames. The half-size pass marks where sparks and paper are, and the final pass
works them out only there, which took the frame at 32 s from 2.0–2.6 to about
1.2 ms at full clock and changed no pixel at the nine moments compared. Making
its shapes takes 40–60 ms of the pipelines' setup in an optimized build, on the
compile queue.

### Added later: Clock

Measured on 2026-12-23 at about 16:10 with `scripts/fx-bench.sh --pace none --runs 2
--frames 60 --warmup 10` and a Debug Metal library, while other builds ran. It
draws in one pass that samples each digit once. Medians in the first run, on a
slower GPU clock: 1.20 ms at 1080p and 2.02 ms at 4K, against 0.28 and 0.57 for
Invert and 0.82 and 1.33 for Glow. In the second: 0.06 ms at both sizes,
against 0.04 and 0.05 for Invert and 0.09 and 0.12 for Glow.

### Added later: Title

Measured on 2026-12-23 at about 22:01 in the same way, with a Release Metal library.
It draws in one pass that samples its text twice. Medians in the first run:
0.16 ms at 1080p and 0.96 ms at 4K, against 0.15 and 0.31 for Invert, 0.22 and
1.12 for Glow and 0.35 and 2.12 for Clock. In the second, on a faster GPU clock:
0.03 and 0.06 ms, against 0.02 and 0.03 for Invert.

A text or font is set on a background queue. In an optimized build, changing the font took
11–12 ms for Clock's and Time Left's characters and 28 ms for Countdown's digits and text.

### Added later: Browser Source

Measured on 2026-12-24 at about 21:20 with the command given for Clock, with a still picture
as the page, while other builds ran. It draws in one pass that samples the page once. GPU
medians: 0.21 ms at 1080p and 0.43 ms at 4K, against 0.21 and 0.51 for Invert, 0.45 and 0.96
for Title and 0.89 and 1.19 for Glow. Encoding and committing took 0.03 and 0.06 ms of CPU
time (medians).

The page itself costs more than drawing it. Chromium renders it in processes of its own, at
most 60 times a second, and only while the effect is in an open deck's chain, or in Master's
while Master Output is open. Memory of all processes with a simple animated page at
1920 × 1080, by a separate program with the app's CEF code: 284 MB with one page, most of it
Chromium itself, then 366, 428 and 491 MB with two, three and four. Effects with the same
page and settings share one where **Turning on** is **Keep running**. A page that is loaded
again instead opens when its effect first turns on.

A page's picture arrives a few milliseconds after it was asked for, not always in time for
the next frame. The effect therefore draws the newest picture that had arrived when the page
was last asked for one. All readers get the same picture, at even intervals, up to about a
frame later than the page made it.

## Preset switches

Loading a preset replaces the whole chain in one snapshot. The pipelines are
built at launch, so a switch builds none. On its first frame, the processor
allocates what the new chain needs and the old one lacked: the half-size
pyramid pair for Blur and Glow and one history texture per Feedback. It frees
them when a chain without those effects arrives. Wash below is
Blur + Glow + Feedback and Dark is Glitch + VHS + Kaleidoscope. Every switch
into Wash therefore allocates on the render thread, and every switch into Dark
frees.

CPU time is `process` plus `commit` on the render thread, in milliseconds.
Steady frames are frames 10–29 after every switch.

| Into | Size | Steady median / p95 | Cold switch median / max | Warm switch median / max |
| --- | --- | ---: | ---: | ---: |
| Wash | 1920 × 1080 | 0.065 / 0.20 | 0.206 / 0.60 | 0.108 / 0.90 |
| Dark | 1920 × 1080 | 0.022 / 0.10 | 0.066 / 0.20 | 0.036 / 0.31 |
| Wash | 3840 × 2160 | 0.083 / 0.31 | 0.270 / 0.65 | 0.139 / 1.74 |
| Dark | 3840 × 2160 | 0.027 / 0.14 | 0.069 / 0.33 | 0.043 / 0.81 |

GPU time is command-buffer elapsed time in milliseconds. Frame 0 is the
switch frame, pooled over cold and warm switches.

| Into | Size | Frame 0 median | Frame 1 median | Steady median | Cold switch median | Over 8.3 ms: steady / cold / warm |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Wash | 1920 × 1080 | 0.95 | 0.97 | 0.85 | 1.00 | 5.0% / 0% / 5.7% |
| Dark | 1920 × 1080 | 0.70 | 0.69 | 0.69 | 0.83 | 3.8% / 0% / 4.3% |
| Wash | 3840 × 2160 | 3.23 | 4.16 | 3.42 | 3.15 | 19.9% / 16.7% / 22.8% |
| Dark | 3840 × 2160 | 3.39 | 3.09 | 3.11 | 3.13 | 18.2% / 13.3% / 16.3% |

- Same machine as above. A temporary harness, compiled with `-O`, used
  `FXChain`, `FXDefinition`, `FXPipelines` and `FXProcessor` from the preset
  commit and the app's Release Metal library. The shaders had not changed since
  the Glitch · Motion commit. All effects used their defaults, Normal blend and
  100% Mix. The input was the seeded pseudorandom texture of the earlier
  per-effect tables below.
- Each process created its `FXProcessor`, which compiles every pipeline as the
  app does at launch. It then drew 120 frames of its first preset, then 21
  phases of 30 frames that alternated between the two presets. Each phase used
  a fresh copy with new instance IDs, as loading a preset does. Phase 1 is the
  cold switch, the first switch in the process. Phases 2–21 are warm switches.
  Frames were 1/120 s apart on the shader clock. The harness waited for each
  command buffer to complete before encoding the next.
- 120 processes: 30 for each starting preset at each size. Each preset and size
  had 30 cold switches, 600 warm switches and 12,600 steady frames. The load
  average was 5.5–12 during the runs. No outliers were removed.

No switch came near the 8.3 ms frame budget of a 120 Hz display. The slowest
switch frame encoded in 1.74 ms on the CPU, and the slowest cold switch in
0.65 ms. Switch frames exceeded 8.3 ms of GPU time about as often as steady
frames did, so those overruns match the desktop spikes noted under the
earlier Color table. By median, a switch into Wash, which allocates, took 0.14–0.19 ms
more CPU time than a steady frame when cold and 0.04–0.06 ms more when warm.
At 4K, the frame after it took 0.74 ms more GPU time than the steady median.
These measurements do not show why. Because the cold switch
stays within budget, the processor does not prepare resources before a switch.

## Idle release

A chain with no steps, because it is empty or every effect is off, keeps the
processor's textures for `FXProcessor.idleRelease` (30 s) and then releases
them: the pair, the pyramid, Feedback's storage, frame rings and, on a deck,
the conversion texture (#140). An effect turned back on within that time finds
them. Measured on 2026-12-17:

- `makeTexture` for a private 3840 × 2160 texture took 0.012 ms median on the
  CPU, 0.07 ms at most. The memory is not mapped yet: the process footprint
  grew only when the GPU first drew into the texture.
- That first use is what costs. A frame drawing into a new set of three 4K and
  two 1080p textures took 11.1 ms from commit to completion (median, p90
  17.2 ms), against 2.5 ms for the next frame into the same set.
- Marking textures volatile or empty instead of releasing them left the
  footprint unchanged, and an emptied texture paid the same first-use cost
  (11.7 ms for three 4K textures). Dropping the textures took 0.03 ms.

So the textures that replace released ones are made on a background queue and
cleared once on a command queue of their own (`FXTexturePreparation`), and the
chain shows its input until they are ready. The first textures, and those for
a new frame size, are still made on the render thread.

| Blur + Glow added back at 4K after a release | First frame with effects, median / p90 | Over 16.7 ms | Frames before the effects show |
| --- | ---: | ---: | ---: |
| Made on the render thread | 11.1 / 17.8 ms, 10.3 / 27.7 ms | 10 of 28 | 0 |
| Prepared | 6.5 / 7.7 ms, 6.0 / 10.9 ms | 1 of 30 | 1–4 |
| Later frames, either way | 4.1–5.5 / 11.6–14.1 ms | 2–5% | |

Metal's allocated size was 67.3 MB before the effects, 191.1 MB with them
(91.4 MB in the processor and 33.2 MB of conversion texture) and 67.3 MB again
after the release, in every cycle. The process footprint was 271 MB with the
effects and 147 MB after the release (medians), against 127–159 MB before them
in different runs.

- A temporary harness, compiled with `-O` and `VJDECK_TESTING`, used
  `FXChain`, `FXDefinition`, `FXPipelines` and `FXProcessor` with the Debug
  build's Metal library. A failed preparation forced the render-thread path,
  which then showed the effects one frame late as well; the table counts what
  a release without preparation would show.
- Each frame drew one 3840 × 2160 `testsrc2` frame into a stand-in for the
  deck's conversion texture, ran Blur and Glow at their defaults and drew the
  result into a 4K target, at 60 Hz, waiting for each command buffer. Each
  cycle drew 120 frames with the effects and 30 without, moved the shader
  clock 30 s ahead, then drew 90 more frames without, so Metal had 1.5 s to
  free the memory. The modes alternated, 15 cycles each, in two runs.
- The load average was 4.7–6, except in the last cycles of the first run,
  when other builds raised it to 52. The frame times in the table are from
  both runs.

In the app (Release build, `VJDECK_FRAME_STATS=1`, 2026-12-17), deck 1 played
a silent 3840 × 2160 60 fps clip with a Syphon receiver attached, so its chain
ran at source size. OSC turned Blur and Glow on and off.

- The footprint rose by 124–143 MB with the effects. 40–42 s after turning
  them off it was back to where it was before them, or lower, in all eight
  release cycles of two app sessions: 298 → 411–431 → 286–287 MB in the first,
  348 → 444–491 → 304–348 MB in the second.
- A receiver logging every gap over 31 ms between the deck's Syphon frames
  saw, in the 2 s after turning the effects back on, 0, 1, 0, 0 and 0 gaps
  after a release. That matches the rate away from any edit (0.20 per 2 s).
  Turning them back on within 30 s, with the textures kept, gave one gap each
  time (5 of 5), and the very first time, with textures made on the render
  thread, one 45 ms gap. FrameStats' 10 s windows held 0–2 drops around the
  edits and 0–4 away from them.
- Closing the Master window used to leave its preview rendering into the
  closed window, so Master kept its effect textures. It now drops the
  window's content, as a deck window does. With Blur and Glow on Master at
  1080p, the footprint fell from 340 to 306 MB on closing and to 276 MB 30 s
  later.

## Chain edits and render locks

A mapped knob can publish a chain up to 120 times a second. Each Master edit
used to take both Master renderers' render locks on the main thread. Now a
renderer takes its lock only when the edit changes the chain's
`historySignature`: the Feedback, Strobe, Echo and Time Glitch steps, the
number of Feedback effects and which Echo and Time Glitch effects the chain
holds, which is all `prepareHistory` acts on. The render thread prepares
every snapshot it draws, so value edits need nothing on the main thread.
A deck edit still takes its deck's lock, because the snapshot swap needs it.

| Sweep of 5000 CC, three runs | Main-thread publishing | Lock waits on the main thread |
| --- | ---: | --- |
| Master, before | 6.85 / 7.19 / 10.64 ms (11.5–17.9 µs per publish) | 1190 per sweep, 0.36–0.80 ms in total, longest 47–76 µs |
| Master, after | 5.88 / 6.50 / 6.61 ms (9.9–11.1 µs per publish) | none |
| Deck, unchanged (six runs) | 5.96–10.25 ms (10.0–17.2 µs per publish) | 594–595 per sweep, 0.03–0.30 ms in total, longest 20–124 µs, none over 1 ms |

- Debug test build. An `FXMappingEngine` drove a Master or deck 1 chain of
  Blur, Feedback and Strobe, with a CC mapped to Blur's radius. The 5000 CC
  messages came 1 ms apart, as in the #122 flood test, so each sweep published
  594–595 chains. Publishing time is the engine's, including `setFXChain`.
- Meanwhile a render thread drew at 120 Hz. For Master, two
  `MasterMixerRenderer`s, like the preview and fullscreen output, each drew a
  black 1920 × 1080 composite through the chain. For the deck, it encoded a
  1920 × 1080 BGRA frame through a `DeckFXOutput` that received every
  published deck chain. A temporary timer around `lock()` measured the waits.

## Master's composite with mips

Tile and a shrinking Transform sample mip levels. A deck's conversion texture
already had them while its chain held such an effect, so a first Tile built
them in place. Master's composite had one level, so a first Tile on Master
drew a full-size copy each frame and built the mips on that. The composite now
gets mip levels whenever the Master chain holds Tile or Transform, enabled or
not, so the processor builds them in place too. It is reallocated only when
that changes, not on value or bypass edits.

| 3840 × 2160, Tile 16 × 16 first on Master | 60 Hz, not waiting | Waiting for each buffer |
| --- | ---: | ---: |
| One-level composite, copy (before) | 2.721–2.751 / 2.810–3.581 ms | 0.732–0.745 / 1.015–1.126 ms |
| Mipmapped composite, in place (after) | 2.098–2.141 / 2.450–3.265 ms | 0.553–0.573 / 0.592–0.598 ms |

GPU time per frame, median / p95, as the range of three sessions. The copy
cost about 0.6 ms of a paced frame and 0.18 ms of an unpaced one, a quarter
of the frame either way.

- 2026-12-14, the machine and display of the reference table, load average
  3.3–4.0, thermal state fair throughout.
- A temporary build of the `scripts/fx-bench.sh` harness: the app's Release
  Metal library and the real `FXChain` and `FXProcessor`, with the 4K
  `testsrc2` frames. Each frame blitted the next frame into a private
  3840 × 2160 composite, as Master's blend rewrites its level 0, then ran Tile
  at 16 columns and 16 rows on it. Per session: 3 runs × 180 frames per
  composite after 30 warm-up frames, alternating which composite ran first.

## Skipping the dry read

Every final pass samples its input at the pixel's own position (the dry color)
for the blend, even at Normal and 100% Mix, where the blend returns the wet
color exactly. Nine effects compute wet without that sample: Transform, Mirror,
Kaleidoscope, Tile, Wave Warp, Pixelate, Blur above its fade-in radius, Glitch
and VHS. The others use the dry color or its alpha in wet. A uniform branch
that skipped the sample at Normal and 100% was measured on all nine:

| 3840 × 2160 median at 60 Hz (ms) | Dry read (2 sessions) | Skipped (2 sessions) | Change |
| --- | ---: | ---: | ---: |
| Transform | 0.899–0.901 | 0.925–0.928 | +0.027 |
| Mirror | 0.705 | 0.722–0.726 | +0.019 |
| Kaleidoscope | 1.285–1.286 | 1.345–1.346 | +0.060 |
| Tile | 2.070–2.111 | 1.985–1.994 | −0.101 |
| Wave Warp | 1.014–1.021 | 1.061–1.062 | +0.044 |
| Pixelate | 0.864–0.868 | 0.852–0.857 | −0.011 |
| Blur | 2.337–2.342 | 2.418–2.419 | +0.079 |
| Glitch | 2.027–2.028 | 2.084–2.086 | +0.058 |
| VHS | 3.518–3.539 | 3.597–3.611 | +0.075 |

Only Tile, whose wet reads lower mip levels, beat the 0.05 ms bar, so only Tile
skips the read. Seven of the others ran slower at 60 Hz; why was not
investigated. Their shaders are unchanged.

- 2026-12-14 02:34–02:47, the reference table's tool and settings at 4K and
  60 Hz, in the order skipped, dry, dry, skipped, each with its own Release
  Metal library. Load average 2.2–4.6, thermal state fair. The ten unchanged
  effects moved −0.006 to +0.012 ms between the two libraries.
- Tile alone, both libraries in one process, alternating 60-frame blocks:
  waiting for each buffer, the defaults went 0.500 → 0.481 ms and 16 × 16
  0.521 → 0.501 ms, faster in all 20 blocks each. A paced run of the same check
  at 11:05 had a virtual machine and other apps busy, with p95 near 15 ms, and
  is not used.
- Pixels: Tile at Normal and 100% wrote the same bytes with both libraries for
  the eight 4K `testsrc2` frames at 2 × 2, 16 × 16, 3 × 1 and mirrored 5 × 3.

## Live app: frame pacing with effects

Launch the app with `VJDECK_FRAME_STATS=1` in its environment (for a Finder
launch, `launchctl setenv VJDECK_FRAME_STATS 1` first and `launchctl unsetenv`
after) and each deck preview, the Master preview and the Master output log a
line every 10 s: frames rendered, the interval they aim at, present intervals
at p50/p95/p99 from `MTLDrawable.presentedTime`, drops (intervals over 1.5
periods), drawables never shown, CPU time from holding the drawable to commit,
the command buffer's GPU span, and for decks the new frames the decoder
delivered. Read them with
`log stream --predicate 'subsystem == "VJDeck" AND category == "FrameStats"'`.
Without the variable no stats object exists. The GPU span runs from the
buffer's first command to its last, so it includes waits for drawables and
time shared with other renderers; it bounds GPU work from above.

A window covered by other windows is not presented, and its drawables count as
never shown. Keep every measured window in front.

### Two decks and Master at 60 Hz

| Renderer | Run | Frames/s | Present p50 / worst p95 / worst p99 (ms) | Drops | CPU p50 / worst p95 (ms) | GPU span p50 (ms) | Decoded frames/s |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Deck 1 preview, 1080p H.264 | Effects off | 59.95 | 16.67 / 16.67 / 16.67 | 28 | 0.34 / 0.73 | 0.12 | 59.83 |
| | Effects on | 59.89 | 16.67 / 16.67 / 33.33 | 38 | 0.87 / 1.54 | 9.36 | 59.77 |
| Deck 2 preview, 4K HEVC | Effects off | 59.96 | 16.67 / 16.67 / 16.67 | 27 | 0.38 / 0.80 | 0.17 | 59.81 |
| | Effects on | 59.88 | 16.67 / 16.67 / 33.33 | 37 | 0.97 / 1.68 | 8.79 | 59.76 |
| Master preview, 1920 × 1080 | Effects off | 59.92 | 16.67 / 16.67 / 16.67 | 28 | 1.00 / 1.42 | 11.00 | |
| | Effects on | 59.90 | 16.67 / 16.67 / 33.33 | 28 | 1.16 / 1.80 | 7.32 | |
| Master output, 1920 × 1080 on the 30 Hz display | Effects off | 30.07 | 33.33 / 33.33 / 33.33 | 0 | 0.55 / 1.05 | 32.40 | |
| | Effects on | 30.07 | 33.33 / 33.33 / 33.34 | 1 | 0.94 / 1.40 | 9.26 | |

Each run is 3.5 minutes, about 12 600 frames per 60 Hz renderer. Drops in the
first and last minute, deck 1 / deck 2 / Master preview / Master output:
effects off 6 / 7 / 8 / 0 and 10 / 12 / 12 / 0, effects on 2 / 2 / 2 / 0 and
6 / 6 / 6 / 0. Thermal state stayed fair throughout, and CPU and GPU medians
matched between the first and last minute.

**60 fps holds.** Every 60 Hz renderer rendered and presented at 59.9 fps,
with p50 and p95 present intervals of one refresh, effects on or off. Drops
stayed at 0.2–0.3% of frames, single refreshes that came in the same
10-second windows for all three main-display renderers (deck 1 had up to 4 per
window with effects off and three windows of 7–9 with them on), so they are
not any one renderer's work. Decoding was not the limit: both decks delivered
59.8 new frames a second, 4K HEVC included. Effects raised CPU encode by under
1 ms. The 30 Hz Master output dropped 1 frame in 7 minutes.

GPU load, from `ioreg`'s `Device Utilization %` sampled every 2 s after the
run, same app session: with the same chains on, 84.5% in the first minute but
38.5% five minutes later, when the Master preview's GPU span had shrunk too
(7.4 → 3.1 ms). The GPU had moved to a faster clock. The spans during the run
match the slower state, so the run itself most likely
had the GPU about 85% busy at a clock the system chose, and still met every
refresh but those drops. In the minute of 84.5% the renderers dropped 20–24
frames each; spawning `ioreg` every 2 s may have caused part of that, and the
faster minute dropped none. Effects off gave 29%. At the faster clock, deck 1
and Master alone gave 30%, deck 2 alone 32.5%, and all but Master's Tile 33%,
in 40-second samples.

### Decisions

- **No merged color pass.** With effects on, the GPU was 38.5% busy at its
  faster clock, so over 30% of the frame was free; the system ran it slower
  and about 85% busy instead, and that still held 60 fps. No chain here has two
  color effects in a row, so merging would not have removed a pass. Revisit
  when drops with effects clearly exceed those without and utilization stays
  above about 70% at the faster clock, when chains with two or more adjacent
  color effects at 4K become common, or for a 4K Master output at 60 Hz, which
  this setup could not show (see [4K Master at 60 Hz](#4k-master-at-60-hz)).
- **`max_anisotropy` stays 16.** Tile is not the bottleneck: Master's Tile
  added about 5 points of utilization against 38.5% in all, and its 1080p
  median in the reference table is 0.6 ms against 3.6 ms for 4K VHS.

### Setup

- 2026-12-14 12:32:34–12:39:50, Release build, the user away from the machine
  throughout, other apps open but no virtual machine. Load average 4.6 → 3.8
  with effects off and 3.8 → 5.7 with them on.
- Displays: two HP Z32k G3 at 5120 × 2880 (2560 × 1440 points); the main at
  60 Hz held both deck windows and the Master Output window, and the Master
  output ran fullscreen on the other at 30 Hz. Master resolution 1080, frame
  rate 60, crossfader at 0.5 in Crossfade mode with deck 1 on A and deck 2 on B.
- Clips: two minutes of ffmpeg `testsrc2` at 60 fps, 1920 × 1080 H.264 at
  20 Mb/s on deck 1 and 3840 × 2160 HEVC at 40 Mb/s on deck 2, looping, loaded
  with `vjdeck://load`.
- Chains at defaults: deck 1 Color Adjust, Blur, RGB Shift, Feedback; deck 2
  Kaleidoscope, Glow, VHS; Master Duotone, Tile 2 × 2. They started bypassed,
  and the fixed OSC addresses (`/deck1/fx/blur/on 1` and so on) turned them on
  between the runs, so both runs share one app session.

### 4K Master at 60 Hz

The same two decks, with Master at 3840 × 2160 and the Master output
fullscreen on a 60 Hz display. Settings offers Master resolutions up to 1080p
only, so these runs set `masterResolution` to 2160 in the app's defaults before
launch. The Master preview and the Master output then both render at
3840 × 2160. The last three runs switched Master back to 1080p in Settings,
in the same app session, as a control.

| Master | Master chain | Syphon receiver | Frames/s: deck 1 / deck 2 / Master preview / Master output | Master output present p50 / worst p95 (ms) | Master output drops | GPU span p50: Master preview / output (ms) | GPU utilization |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| 4K | Off | No | 60.05 / 60.06 / 60.05 / 60.07 | 16.67 / 16.67 | 6 | 12.02 / 12.38 | 88% |
| 4K | Off | Yes | 59.95 / 59.94 / 59.90 / 59.82 | 16.67 / 16.67 | 52 | 11.45 / 12.61 | 89% |
| 4K | Duotone, Tile | No | 23.82 / 23.88 / 23.84 / 23.89 | 33.33 / 100.00 | 4618 | 33.88 / 32.63 | 100% |
| 4K | Glow, Blur, VHS, Feedback | No | 17.43 / 17.64 / 17.34 / 16.74 | 50.00 / 200.00 | 3138 | 39.81 / 37.02 | 100% |
| 4K | Glow, Blur, VHS, Feedback | Yes | 18.03 / 18.49 / 17.90 / 17.51 | 50.00 / 150.00 | 3270 | 38.96 / 36.31 | 100% |
| 1080p | Off | No | 59.99 / 59.98 / 59.64 / 59.98 | 16.67 / 16.67 | 26 | 1.85 / 3.14 | 89% |
| 1080p | Duotone, Tile | No | 35.07 / 34.98 / 37.33 / 33.43 | 33.33 / 83.33 | 4249 | 28.29 / 23.91 | 100% |
| 1080p | Glow, Blur, VHS, Feedback | No | 27.43 / 27.59 / 27.85 / 25.39 | 33.33 / 83.33 | 4339 | 26.97 / 22.03 | 100% |

Each run is 3.5 minutes. "Off" bypasses every chain, decks included; in the
other runs the deck chains of the first measurement are on as well. GPU
utilization is the median of `ioreg`'s `Device Utilization %`, sampled every
10 s during the run, and covers the whole system. With effects on, a 60 Hz
renderer at 24 fps has nearly every interval over 1.5 periods, so drops come
close to the frame count. Thermal state stayed fair in every window. CPU encode
stayed under 1.4 ms at p50 and 2.8 ms at worst p95 for every renderer.

**60 fps fails with effects, at 4K and at 1080p.** With effects off, 4K Master
held 60 fps on every renderer (6 drops in 3.5 minutes). With the first
measurement's chains on, the whole app fell to 24 fps at 4K, and the heavy
Master chain took it to 17 fps. The decks' previews slowed with Master: all
four renderers share one GPU, and the decoders delivered as many frames as the
renderers drew, so decoding was not the limit. The GPU was 100% busy in every
window with effects on. At 1080p in the same session the same chains gave 35
and 27 fps, so 4K cost about a third of the frame rate, but 1080p failed too.

**Why 1080p failed here but held 60 fps in the first measurement.** Two things
differ. The Master output ran at 60 Hz instead of 30 Hz, and each Master
renderer composites and runs the Master chain on its own (see
`renderBlended` in `MasterMixerRenderer`), so Master's work per second
doubled on the output side. And WindowServer took much more of the GPU: over
10 s of `accumulatedGPUTime` from `ioreg`'s `AGXDeviceUserClient` entries after
the 1080p effects-off run, WindowServer used 70.1% of GPU time and VJDeck
15.5%; with VJDeck quit, WindowServer still used 27.5%. Both 5K displays now
refresh at 60 Hz, and the Master output's 3840 × 2160 or 1920 × 1080 drawable
is scaled to a 5120 × 2880 panel, so WindowServer composites it every
refresh. A native 4K display may let the output skip that composite; this
setup could not show it.

**Syphon costs little.** A receiver that took every frame and copied it into
its own texture changed the frame rates by under 1 fps. With effects off, the
Master output dropped 52 frames with it against 6 without, 27 of them in the
first minute; the receiver got 59.9 frames a second at 3840 × 2160. With the
heavy chain it got 10–21, the Master preview's rate.

The first effects-off run is left out: a CPU load from outside the app raised
the load average to 26, and every renderer dropped to about 46 fps. The later
effects-off runs, at load 3–6, held 60 fps.

### Follow-up for 4K and 60 Hz Master

Superseded: the bar holds after #153 and #159 (see [4K Master at 60 Hz after #153 and #159](#4k-master-at-60-hz-after-153-and-159)). As
written at the time:

The issue's bar (59.9 fps with effects on at 4K) fails, so effects at 4K Master
are not ready to offer as a setting. In order of expected gain:

- **Render Master once per refresh.** The preview and the output each
  composite both decks and run the whole Master chain at the full Master
  resolution, even for a preview window 689 × 385 points wide. Sharing one
  composite when both display links run at the same rate, or rendering the
  preview at its window size, would take most of one Master pass off the GPU.
- **Run Master effects at a lower resolution** and scale the result to the
  output, as an option for 4K.
- **Scale heavy effects down internally** (Glow, Blur, VHS, Feedback), since the
  heavy chain cost the most.
- The merged color pass still would not help: no chain here has two color
  effects in a row.

### Setup

- 2026-12-15 21:16–21:53, Release build of `main` at 22650a2, the user away from
  the machine throughout, other apps open (browser, Notion, Discord, Music,
  BetterDisplay) but no virtual machine.
- MacBook Air (Mac17,4), Apple M5 with a 10-core GPU, 24 GB, macOS 27.2.1,
  lid closed.
- Displays: two HP Z32k G3 at 5120 × 2880 (2560 × 1440 points), both at 60 Hz.
  The main held both deck windows and the Master Output window; the Master
  output ran fullscreen on the other. No 120 Hz display was available, so the
  deck preview at 120 Hz was not measured.
- Master frame rate 60, crossfader at 0.5 in Crossfade mode with deck 1 on A
  and deck 2 on B. Clips and deck chains as in the first measurement.
- Master's chain held Duotone, Tile 2 × 2, Glow, Blur, VHS and Feedback at
  defaults, all bypassed at launch; the fixed OSC addresses turned on Duotone
  and Tile, or Glow, Blur, VHS and Feedback, between runs.
- Syphon receiver: a small command-line client using `SyphonMetalClient` that
  blits each new frame into a private texture of the same size.
- FrameStats lines were read with `log show` for each run's time range; each
  run started 20 s after its chain change.

### 4K Master at 60 Hz after #153 and #159

The same setup measured again on `main` at 0cd0915, which renders Master once
per refresh (#153) and runs deck chains at no more than the Master size (#159).
No remote desktop session was connected, and no input reached the machine
during any sample. All runs share one app session, 4K Master, the Master output
fullscreen, both decks playing.

| Run | Frames/s: deck 1 / deck 2 / Master output | Master output drops | GPU span p50 / p95 / worst p99 (ms): Master output | GPU time: WindowServer / VJDeck |
| --- | ---: | ---: | ---: | ---: |
| VJDeck quit | – | – | – | 4–10% / – |
| Off | 60.10 / 60.10 / 60.06 | 0 | 5.22 / 6.84 / 8.47 | 51–57% / 32–33% |
| Deck chains, Duotone, Tile | 60.08 / 60.08 / 60.07 | 0 | 8.18 / 9.32 / 12.76 | 26% / 53–54% |
| Deck chains, Glow, Blur, VHS, Feedback | 60.10 / 60.09 / 60.07 | 0 | 9.66 / 12.89 / 13.54 | 21% / 57–59% |
| Off again | 60.06 / 60.07 / 60.07 | 1 | 5.25 / 6.41 / 8.54 | 46–56% / 31–34% |
| VJDeck quit | – | – | – | 2–3% / – |

Each run is 90 s, started 15 s after its chain change. GPU time is the share of
10 s of `accumulatedGPUTime`, sampled six times per run.

**4K Master holds 60 fps with the heavy chain.** Every renderer stayed at
60 fps in every run. The heavy chain's worst p99 of 13.5 ms leaves about 3 ms
of a 16.7 ms period.

**GPU-time shares do not show saturation.** WindowServer's share fell from
about 55% to 21% as VJDeck's work grew, and the two together stayed at 80–88%.
`accumulatedGPUTime` counts the time work sits on the GPU, which grows when the
GPU runs at a low clock under a light load. A fixed cost could not shrink as
VJDeck's work grew. So the reading above, that WindowServer took 70% of the GPU
and pushed the effects runs over the limit, does not hold. Judge saturation by
frame rate and GPU span instead.

**Why the first 4K runs failed.** The build before #153 rendered Master twice
per refresh and ran deck chains at the source size. A remote desktop session
also makes WindowServer capture and composite the screen continuously; it
added 4–80% of GPU time with VJDeck quit in a later session, and the first runs
did not check for one.

## Earlier per-effect measurements

Each table below came from its own session and the older harness: a seeded
pseudorandom input and a wait for each command buffer. Desktop load differed
between sessions (Invert at 4K took 0.66–1.16 ms), so compare rows within one
table only, and use the reference table across categories.

### Color

| Effect | Passes | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) | Machine | Date |
| --- | ---: | ---: | ---: | --- | --- |
| Color Adjust | 1 | 0.138 / 0.755 | 0.706 / 10.329 | MacBook Air M5 | 2026-12-13 |
| Duotone | 1 | 0.112 / 0.783 | 0.647 / 10.011 | MacBook Air M5 | 2026-12-13 |
| Invert (RGB) | 1 | 0.115 / 0.676 | 0.702 / 10.207 | MacBook Air M5 | 2026-12-13 |
| Posterize | 1 | 0.122 / 3.148 | 0.699 / 9.765 | MacBook Air M5 | 2026-12-13 |
| Luma Key | 1 | 0.132 / 1.249 | 0.758 / 9.541 | MacBook Air M5 | 2026-12-13 |
| Invert (Luma only) | 1 | 0.129 / 0.800 | 0.700 / 9.934 | MacBook Air M5 | 2026-12-13 |

#### Method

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

### Geometry

| Effect | Passes | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) | Machine | Date |
| --- | ---: | ---: | ---: | --- | --- |
| Transform (before mips) | 1 | 0.120 / 0.168 | 0.570 / 1.406 | MacBook Air M5 | 2026-12-13 |
| Mirror | 1 | 0.111 / 0.180 | 0.594 / 1.405 | MacBook Air M5 | 2026-12-13 |
| Kaleidoscope | 1 | 0.125 / 0.243 | 0.568 / 1.316 | MacBook Air M5 | 2026-12-13 |
| Tile (before mips) | 1 | 0.611 / 0.821 | 2.447 / 4.537 | MacBook Air M5 | 2026-12-13 |
| Wave Warp | 1 | 0.108 / 0.177 | 0.509 / 1.358 | MacBook Air M5 | 2026-12-13 |
| Pixelate | 1 | 0.099 / 0.162 | 0.350 / 0.973 | MacBook Air M5 | 2026-12-13 |

#### Method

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

Pixelate (in Geometry until ASCII Art and Halftone joined it in Stylize) is the
cheapest effect here because neighbouring pixels in a block read the same
texel. The 4K p95 values in this table are much lower than in the
Color run, with the same method, which again points to scheduling noise on a
shared GPU rather than per-effect cost.

#### Tile and Transform with mips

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

#### In-place mips and anisotropic Tile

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


### Blur · Light

Blur and Glow run on a half-size pyramid. Their first pass writes level 0, one
reduction per level brings it to the level the radius needs, two Gaussian
passes run there, and a final pass upsamples at full size. The level is the
finest one whose texels, 2 << level frame pixels, are at least a third of the
sigma, so the Gaussian passes always read ten texels each side. Radii are
Gaussian sigmas as a percentage of the frame height.

| Case | Level 1080p / 4K | Passes 1080p / 4K | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| Invert alone (reference) | — | 1 / 1 | 0.170 / 4.123 | 1.158 / 10.532 |
| Blur radius 0.05% | 0 / 0 | 4 / 4 | 0.441 / 8.986 | 2.029 / 11.624 |
| Blur radius 0.2% | 0 / 0 | 4 / 4 | 0.630 / 8.663 | 2.911 / 12.559 |
| Blur radius 0.5% | 0 / 1 | 4 / 5 | 0.597 / 8.829 | 2.149 / 11.609 |
| Blur radius 1.0% (default) | 1 / 2 | 5 / 6 | 0.420 / 8.595 | 1.826 / 11.351 |
| Blur radius 2.0% | 2 / 3 | 6 / 7 | 0.383 / 7.756 | 1.811 / 11.336 |
| Blur radius 4.0% | 3 / 4 | 7 / 8 | 0.377 / 8.169 | 1.887 / 11.391 |
| Blur radius 7.0% | 4 / 5 | 8 / 9 | 0.386 / 8.650 | 1.809 / 11.293 |
| Blur radius 10% (maximum) | 5 / 6 | 9 / 10 | 0.386 / 7.949 | 1.777 / 11.348 |
| Glow radius 0.2% (minimum) | 0 / 0 | 4 / 4 | 0.677 / 8.759 | 2.861 / 12.636 |
| Glow radius 0.5% | 0 / 1 | 4 / 5 | 0.680 / 9.238 | 2.128 / 11.770 |
| Glow radius 1.0% (default) | 1 / 2 | 5 / 6 | 0.478 / 8.297 | 1.889 / 11.484 |
| Glow radius 2.0% | 2 / 3 | 6 / 7 | 0.435 / 8.356 | 1.965 / 11.511 |
| Glow radius 5.0% | 4 / 5 | 8 / 9 | 0.436 / 6.965 | 1.966 / 11.445 |
| Glow radius 10% (maximum) | 5 / 6 | 9 / 10 | 0.438 / 8.168 | 1.996 / 11.420 |
| Edge Detect (default) | — | 1 / 1 | 0.311 / 6.854 | 1.508 / 11.046 |

- Same harness, input and statistics as above (three interleaved runs, 600
  pooled samples per cell, no outliers removed), from the Release Metal library
  of the Blur · Light commit. One `FXProcessor` per case. Glow used threshold
  0.7 and intensity 1.5, Edge Detect strength 3 with white lines. Normal blend
  and 100% Mix throughout.
- The desktop load average was 7–8 during the runs. Invert alone took
  1.16 ms at 4K here, against 0.66–0.78 ms in the earlier tables, so compare
  rows within this table.

The most expensive settings are small radii at level 0, where the two Gaussian
passes run on the whole half-size level (2048 × 1216 texels at 4K, margin
included). From level 2 on, cost stays within about 0.1 ms (Blur 1.78–1.89 ms,
Glow 1.89–2.00 ms at 4K), because the Gaussian passes become tiny. The first
pass, which reads the whole frame, and the full-size final pass dominate. Each
extra level adds one small reduction pass. At the maximum radius on a 4K
source, Blur is 0.62 ms and Glow 0.84 ms above Invert alone. Below a sigma of
about 1.26 pixels (0.05% at 4K), the Gaussian passes have nothing to add and
stop after one tap, which is why that row is cheaper than 0.2%. Glow costs
about the same as Blur plus its four-texel extract. Edge Detect is one pass
with eight taps.

### Glitch · Motion

Every effect here is one full-size pass. Feedback also reads its previous
output, which the processor keeps as one extra full-size texture.

| Case | Taps | 1920 × 1080 median / p95 (ms) | 3840 × 2160 median / p95 (ms) |
| --- | ---: | ---: | ---: |
| Invert alone (reference) | 1 | 0.136 / 3.027 | 0.732 / 9.342 |
| RGB Shift (default) | 3 | 0.155 / 3.605 | 0.749 / 9.445 |
| Glitch (default) | 2–4 | 0.201 / 4.651 | 0.907 / 9.752 |
| VHS (default) | 10 | 0.351 / 4.662 | 1.675 / 10.640 |
| Feedback, zoom 0, rotation 0 | 2 | 0.278 / 2.551 | 1.330 / 10.126 |
| Feedback (default: amount 0.85, zoom +1%) | 2 | 0.243 / 3.639 | 1.063 / 9.741 |
| Feedback, zoom +1%, rotation 2° | 2 | 0.235 / 3.450 | 1.047 / 9.600 |
| Strobe (default) | 1 | 0.125 / 1.257 | 0.618 / 8.845 |

- Same harness, input and statistics as above (three interleaved runs, 40
  warm-up and 200 recorded frames per case and run, 600 pooled samples per
  cell, no outliers removed), from the Release Metal library of the
  Glitch · Motion commit. One `FXProcessor` per case, so each Feedback case
  kept its own history. Frames were 1/60 s apart on the shader clock, so
  Feedback ran one 1/60 s step per frame and Glitch changed its pattern every
  1/8 s. Normal blend and 100% Mix throughout.
- The desktop load average was 4.2–5.6 during the runs.

VHS is the most expensive: ten taps (the dry pixel, three for softened luma
and six for chroma that trails to the right) plus three hashes per pixel.
Glitch reads two samples, or four in blocks that split their channels.
Feedback costs 1.4 to 2 times Invert, for the second texture read and the
stochastic rounding. Zoom and rotation did not add measurable time. The
still case was the slowest Feedback case at both sizes, though it does the
same arithmetic. These measurements do not show why.
