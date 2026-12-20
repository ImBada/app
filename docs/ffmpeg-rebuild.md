# Rebuilding the bundled FFmpeg libraries

`scripts/build-ffmpeg.sh` builds the Apple Silicon FFmpeg libraries and CLI used
by VJDeck. With `--arch x86_64` it builds the separate copy for the Intel app.
It builds dav1d as a static library first, then builds FFmpeg shared
libraries with the same codec, demuxer, parser, filter, and rpath settings as
the bundled version. dav1d is linked into `libavcodec.dylib`; there is no
separate dav1d dylib to embed.

## Prerequisites and pinned source

Use an Apple Silicon Mac with Xcode Command Line Tools and Homebrew. Install the
build tools with `brew install meson ninja nasm pkg-config`. The script also uses
the macOS tools `clang`, `make`, `sysctl`, `install_name_tool`, `otool`, `curl`,
`tar`, and `shasum`. It targets macOS 13.0 or later and builds one architecture
per run: arm64 by default, or x86_64 with `--arch x86_64`.

| Source | URL | SHA-256 |
| --- | --- | --- |
| FFmpeg 9.1 | <https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz> | `1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433` |
| dav1d 1.5.5 | <https://downloads.videolan.org/pub/videolan/dav1d/1.5.5/dav1d-1.5.5.tar.xz> | `ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e` |

The dav1d digest is published in VideoLAN's adjacent `.sha256` file. The FFmpeg
digest matches the official release archive and the archive used for the
current vendored build.
The script verifies both archives before extracting them, including cached
copies. An HTTP failure, partial download, or digest mismatch stops the build.

## Build and verify in an isolated directory

Run from the repository root. Use a fresh absolute staging path so the tracked
`Frameworks/FFmpeg` bundle stays untouched. `FFMPEG_BUILD_DIR` must contain no
whitespace because FFmpeg splits its compiler and linker flags on whitespace.
If the repository is under a path with spaces, override the default build path
with a whitespace-free absolute path such as the one below. `FFMPEG_OUTPUT_DIR`
may use spaces.

```sh
stage="$(mktemp -d /tmp/vjdeck-ffmpeg-rebuild.XXXXXX)"
FFMPEG_BUILD_DIR="$stage/build" FFMPEG_OUTPUT_DIR="$stage/output" \
  scripts/build-ffmpeg.sh

test -f "$stage/build/dav1d-install-arm64/lib/libdav1d.a"
test -f "$stage/build/dav1d-install-arm64/lib/pkgconfig/dav1d.pc"
test -f "$stage/output/FFmpeg/lib/libavcodec.dylib"
otool -D "$stage/output/FFmpeg/lib/libavcodec.dylib"
otool -L "$stage/output/FFmpeg/lib/libavcodec.dylib"
DYLD_LIBRARY_PATH="$stage/output/FFmpeg/lib" \
  "$stage/output/FFmpeg/bin/ffmpeg" -hide_banner -decoders | grep libdav1d
```

Check that the `otool` output has an `@rpath/libavcodec.dylib` install ID and
no Homebrew `libdav1d.dylib` dependency. The decoder list should include
`libdav1d`. The full build also rewrites the CLI's FFmpeg library references
and embeds `@executable_path/../Frameworks` for the app's CLI placement.

For source integrity checks without compiling, run
`Tests/Scripts/build-ffmpeg-source-tests.sh`. It downloads the pinned sources
to its own temporary directory, confirms that corrupt cached archives are
rejected, and removes that directory afterward. For a fast check of the path
guard alone, run `Tests/Scripts/build-ffmpeg-source-tests.sh --path-only`.
To prepare sources only, run
`scripts/build-ffmpeg.sh --prepare-sources` with the same staging environment
variables.

## Intel (x86_64) copy

The Intel app is its own x86_64 build, not a universal one, so it carries its
own FFmpeg in `Frameworks/FFmpeg-x86_64/{lib,bin}`. The headers are the same as
the arm64 build's and stay in `Frameworks/FFmpeg/include`.

```sh
scripts/build-ffmpeg.sh --arch x86_64
lipo -archs Frameworks/FFmpeg-x86_64/lib/*.dylib Frameworks/FFmpeg-x86_64/bin/ffmpeg
arch -x86_64 -e DYLD_LIBRARY_PATH="$PWD/Frameworks/FFmpeg-x86_64/lib" \
  Frameworks/FFmpeg-x86_64/bin/ffmpeg -hide_banner -decoders | grep libdav1d
```

On an Apple Silicon Mac this cross-compiles; the check runs under Rosetta.
`arch` drops `DYLD_*` variables from the environment, so pass them with `-e`.
The script warns if the x86_64 headers differ from `Frameworks/FFmpeg/include`;
rebuild both architectures from the same sources when they do. The app links
the x86_64 libraries through `LIBRARY_SEARCH_PATHS[arch=x86_64]`, and a build
phase swaps them, the CLI, and the x86_64 Deno into the Intel app.

The default build locations remain `.ffmpeg-build` and `Frameworks`. Running
without staging variables replaces the repository's bundled FFmpeg files;
review the resulting binaries and licenses before intentionally updating them.
The regular app bootstrap and license input paths are described separately in
the main build instructions.
