#!/usr/bin/env python3
"""Deterministic macOS HIG Squircle app-icon builder and validator.

Uses macOS native CoreGraphics + ImageIO (via `xcrun swift`) so zero third-party
Python imaging packages are required. Produces a 1024x1024 sRGB RGBA PNG with:
  - 824x824 continuous superellipse squircle (n = 4.9) centered on 1024x1024
  - Two-layer macOS ambient + contact drop shadow
  - Subtle top-lit specular glass inner rim and dark outer hairline
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

SWIFT_RENDERER = r"""
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: renderer <input-image> <output-png>\n", stderr)
    exit(2)
}
let inputURL = URL(fileURLWithPath: args[1])
let outputURL = URL(fileURLWithPath: args[2])

guard let src = CGImageSourceCreateWithURL(inputURL as CFURL, nil),
      let sourceImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fputs("Failed to load input image: \(inputURL.path)\n", stderr)
    exit(1)
}

let canvasSize: CGFloat = 1024.0
let iconSize: CGFloat = 824.0
let half: CGFloat = iconSize / 2.0
let cx: CGFloat = canvasSize / 2.0
let cy: CGFloat = canvasSize / 2.0
let exponent: Double = 4.9

func makeSquirclePath(inset: CGFloat = 0.0) -> CGPath {
    let path = CGMutablePath()
    let radius = half - inset
    let steps = 720
    for i in 0..<steps {
        let theta = (Double(i) / Double(steps)) * 2.0 * Double.pi
        let cosT = cos(theta)
        let sinT = sin(theta)
        let sx = (cosT >= 0 ? 1.0 : -1.0) * pow(abs(cosT), 2.0 / exponent)
        let sy = (sinT >= 0 ? 1.0 : -1.0) * pow(abs(sinT), 2.0 / exponent)
        let pt = CGPoint(x: cx + CGFloat(sx) * radius, y: cy + CGFloat(sy) * radius)
        if i == 0 {
            path.move(to: pt)
        } else {
            path.addLine(to: pt)
        }
    }
    path.closeSubpath()
    return path
}

guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let ctx = CGContext(
        data: nil,
        width: Int(canvasSize),
        height: Int(canvasSize),
        bitsPerComponent: 8,
        bytesPerRow: Int(canvasSize) * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      ) else {
    fputs("Failed to create CGContext\n", stderr)
    exit(1)
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high
ctx.clear(CGRect(x: 0, y: 0, width: canvasSize, height: canvasSize))

let squircle = makeSquirclePath(inset: 0.0)
let iconRect = CGRect(x: cx - half, y: cy - half, width: iconSize, height: iconSize)

// 1. Ambient soft drop shadow (macOS Dock / Finder elevation)
ctx.saveGState()
ctx.setShadow(
    offset: CGSize(width: 0, height: -14),
    blur: 28,
    color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.34])
)
ctx.addPath(squircle)
ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.05, 0.08, 0.14, 1.0])!)
ctx.fillPath()
ctx.restoreGState()

// 2. Tighter contact shadow directly under the bottom rim
ctx.saveGState()
ctx.setShadow(
    offset: CGSize(width: 0, height: -4),
    blur: 8,
    color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.22])
)
ctx.addPath(squircle)
ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.05, 0.08, 0.14, 1.0])!)
ctx.fillPath()
ctx.restoreGState()

// 3. Draw artwork clipped cleanly into the continuous squircle
ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()
// Subtle 1% bleed overscan to eliminate any edge interpolation seam.
let drawRect = iconRect.insetBy(dx: -4, dy: -4)
ctx.draw(sourceImage, in: drawRect)

// 4. Top-lit specular inner glass rim (Liquid Glass macOS 26/27 polish)
let innerRim = makeSquirclePath(inset: 1.5)
ctx.saveGState()
ctx.addPath(innerRim)
ctx.setLineWidth(3.0)
ctx.replacePathWithStrokedPath()
ctx.clip()
let rimColors = [
    CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.44])!,
    CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.14])!,
    CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.05])!,
    CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.16])!,
] as CFArray
if let rimGradient = CGGradient(
    colorsSpace: colorSpace,
    colors: rimColors,
    locations: [0.0, 0.25, 0.78, 1.0]
) {
    ctx.drawLinearGradient(
        rimGradient,
        start: CGPoint(x: cx, y: cy + half),
        end: CGPoint(x: cx, y: cy - half),
        options: []
    )
}
ctx.restoreGState()
ctx.restoreGState()

// 5. Hairline dark edge stroke for light-mode contrast
ctx.saveGState()
ctx.addPath(makeSquirclePath(inset: 0.5))
ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.0, 0.0, 0.0, 0.16])!)
ctx.setLineWidth(1.0)
ctx.strokePath()
ctx.restoreGState()

