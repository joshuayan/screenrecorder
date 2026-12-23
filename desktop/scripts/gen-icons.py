#!/usr/bin/env python3
"""Generate clean ScreenRecorder app/tray icons using pure Python stdlib."""
import math
import os
import struct
import zlib

OUT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src-tauri", "icons")


def encode_png(width: int, height: int, rgba: bytes) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = width * 4
    for y in range(height):
        raw.append(0)  # filter type None
        raw.extend(rgba[y * stride : (y + 1) * stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
        + chunk(b"IEND", b"")
    )


def rounded_rect_sdf(px: float, py: float, half_w: float, half_h: float, r: float) -> float:
    dx = abs(px) - (half_w - r)
    dy = abs(py) - (half_h - r)
    return math.hypot(max(dx, 0.0), max(dy, 0.0)) + min(max(dx, dy), 0.0) - r


def clamp01(v: float) -> float:
    return 0.0 if v < 0.0 else (1.0 if v > 1.0 else v)


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def render_app_icon(size: int) -> bytes:
    buf = bytearray(size * size * 4)
    center = (size - 1) / 2.0
    half = size * 0.44
    radius = size * 0.21
    ring_r = size * 0.25
    ring_w = max(1.5, size * 0.042)
    dot_r = size * 0.135

    for y in range(size):
        for x in range(size):
            px = x - center
            py = y - center
            d_box = rounded_rect_sdf(px, py, half, half, radius)
            alpha_box = clamp01(0.5 - d_box)
            if alpha_box <= 0.0:
                continue

            # Subtle dark slate gradient background
            t = clamp01((y / float(max(size - 1, 1))))
            r = lerp(42.0, 24.0, t)
            g = lerp(48.0, 28.0, t)
            b = lerp(60.0, 36.0, t)

            # Soft outer ring
            d_ring = abs(math.hypot(px, py) - ring_r) - ring_w * 0.5
            a_ring = clamp01(0.5 - d_ring)
            if a_ring > 0.0:
                r = lerp(r, 232.0, a_ring * 0.92)
                g = lerp(g, 236.0, a_ring * 0.92)
                b = lerp(b, 244.0, a_ring * 0.92)

            # Calm coral-red record center dot
            d_dot = math.hypot(px, py) - dot_r
            a_dot = clamp01(0.5 - d_dot)
            if a_dot > 0.0:
                dt = clamp01((y - (center - dot_r)) / max(1.0, dot_r * 2.0))
                dr = lerp(240.0, 214.0, dt)
                dg = lerp(84.0, 58.0, dt)
                db = lerp(74.0, 52.0, dt)
                r = lerp(r, dr, a_dot)
                g = lerp(g, dg, a_dot)
                b = lerp(b, db, a_dot)

            idx = (y * size + x) * 4
            buf[idx] = int(round(clamp01(r / 255.0) * 255))
            buf[idx + 1] = int(round(clamp01(g / 255.0) * 255))
            buf[idx + 2] = int(round(clamp01(b / 255.0) * 255))
            buf[idx + 3] = int(round(alpha_box * 255))

    return encode_png(size, size, bytes(buf))


def render_tray_icon(size: int) -> bytes:
    buf = bytearray(size * size * 4)
    center = (size - 1) / 2.0
    outer_r = size * 0.39
    ring_w = max(1.5, size * 0.09)
    dot_r = size * 0.20

    for y in range(size):
        for x in range(size):
            px = x - center
            py = y - center
            dist = math.hypot(px, py)
            a_ring = clamp01(0.5 - (abs(dist - outer_r) - ring_w * 0.5))
            a_dot = clamp01(0.5 - (dist - dot_r))
            if a_dot > 0.0 or a_ring > 0.0:
                # Neutral ring + subtle red center dot
                a = max(a_ring, a_dot)
                r = lerp(225.0, 224.0, a_dot / a if a > 0 else 0)
                g = lerp(229.0, 68.0, a_dot / a if a > 0 else 0)
                b = lerp(236.0, 60.0, a_dot / a if a > 0 else 0)
                idx = (y * size + x) * 4
                buf[idx] = int(round(r))
                buf[idx + 1] = int(round(g))
                buf[idx + 2] = int(round(b))
                buf[idx + 3] = int(round(a * 255))
    return encode_png(size, size, bytes(buf))


def build_ico(png_entries: list[tuple[int, bytes]]) -> bytes:
    # ICO header: reserved=0, type=1 (icon), count=N
    header = struct.pack("<HHH", 0, 1, len(png_entries))
    offset = 6 + 16 * len(png_entries)
    dirs = bytearray()
    payload = bytearray()
    for size, data in png_entries:
        dim = 0 if size >= 256 else size
        dirs.extend(struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(data), offset))
        payload.extend(data)
        offset += len(data)
    return header + bytes(dirs) + bytes(payload)


def main() -> None:
    os.makedirs(OUT_DIR, exist_ok=True)
    png_32 = render_app_icon(32)
    png_128 = render_app_icon(128)
    png_256 = render_app_icon(256)
    tray_32 = render_tray_icon(32)
    ico = build_ico([(32, png_32), (256, png_256)])

    files = {
        "32x32.png": png_32,
        "128x128.png": png_128,
        "128x128@2x.png": png_256,
        "icon.png": png_256,
        "tray.png": tray_32,
        "icon.ico": ico,
    }
    for name, content in files.items():
        path = os.path.join(OUT_DIR, name)
        with open(path, "wb") as f:
            f.write(content)
        print(f"wrote {path} ({len(content)} bytes)")


if __name__ == "__main__":
    main()
