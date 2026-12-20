# Bundled source notices

These files are tracked so a normal VJDeck build can copy them into the app. The FFmpeg
build itself comes from a pinned [vjdeck/ffmpeg](https://github.com/vjdeck/ffmpeg) release,
whose zips carry the same notices.

| File | Upstream version and source | SHA-256 |
| --- | --- | --- |
| `FFmpeg-LGPL-2.1.txt` | `COPYING.LGPLv2.1` from [FFmpeg 9.1](https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz) | `246041b6ecf9bc32d718a62c57877c78b5eb397b6467e74ed7ae2626ab189c30` |
| `dav1d-BSD-2-Clause.txt` | `COPYING` from [dav1d 1.5.5](https://code.videolan.org/videolan/dav1d/-/raw/1.5.5/COPYING) | `dd92c3c2247c5651606fc23a5e2d6a1ebc5ace9a3e49cbde0e12f05ad1cb1ee5` |
| `PublicSuffixList-MPL-2.0.txt` | [MPL 2.0](https://www.mozilla.org/media/MPL/2.0/index.txt), the license of the Public Suffix List. The list ships unmodified as `Resources/PublicSuffix/effective_tld_names.dat`, Chromium's copy at the bundled CEF's version ([Chromium 160.0.8195.19](https://github.com/chromium/chromium/blob/160.0.8195.19/net/base/registry_controlled_domains/effective_tld_names.dat), SHA-256 `d4d5c24befb4a21306ace7f28cb04d35121d90f300f8c56c442937f9d1b5e278`) so cookie site decisions match the browser. After changing CEF's pin in `scripts/fetch-cef.sh`, install it (`scripts/fetch-cef.sh`) and then run `scripts/update-psl.sh`; `bootstrap.sh` and the app build fail while the two disagree | `3f3d9e0024b1921b067d6f7f88deb4a60cbe7a78e76c64e3f1d7fc3b779b9d04` |
| `Syphon-BSD.txt` | License headers from the checked-in `Frameworks/Syphon.framework/Headers/SyphonServer.h` and `SyphonMetalServer.h` (blank-line whitespace removed) | `2d488394b367687709bc453601f423271d82d4b4d00354ade6b1d9e489aefaee` |

The FFmpeg and dav1d hashes were measured from downloaded upstream files and
matched the corresponding files in the original local source directories. The
Syphon text was copied from the bundled framework's tracked headers.
`scripts/bootstrap.sh` checks the tracked copies. The app bundles these notices, the Signalsmith
licenses already in `Sources/ThirdParty/`, and the web tool licenses fetched by
`scripts/fetch-web-tools.sh`.