guard let outImage = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(
        outputURL as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
      ) else {
    fputs("Failed to create PNG destination: \(outputURL.path)\n", stderr)
    exit(1)
}
CGImageDestinationAddImage(dest, outImage, nil)
guard CGImageDestinationFinalize(dest) else {
    fputs("Failed to finalize PNG: \(outputURL.path)\n", stderr)
    exit(1)
}
"""


def parse_png_info(path: Path) -> dict:
    raw = path.read_bytes()
    if raw[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path} is not a valid PNG")
    pos = 8
    width = height = bit_depth = color_type = None
    idat_chunks: list[bytes] = []
    while pos + 8 <= len(raw):
        length, ctype = struct.unpack(">I4s", raw[pos : pos + 8])
        data = raw[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", data[:10])
        elif ctype == b"IDAT":
            idat_chunks.append(data)
        elif ctype == b"IEND":
            break
    if width is None or height is None:
        raise ValueError(f"{path} missing IHDR")
    info = {
        "width": width,
        "height": height,
        "bit_depth": bit_depth,
        "color_type": color_type,
        "sha256": hashlib.sha256(raw).hexdigest(),
    }
    if color_type == 6 and bit_depth == 8 and idat_chunks:
        decompressed = zlib.decompress(b"".join(idat_chunks))
        stride = width * 4
        prev = bytearray(stride)
        corner_alpha = None
        center_alpha = None
        target_mid = height // 2
        offset = 0
        for y in range(height):
            filt = decompressed[offset]
            offset += 1
            row = bytearray(decompressed[offset : offset + stride])
            offset += stride
            if filt == 1:
                for i in range(4, stride):
                    row[i] = (row[i] + row[i - 4]) & 0xFF
            elif filt == 2:
                for i in range(stride):
                    row[i] = (row[i] + prev[i]) & 0xFF
            elif filt == 3:
                for i in range(stride):
                    a = row[i - 4] if i >= 4 else 0
                    b = prev[i]
                    row[i] = (row[i] + ((a + b) >> 1)) & 0xFF
            elif filt == 4:
                for i in range(stride):
                    a = row[i - 4] if i >= 4 else 0
                    b = prev[i]
                    c = prev[i - 4] if i >= 4 else 0
                    p = a + b - c
                    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                    pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                    row[i] = (row[i] + pr) & 0xFF
            if y == 4:
                corner_alpha = row[4 * 4 + 3]
            if y == target_mid:
                center_alpha = row[(width // 2) * 4 + 3]
                break
            prev = row
        info["corner_alpha"] = corner_alpha
        info["center_alpha"] = center_alpha
    return info


def repo_icon_targets(repo: Path) -> tuple[list[Path], Path]:
    if (repo / "apps/xVolumeApp/xvolume.icon").exists():
        return (
            [
                repo / "icon.png",
                repo / "apps/DockTilePlugin/DockIcon.png",
                repo / "apps/xVolumeApp/xvolume.icon/Assets/icon.png",
            ],
            repo / "apps/xVolumeApp/xvolume.icon/icon.json",
        )
    raise RuntimeError(f"Could not detect xVolume icon bundle layout under {repo}")


def render_squircle(input_path: Path, output_path: Path) -> None:
    with tempfile.NamedTemporaryFile("w", suffix=".swift", delete=False) as tf:
        tf.write(SWIFT_RENDERER)
        script_path = Path(tf.name)
    try:
        subprocess.run(
            ["xcrun", "swift", str(script_path), str(input_path), str(output_path)],
            check=True,
        )
    finally:
        script_path.unlink(missing_ok=True)


def verify_repo(repo: Path) -> None:
    targets, icon_json = repo_icon_targets(repo)
    json.loads(icon_json.read_text(encoding="utf-8"))
    digests: set[str] = set()
    for p in targets:
        if not p.is_file():
            raise SystemExit(f"ERROR: missing icon file {p}")
        info = parse_png_info(p)
        if info["width"] != 1024 or info["height"] != 1024:
            raise SystemExit(f"ERROR: {p} is {info['width']}x{info['height']}, expected 1024x1024")
        if info["color_type"] != 6 or info["bit_depth"] != 8:
            raise SystemExit(f"ERROR: {p} must be 8-bit RGBA PNG (got color_type={info['color_type']})")
        if info.get("corner_alpha") != 0:
            raise SystemExit(f"ERROR: {p} corner is not transparent (alpha={info.get('corner_alpha')})")
        if info.get("center_alpha") != 255:
            raise SystemExit(f"ERROR: {p} center is not opaque (alpha={info.get('center_alpha')})")
        digests.add(info["sha256"])
        print(f"OK {p.relative_to(repo)}: 1024x1024 RGBA squircle sha256={info['sha256'][:12]}")
    if len(digests) != 1:
        raise SystemExit("ERROR: icon.png, DockIcon.png, and *.icon/Assets/icon.png are out of sync")
    print(f"OK {icon_json.relative_to(repo)}: valid JSON")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build or verify macOS Squircle app icons")
    parser.add_argument("--input", type=Path, help="Raw 1024x1024 full-bleed source artwork (PNG/JPG)")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--verify", action="store_true", help="Verify existing repo icons without modifying")
    args = parser.parse_args()

    repo = args.repo.resolve()
    if args.verify:
        verify_repo(repo)
        return 0

    if not args.input or not args.input.is_file():
        parser.error("--input <path> is required unless --verify is passed")

    targets, _ = repo_icon_targets(repo)
    with tempfile.TemporaryDirectory(prefix="app-icon-build-") as tmp:
        rendered = Path(tmp) / "squircle.png"
        render_squircle(args.input.resolve(), rendered)
        for dst in targets:
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(rendered, dst)

    verify_repo(repo)
    return 0


if __name__ == "__main__":
    sys.exit(main())
