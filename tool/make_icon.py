"""Builds MewHub's minimalist icon set from the master artwork in tool/icon_art.png.

The master artwork is a minimalist warm-ivory cat-eared chat bubble with curved
eyes and a 4-point AI sparkle on a smooth warm caramel-apricot gradient.
This pure-Pillow script extracts clean anti-aliased masks and writes (1024px):
  assets/images/icon.png       full icon (iOS / in-app), opaque RGB
  assets/images/icon_bg.png    adaptive background: silky bilinear caramel gradient
  assets/images/icon_fg.png    adaptive foreground: ivory cat-bubble + caramel eyes/sparkle + soft shadow in strict safe zone
  assets/images/icon_mono.png  monochrome white silhouette with punched-out eyes & sparkle (Android 13 themed icon)
Then run `dart run flutter_launcher_icons`.

usage: python3 tool/make_icon.py
"""

from collections import deque
import math
from PIL import Image, ImageChops, ImageFilter

ART = 'tool/icon_art.png'
OUT = 'assets/images/'
N = 1024

# Pure warm ivory body and rich roasted-caramel facial accent (eyes + 4-pt AI sparkle).
IVORY_RGB = (255, 253, 249)
FEATURE_RGB = (164, 103, 63)
SHADOW_RGB = (92, 46, 20)

# iOS full-bleed icon optical span (width fraction of 1024px; ~19% margin on left/right).
IOS_WIDTH_SPAN = 0.61

# Android Adaptive Icon safe zone: 66dp guaranteed circle inside 108dp canvas
# => guaranteed safe radius = (66 / 108) / 2 = 0.3055 * N (~312.9px).
# Keep every visible pixel of the foreground & monochrome emblem within
# 0.252 * N (~258px, ~50.4% of 108dp canvas => ~76% of 72dp / ~82% of 66dp mask)
# so circle, squircle, and teardrop launchers have lush, balanced breathing room.
ADAPTIVE_MAX_RADIUS = 0.252 * N


def sample_corners(im: Image.Image) -> tuple[tuple[float, ...], ...]:
    """Samples average RGB of the four 32x32 corners to fit a noise-free gradient."""
    w, h = im.size
    boxes = [
        (0, 0, 32, 32),
        (w - 32, 0, w, 32),
        (0, h - 32, 32, h),
        (w - 32, h - 32, w, h),
    ]
    return tuple(
        tuple(float(v) for v in im.crop(box).resize((1, 1), Image.BOX).getpixel((0, 0)))
        for box in boxes
    )


def build_gradient(size: int, corners: tuple[tuple[float, ...], ...]) -> Image.Image:
    """Renders a silky smooth bilinear gradient matching the artwork's four corners."""
    tl, tr, bl, br = corners
    buf = bytearray(size * size * 3)
    inv = 1.0 / (size - 1)
    idx = 0
    for y in range(size):
        ty = y * inv
        omt = 1.0 - ty
        # Interpolate left and right edge colors for row y.
        lr = tl[0] * omt + bl[0] * ty
        lg = tl[1] * omt + bl[1] * ty
        lb = tl[2] * omt + bl[2] * ty
        rr = tr[0] * omt + br[0] * ty
        rg = tr[1] * omt + br[1] * ty
        rb = tr[2] * omt + br[2] * ty
        dr = (rr - lr) * inv
        dg = (rg - lg) * inv
        db = (rb - lb) * inv
        r, g, b = lr, lg, lb
        for _ in range(size):
            buf[idx] = max(0, min(255, round(r)))
            buf[idx + 1] = max(0, min(255, round(g)))
            buf[idx + 2] = max(0, min(255, round(b)))
            idx += 3
            r += dr
            g += dg
            b += db
    return Image.frombytes('RGB', (size, size), bytes(buf))


