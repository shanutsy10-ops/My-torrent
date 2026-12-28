"""Generates AppIcon.png (1024x1024) using only the Python standard library,
so the icon does not need to be stored as a binary file in the repository."""
import struct
import zlib
import os

S = 1024


def pixel(x, y):
    # Blue gradient background
    t = y / S
    r, g, b = int(10 + 30 * t), int(20 + 40 * t), int(60 + 120 * t)

    # Red magnet: two legs and a curved bottom
    in_left = 300 <= x < 470 and 180 <= y < 650
    in_right = 554 <= x < 724 and 180 <= y < 650
    in_bottom = 300 <= x < 724 and 560 <= y < 760
    # round the bottom corners
    if in_bottom and y > 670:
        dx = min(x - 300, 724 - x)
        dy = y - 670
        if dx < 90 and (90 - dx) ** 2 + dy ** 2 > 90 ** 2 + 8100:
            in_bottom = False
    if in_left or in_right or in_bottom:
        r, g, b = 220, 40, 50
    # Silver magnet tips
    if (300 <= x < 470 or 554 <= x < 724) and 180 <= y < 330:
        r, g, b = 240, 240, 245
    # White download arrow
    if 462 <= x < 562 and 560 <= y < 680:
        r, g, b = 255, 255, 255
    if 660 <= y < 800:
        half = (800 - y) * 122 // 140
        if abs(x - 512) <= half:
            r, g, b = 255, 255, 255
    return bytes((r, g, b))


rows = []
for y in range(S):
    row = bytearray(b"\x00")
    for x in range(S):
        row += pixel(x, y)
    rows.append(bytes(row))
raw = b"".join(rows)


def chunk(kind, data):
    body = kind + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


png = (
    b"\x89PNG\r\n\x1a\n"
    + chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 2, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(raw, 6))
    + chunk(b"IEND", b"")
)

out = os.path.join(
    os.path.dirname(os.path.abspath(__file__)),
    "..", "MyTorrent", "Assets.xcassets", "AppIcon.appiconset", "AppIcon.png",
)
os.makedirs(os.path.dirname(out), exist_ok=True)
with open(out, "wb") as f:
    f.write(png)
print("Wrote", out, len(png), "bytes")
