# Bundled source notices

These files are tracked so a normal VJDeck build does not depend on a previous
FFmpeg source build under `.ffmpeg-build/`.

| File | Upstream version and source | SHA-256 |
| --- | --- | --- |
| `FFmpeg-LGPL-2.1.txt` | `COPYING.LGPLv2.1` from [FFmpeg 9.1](https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz) | `246041b6ecf9bc32d718a62c57877c78b5eb397b6467e74ed7ae2626ab189c30` |
| `dav1d-BSD-2-Clause.txt` | `COPYING` from [dav1d 1.5.5](https://code.videolan.org/videolan/dav1d/-/raw/1.5.5/COPYING) | `dd92c3c2247c5651606fc23a5e2d6a1ebc5ace9a3e49cbde0e12f05ad1cb1ee5` |
| `PublicSuffixList-MPL-2.0.txt` | [MPL 2.0](https://www.mozilla.org/media/MPL/2.0/index.txt), the license of the Public Suffix List bundled unmodified as `Resources/PublicSuffix/public_suffix_list.dat` ([publicsuffix/list@6337af6d6145](https://github.com/publicsuffix/list/blob/6337af6d6145cc2cc6fb0c4b85bd51c56ce552fd/public_suffix_list.dat), SHA-256 `2cdbffb9b19f1839aee821fda8762d00aae96184158ccbc0609bb73a4efdf531`) | `3f3d9e0024b1921b067d6f7f88deb4a60cbe7a78e76c64e3f1d7fc3b779b9d04` |
| `Syphon-BSD.txt` | License headers from the checked-in `Frameworks/Syphon.framework/Headers/SyphonServer.h` and `SyphonMetalServer.h` (blank-line whitespace removed) | `2d488394b367687709bc453601f423271d82d4b4d00354ade6b1d9e489aefaee` |

The FFmpeg and dav1d hashes were measured from downloaded upstream files and
matched the corresponding files in the original local source directories. The
Syphon text was copied from the bundled framework's tracked headers.
`scripts/bootstrap.sh` checks the tracked copies. The app bundles these notices, the Signalsmith
licenses already in `Sources/ThirdParty/`, and the web tool licenses fetched by
`scripts/fetch-web-tools.sh`.