def extract_masks(art: Image.Image, bg: Image.Image) -> tuple[Image.Image, Image.Image, Image.Image]:
    """Extracts anti-aliased masks:
    - cutout_alpha: ivory cat-bubble body with eyes & 4-pt sparkle punched out (0..255)
    - outer_alpha: filled outer silhouette of the cat-bubble (0..255)
    - feature_alpha: anti-aliased mask of ONLY the eyes & 4-pt sparkle inside the body (0..255)
    """
    w, h = art.size
    art_bytes = art.tobytes()
    bg_bytes = bg.tobytes()

    # The warm caramel background and caramel eyes/sparkle have low blue channel
    # (~60..115), whereas the warm-ivory cat body sits near B=248..253.
    # Comparing B against the local background B yields clean subpixel antialiasing
    # and automatically excludes the darker caramel drop shadow outside the silhouette.
    cutout_raw = bytearray(w * h)
    for i in range(w * h):
        off = i * 3
        b_art = art_bytes[off + 2]
        b_bg = bg_bytes[off + 2]
        lo = b_bg + 18.0
        hi = 244.0
        if b_art <= lo:
            a = 0
        elif b_art >= hi:
            a = 255
        else:
            a = round(((b_art - lo) / (hi - lo)) * 255.0)
        cutout_raw[i] = a

    # Flood-fill the exterior (cutout == 0) from borders to distinguish the outside
    # background from interior negative-space features (eyes + 4-pt AI sparkle).
    outside = bytearray(w * h)
    q = deque()
    for x in range(w):
        for y in (0, h - 1):
            p = y * w + x
            if cutout_raw[p] < 128 and not outside[p]:
                outside[p] = 1
                q.append((x, y))
    for y in range(h):
        for x in (0, w - 1):
            p = y * w + x
            if cutout_raw[p] < 128 and not outside[p]:
                outside[p] = 1
                q.append((x, y))

    while q:
        x, y = q.popleft()
        if x > 0:
            p = y * w + (x - 1)
            if not outside[p] and cutout_raw[p] < 128:
                outside[p] = 1
                q.append((x - 1, y))
        if x + 1 < w:
            p = y * w + (x + 1)
            if not outside[p] and cutout_raw[p] < 128:
                outside[p] = 1
                q.append((x + 1, y))
        if y > 0:
            p = (y - 1) * w + x
            if not outside[p] and cutout_raw[p] < 128:
                outside[p] = 1
                q.append((x, y - 1))
        if y + 1 < h:
            p = (y + 1) * w + x
            if not outside[p] and cutout_raw[p] < 128:
                outside[p] = 1
                q.append((x, y + 1))

    # Build exterior distance-preserving outer silhouette:
    # - Pixels connected to the outside keep their anti-aliased edge from cutout_raw
    #   (so the outer rim stays 100% smooth), while interior holes become solid 255.
    # - Dilate `outside` by 2px so anti-aliased outer boundary pixels (>=128) keep
    #   their exact subpixel alpha instead of jumping to 255.
    outside_img = Image.frombytes('L', (w, h), bytes(255 if v else 0 for v in outside))
    near_outside = outside_img.filter(ImageFilter.MaxFilter(5)).tobytes()

    outer_raw = bytearray(w * h)
    feature_raw = bytearray(w * h)
    for i in range(w * h):
        if near_outside[i]:
            outer_raw[i] = cutout_raw[i]
            feature_raw[i] = 0
        else:
            outer_raw[i] = 255
            feature_raw[i] = 255 - cutout_raw[i]

    cutout_alpha = Image.frombytes('L', (w, h), bytes(cutout_raw))
    outer_alpha = Image.frombytes('L', (w, h), bytes(outer_raw))
    feature_alpha = Image.frombytes('L', (w, h), bytes(feature_raw))
    return cutout_alpha, outer_alpha, feature_alpha


def max_radius_from_center(mask: Image.Image) -> float:
    """Computes maximum Euclidean distance from image center across pixels with alpha > 16."""
    w, h = mask.size
    cx, cy = (w - 1) / 2.0, (h - 1) / 2.0
    data = mask.tobytes()
    best_sq = 0.0
    for y in range(h):
        dy = y - cy
        dy_sq = dy * dy
        row = y * w
        for x in range(w):
            if data[row + x] > 16:
                dx = x - cx
                r_sq = dx * dx + dy_sq
                if r_sq > best_sq:
                    best_sq = r_sq
    return math.sqrt(best_sq)


def place_centered(mask: Image.Image, bbox: tuple[int, int, int, int], scale: float, y_nudge: float = 0.0) -> Image.Image:
    """Crops mask to bbox, scales cleanly with Lanczos, and centers on an NxN canvas."""
    cw = bbox[2] - bbox[0]
    ch = bbox[3] - bbox[1]
    tw = max(1, round(cw * scale))
    th = max(1, round(ch * scale))
    cropped = mask.crop(bbox).resize((tw, th), Image.LANCZOS)
    out = Image.new('L', (N, N), 0)
    ox = (N - tw) // 2
    oy = (N - th) // 2 + round(N * y_nudge)
    out.paste(cropped, (ox, oy))
    return out


