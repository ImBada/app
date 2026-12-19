#!/usr/bin/env python3
"""compose.py <raw dir> <out dir> [decks|browser]

Turns capture.sh's raw window captures (2x, no shadow, transparent rounded corners)
into the images vjdeck.github.io uses. Window positions below must match capture.sh.
Only whole windows are placed side by side or cropped; nothing inside a window is edited.
"""
import sys
from pathlib import Path
from PIL import Image

raw, out = Path(sys.argv[1]), Path(sys.argv[2])
# capture.sh composes the decks images while the browser session runs.
only = sys.argv[3] if len(sys.argv) > 3 else None
out.mkdir(parents=True, exist_ok=True)
SITE_BG = (14, 16, 20)   # the site's section background, under rounded window corners
HERO_BG = (8, 9, 11)


def load(name):
    return Image.open(raw / f'{name}.png').convert('RGBA')


def flatten(im, bg):
    base = Image.new('RGBA', im.size, bg + (255,))
    base.alpha_composite(im)
    return base.convert('RGB')


def save(im, name):
    im.save(out / f'{name}.png', optimize=True)
    print(f'{name}.png {im.size[0]}x{im.size[1]}')


if only in (None, 'decks'):
    # Deck and Master Output windows as they are.
    save(flatten(load('sync'), SITE_BG), 'sync')
    save(flatten(load('midi'), SITE_BG), 'midi')
    save(flatten(load('master-output'), SITE_BG), 'master-output')

    # Waveform: the right half of Deck 1 with its hot cue row, from the waveform to the pads.
    save(flatten(load('hotcues'), SITE_BG).crop((524, 64, 1148, 392)), 'waveform')

    # Hero: the five windows where capture.sh placed them (points), on a dark backdrop.
    layout = [(n, int(x), int(y)) for n, x, y in
              (line.split() for line in (raw / 'hero-layout.txt').read_text().splitlines())]
    margin = 18
    wins = [(load(n), x, y) for n, x, y in layout]
    left = min(x for _, x, _ in wins) - margin
    top = min(y for _, _, y in wins) - margin
    right = max(x + im.width // 2 for im, x, _ in wins) + margin
    bottom = max(y + im.height // 2 for im, _, y in wins) + margin
    hero = Image.new('RGBA', ((right - left) * 2, (bottom - top) * 2), HERO_BG + (255,))
    for im, x, y in wins:
        hero.alpha_composite(im, ((x - left) * 2, (y - top) * 2))
    save(hero.convert('RGB'), 'hero')


if only in (None, 'browser'):
    # Web Browser: the browser with the linked Deck 1 over its lower-left corner, scaled to 1200 wide.
    browser, deck = load('browser'), load('browser-deck')
    bw, bh = browser.width // 2, browser.height // 2
    dx, dy = -28, bh - 92          # deck position relative to the browser, in points
    pad = 24
    x0 = min(0, dx) - pad
    y0 = -pad
    x1 = max(bw, dx + deck.width // 2) + pad
    y1 = max(bh, dy + deck.height // 2) + pad
    canvas = Image.new('RGBA', ((x1 - x0) * 2, (y1 - y0) * 2), (0, 0, 0, 0))
    canvas.alpha_composite(browser, (-x0 * 2, -y0 * 2))
    canvas.alpha_composite(deck, ((dx - x0) * 2, (dy - y0) * 2))
    scale = 1200 / canvas.width
    save(canvas.resize((1200, round(canvas.height * scale)), Image.LANCZOS), 'web-browser')
