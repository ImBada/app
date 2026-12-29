"""Writes core-hap.mov: Hap Alpha, 62x34, 30 frames at 30 fps, no sound. Frame n is one color in all of the
picture: red 8*n, green 255 - 8*n, blue 0, straight alpha 128.
With "edited" after the name, an edit list keeps only frames 3 to 12 and 18 to 27, and starts both parts in the
middle of the frame before."""
import struct, sys
W, H, N = 62, 34, 30
box = lambda t, b: struct.pack('>I4s', 8 + len(b), t) + b
full = lambda t, b, v=0, f=0: box(t, struct.pack('>I', v << 24 | f) + b)
section = lambda t, b: struct.pack('<I', len(b))[:3] + bytes([t]) + b if 0 < len(b) < 1 << 24 else b'\0\0\0' + bytes([t]) + struct.pack('<I', len(b)) + b

def block(r, g, b, a):
    c = (r >> 3) << 11 | (g >> 2) << 5 | b >> 3
    return bytes([a, a]) + bytes(6) + struct.pack('<HHI', c, c, 0)

def snappy(block, count):
    """One block, then copies of it: 64 bytes at a time from 16 back."""
    size = len(block) * count
    out = b''
    v = size
    while v > 127: out += bytes([v & 127 | 128]); v >>= 7
    out += bytes([v]) + bytes([(len(block) - 1) << 2]) + block
    left = size - len(block)
    while left:
        n = min(64, left); out += bytes([(n - 1) << 2 | 2]) + struct.pack('<H', 16); left -= n
    return out

blocks = ((W + 3) // 4) * ((H + 3) // 4)
frames = []
for n in range(N):
    b = block(8 * n, 255 - 8 * n, 0, 128)
    first, second = snappy(b, blocks // 2), b * (blocks - blocks // 2)
    tables = section(2, bytes([0x0B, 0x0A])) + section(3, struct.pack('<II', len(first), len(second)))
    frames.append(section(0xCE, section(1, tables) + first + second))
data = b''.join(frames)
ftyp = box(b'ftyp', b'qt  ' + struct.pack('>I', 0x200) + b'qt  ')
mdat = box(b'mdat', data)
start = len(ftyp) + 8
matrix = struct.pack('>9I', 0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000)
entry = box(b'Hap5', bytes(6) + struct.pack('>H', 1) + bytes(16) + struct.pack('>HHIIIH', W, H, 0x480000, 0x480000, 0, 1) + b'\x03Hap' + bytes(28) + struct.pack('>Hh', 32, -1))
offsets = [start + sum(map(len, frames[:i])) for i in range(N)]
stbl = box(b'stbl', full(b'stsd', struct.pack('>I', 1) + entry) + full(b'stts', struct.pack('>III', 1, N, 1000))
    + full(b'stsc', struct.pack('>IIII', 1, 1, 1, 1)) + full(b'stsz', struct.pack('>II', 0, N) + b''.join(struct.pack('>I', len(f)) for f in frames))
    + full(b'stco', struct.pack('>I', N) + b''.join(struct.pack('>I', o) for o in offsets)))
minf = box(b'minf', full(b'vmhd', bytes(8), f=1) + box(b'dinf', full(b'dref', struct.pack('>I', 1) + full(b'url ', b'', f=1))) + stbl)
mdia = box(b'mdia', full(b'mdhd', struct.pack('>IIIII', 0, 0, 30000, N * 1000, 0)) + full(b'hdlr', b'mhlrvide' + bytes(13)) + minf)
edits = [(10000, 2500), (10000, 17500)] if 'edited' in sys.argv[2:] else []
length = sum(e[0] for e in edits) or N * 1000
edts = box(b'edts', full(b'elst', struct.pack('>I', len(edits)) + b''.join(struct.pack('>IiI', *e, 0x10000) for e in edits))) if edits else b''
trak = box(b'trak', full(b'tkhd', struct.pack('>IIIII', 0, 0, 1, 0, length) + bytes(8) + struct.pack('>HHHH', 0, 0, 0, 0) + matrix + struct.pack('>II', W << 16, H << 16), f=7) + edts + mdia)
mvhd = full(b'mvhd', struct.pack('>IIIIIH', 0, 0, 30000, length, 0x10000, 0x100) + bytes(10) + matrix + bytes(24) + struct.pack('>I', 2))
open(sys.argv[1], 'wb').write(ftyp + mdat + box(b'moov', mvhd + trak))