def render_emblem_layer(outer_a: Image.Image, feature_a: Image.Image, shadow_blur: float, shadow_dy: int) -> Image.Image:
    """Composites soft warm drop shadow + pure ivory cat-bubble + roasted caramel eyes/sparkle."""
    layer = Image.new('RGBA', (N, N), (0, 0, 0, 0))

    # Subtle warm ambient drop shadow shifted gently downward.
    sh_alpha = ImageChops.offset(outer_a, 0, shadow_dy).filter(ImageFilter.GaussianBlur(shadow_blur))
    sh_alpha = sh_alpha.point(lambda v: round(v * 0.20))
    shadow = Image.new('RGBA', (N, N), (*SHADOW_RGB, 0))
    shadow.putalpha(sh_alpha)
    layer.alpha_composite(shadow)

    # Pure warm ivory cat-bubble silhouette.
    body = Image.new('RGBA', (N, N), (*IVORY_RGB, 0))
    body.putalpha(outer_a)
    layer.alpha_composite(body)

    # Crisp warm roasted-caramel curved eyes & 4-point AI sparkle inside the ivory silhouette.
    features = Image.new('RGBA', (N, N), (*FEATURE_RGB, 0))
    features.putalpha(feature_a)
    layer.alpha_composite(features)

    return layer


def main() -> None:
    art = Image.open(ART).convert('RGB').resize((N, N), Image.LANCZOS)
    corners = sample_corners(art)
    bg = build_gradient(N, corners)
    bg.save(OUT + 'icon_bg.png', optimize=True)

    cutout_a, outer_a, feature_a = extract_masks(art, bg)
    bbox = outer_a.point(lambda v: 255 if v > 16 else 0).getbbox()
    if bbox is None:
        raise RuntimeError('Failed to detect foreground emblem in ' + ART)
    cw = bbox[2] - bbox[0]

    # 1. Full-bleed iOS / in-app icon (1024x1024 opaque RGB).
    ios_scale = (IOS_WIDTH_SPAN * N) / cw
    ios_outer = place_centered(outer_a, bbox, ios_scale, y_nudge=0.008)
    ios_feat = place_centered(feature_a, bbox, ios_scale, y_nudge=0.008)
    ios_emblem = render_emblem_layer(ios_outer, ios_feat, shadow_blur=N * 0.018, shadow_dy=round(N * 0.014))
    full_icon = bg.convert('RGBA')
    full_icon.alpha_composite(ios_emblem)
    full_icon.convert('RGB').save(OUT + 'icon.png', optimize=True)

    # 2. Android Adaptive Icon foreground & monochrome (strictly within circular safe zone).
    # Measure native max radius at scale=1.0 once centered, then solve exact safe scale.
    probe = place_centered(outer_a, bbox, 1.0, y_nudge=0.008)
    native_r = max_radius_from_center(probe)
    fg_scale = min((0.55 * N) / cw, ADAPTIVE_MAX_RADIUS / native_r)

    fg_outer = place_centered(outer_a, bbox, fg_scale, y_nudge=0.008)
    fg_feat = place_centered(feature_a, bbox, fg_scale, y_nudge=0.008)
    fg_cutout = place_centered(cutout_a, bbox, fg_scale, y_nudge=0.008)

    actual_r = max_radius_from_center(fg_outer)
    fg_emblem = render_emblem_layer(fg_outer, fg_feat, shadow_blur=N * 0.014, shadow_dy=round(N * 0.011))
    fg_emblem.save(OUT + 'icon_fg.png', optimize=True)

    # 3. Android 13+ monochrome themed icon: pure white silhouette with transparent eyes & sparkle.
    mono = Image.new('RGBA', (N, N), (255, 255, 255, 0))
    mono.putalpha(fg_cutout)
    mono.save(OUT + 'icon_mono.png', optimize=True)

    print(
        f'icons written | ios_scale={ios_scale:.3f} | fg_scale={fg_scale:.3f} '
        f'| fg_max_radius={actual_r:.1f}px ({actual_r / N * 200:.1f}% dia <= 61.1% safe circle)'
    )


if __name__ == '__main__':
    main()
