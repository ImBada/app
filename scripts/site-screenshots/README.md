# Site screenshots

Retakes the VJDeck screenshots on [vjdeck.github.io](https://vjdeck.github.io):
`hero.png`, `master-output.png`, `web-browser.png`, `waveform.png`, `sync.png` and `midi.png`.

```sh
scripts/site-screenshots/capture.sh --site ~/Documents/GitHub/vjdeck.github.io
```

- `--app` picks the build to photograph. The default is `/Applications/VJDeck.app`.
- `--work` is the scratch folder. The default is `$TMPDIR/vjdeck-site-shots`. Media, the app copy and the raw captures stay there between runs.
- `--site` copies the finished images into that checkout's `images/`. Without it they stay in `<work>/out`.
- `--only decks` or `--only browser` runs one session. The other session's raw captures from an earlier run are reused.

A run takes about a minute once the media and the app copy are in place (the first run downloads about 1.2 GB and copies the app). Each step logs the seconds since the start. Review the images before committing them to the site.

## Requirements

- macOS with Accessibility permission for the terminal that runs the script.
- `ffmpeg` and Python 3 with Pillow.
- BlackHole 2ch. The decks play into it, so nothing plays out loud, and Auto Sync listens to it.
- An internet connection for the media download, YouTube and Shadertoy.

## How it works

The script does not touch the user's VJDeck data or settings:

- It copies the app to `<work>/VJDeck Shots.app` with the bundle id `com.bada.VJDeck.shots`, so its defaults are separate. It also removes the `vjdeck://` registration, so links keep opening the real app. The defaults are deleted at the end.
- It launches the copy with `CFFIXED_USER_HOME=<work>/home`, so Application Support, Caches and the Chromium profile go there.
- Before each launch it writes the state the pictures need:
  - The "Open Movies" playlist, through `seed-library.swift`.
  - Hot cues, markers and a loop range, as the pending waveform metadata that `seed-cues.py` writes.
  - Settings: tutorial hints off, Wipe at the crossfader's center, BlackHole as the audio output and input, the browser's start page, and OSC mappings.

It never sends mouse or keyboard input. `ax.swift` presses buttons and menu items with Accessibility actions on the copy's own windows, moves and sizes the windows, and finds each window's CGWindowID so `screencapture -l` takes that window alone. The windows show up on the main display while it runs.

Two controls have no Accessibility element: Deck 1's rate fader and Deck 2's volume. OSC sets them.

The browser session launches the copy with `--remote-debugging-port`, which the app passes on to CEF. `devtools.py` uses that DevTools port to seek the YouTube video straight to the frame it needs, and to move the page's own mouse pointer over the player, so YouTube shows its controls. The real cursor does not move. The port only listens on 127.0.0.1 and closes when the copy quits.

The script waits on what it can see rather than for fixed times: `ax` polls for an element or a window, a hot cue jump replaces waiting for playback to reach a position, and the script keeps track of which decks play instead of watching their clocks. The few fixed sleeps left let a deck play on from a hot cue, so the frame and the waveform match the earlier site images.

### Shots

1. **sync.png**: Deck 1 and Deck 2 both load *Tears of Steel*. Deck 1 plays at +2% and Deck 2 is muted, then Deck 2 starts Auto Sync and locks to what it hears (`x1.02`). Deck 2 stays muted for the capture: hearing itself too would pull the rate off.
2. **waveform.png**: *Sintel* on Deck 1, with the hot cue row open. The image is cropped to the right half.
3. **midi.png**: the 🔗 input mapping mode on Deck 1.
4. **master-output.png**: Master Output at 680×460 with Wipe between the two decks.
5. **hero.png**: a Shadertoy shader in Canvas mode, connected to Deck 2, next to Deck 1, the mix and the playlist. The five windows are placed side by side on a dark backdrop. The browser opens during the Master Output shot, so the shader loads meanwhile; opened much earlier, the embed hides its title and controls before the capture.
6. **web-browser.png**: a second launch opens *Spring* on YouTube, seeks it to 02:20 and connects it to Deck 1 in Video mode. Once the deck has analyzed the page's audio ("Analyzing waveform..." goes away), `devtools.py` pauses the video at 02:22 and puts the page's pointer over the player, so YouTube's controls show over the video. Deck 1's window is laid over the browser's lower-left corner, and the result is scaled to 1200 px wide.

`compose.py` only places, crops, scales and flattens whole windows. Nothing inside a window is edited.

## Media

`fetch-media.sh` cuts 3-minute clips of *Sintel* and *Tears of Steel* from download.blender.org. It also takes a small 360p clip of *Charge* from YouTube, which is only shown as a playlist row. All three are Blender open movies under CC BY. The browser shots use *Spring* (Blender Studio, CC BY) on YouTube and [Shader Art Coding Introduction](https://www.shadertoy.com/view/mtyGWy) by kishimisu on Shadertoy.

## When something breaks

- Each step waits for something it can see, such as the deck's "Ready" badge, the Shadertoy tab title or the green Auto Sync glyph, and stops with a message if it never comes. The copy is then quit and its defaults removed. A copy left over from an interrupted run is quit at the next start.
- YouTube sometimes reloads the page while it loads. `devtools.py` connects again and retries.
- Shadertoy sometimes shows Cloudflare's "Just a moment..." page to a fresh profile. The script waits, reloads once, and gives up if the page still doesn't load.
- A new copy of the app (a new build) asks for microphone access once. `allowmic.sh` clicks Allow on that prompt and only for "VJDeck Shots".
- Positions inside the deck window (the 🔗 button, the Auto Sync glyph) are fixed points. Update them in `capture.sh` if the deck layout changes.
