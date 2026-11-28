#!/usr/bin/env python3
"""Comparison sheets for the NotchUsage design passes.

Two modes:
  compare-shots.py            -> before-after.png (before/ vs after/ dirs)
  compare-shots.py three      -> three-stage.png (original/ gabriel/ emil/,
                                 plus the emil/state-*.png frames as a strip)

Settle times are computed from the spring constants in code (not estimated):
a UIKit/SwiftUI spring's ω = 2π/response; critically damped motion is
x(t) = (1+ωt)·e^(−ωt), underdamped is the usual damped cosine. "Settled" =
the last time |x(t)| exceeds 1% of the initial displacement.
"""
from PIL import Image, ImageDraw, ImageFont
import math
import os
import sys

BASE = "/tmp/notch-usage-shots"
BG = (17, 17, 17)
MARGIN, GAP, LABEL_H = 32, 32, 30
COL_W = 420  # renders are 2x, shown at 1x

font = lambda size, bold=False: ImageFont.truetype(
    "/System/Library/Fonts/Helvetica.ttc", size, index=1 if bold else 0)


# ---------- spring settle math (from the constants in PanelView.swift) --------

def _x_underdamped(t, response, damping):
    w = 2 * math.pi / response
    wd = w * math.sqrt(1 - damping * damping)
    z = damping
    return math.exp(-z * w * t) * (math.cos(wd * t) + (z / math.sqrt(1 - z * z)) * math.sin(wd * t))


def _x_critical(t, response):
    w = 2 * math.pi / response
    return (1 + w * t) * math.exp(-w * t)


def settle_time(response, damping):
    """Last t (s) where the step response |x(t)| > 0.01."""
    f = (lambda t: _x_critical(t, response)) if damping >= 1.0 \
        else (lambda t: _x_underdamped(t, response, damping))
    last, t = 0.0, 0.0
    while t < 5.0:
        if abs(f(t)) > 0.01:
            last = t
        t += 0.001
    return last


def overshoot_pct(response, damping):
    """How far past rest the spring goes, in % of the displacement."""
    if damping >= 1.0:
        return 0.0
    t, worst = 0.0, 0.0
    while t < 5.0:
        worst = min(worst, _x_underdamped(t, response, damping))
        t += 0.0005
    return -worst * 100


# sanity checks on the math itself
assert abs(settle_time(0.22, 1.0) - 0.22 * 6.638 / (2 * math.pi)) < 0.01, "critical settle"
assert abs(settle_time(0.16, 1.0) - 0.16 * 6.638 / (2 * math.pi)) < 0.01
assert 1.5 < overshoot_pct(0.42, 0.78) < 2.5, "overshoot should be ~2%"
assert settle_time(0.42, 0.78) > settle_time(0.30, 1.0), "original must settle slower"


# ---------- helpers ----------

def load(name, width=COL_W):
    im = Image.open(os.path.join(BASE, name))
    w, h = im.size
    return im.resize((width, int(h * width / w)), Image.LANCZOS)


def header(draw, lines):
    y = MARGIN
    for i, t in enumerate(lines):
        draw.text((MARGIN, y), t, font=font(17 if i == 0 else 14, bold=(i == 0)),
                  fill=(255, 255, 255) if i == 0 else (180, 180, 180))
        y += 26 if i == 0 else 24
    return y


def paste(draw, sheet, img, x, y, label):
    draw.text((x, y - 22), label, font=font(13), fill=(160, 160, 160))
    sheet.paste(img, (x, y))


def save(sheet, name):
    out = os.path.join(BASE, name)
    sheet.save(out)
    if sheet.width > 1400:
        sheet2 = sheet.resize((1400, int(sheet.height * 1400 / sheet.width)), Image.LANCZOS)
    else:
        sheet2 = sheet
    small = out.replace(".png", "-1400.png")
    sheet2.save(small)
    print(out, sheet.size, "->", small)


def panel_h(path):
    return Image.open(os.path.join(BASE, path)).height / 2  # 2x render -> pt


# ---------- two-stage (original) ----------

def two_stage():
    header_h = 170
    main_b, main_a = load("before/expanded.png"), load("after/expanded.png")
    set_b, set_a = load("before/settings.png"), load("after/settings.png")
    main_h, set_h = max(main_b.height, main_a.height), max(set_b.height, set_a.height)
    W = MARGIN * 2 + COL_W * 2 + GAP
    H = MARGIN + header_h + LABEL_H + main_h + GAP + LABEL_H + set_h + MARGIN
    im = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(im)
    h_b, h_a = panel_h("before/expanded.png"), panel_h("after/expanded.png")
    header(d, [
        "NotchUsage — design-review pass",
        "smallest text 9 -> 10 pt   -   lowest text contrast 3.66:1 -> 6.25:1+   -   lines per Claude row 4 -> 2",
        f"total panel height {h_b:.0f} pt -> {h_a:.0f} pt   -   overshoot on open yes -> no   -   row stagger yes -> no",
        "new: compact rows with mini bars + pace ticks, click a row for resets/scoped windows, domain-trimmed",
        "titles, column summary, symbol status dots, 'fast' tag, friendly error copy, --data-dir/--now flags",
    ])
    y0 = MARGIN + header_h + LABEL_H
    paste(d, im, main_b, MARGIN, y0, "Before")
    paste(d, im, main_a, MARGIN + COL_W + GAP, y0, "After")
    y1 = y0 + main_h + GAP + LABEL_H
    paste(d, im, set_b, MARGIN, y1, "Before")
    paste(d, im, set_a, MARGIN + COL_W + GAP, y1, "After")
    save(im, "before-after.png")


# ---------- three-stage ----------

def fmt_spring(response, damping):
    s = settle_time(response, damping)
    os_pct = overshoot_pct(response, damping)
    base = f"{response:.2f}/{damping:.2f}"
    tail = f"settle {s * 1000:.0f} ms" + (f", +{os_pct:.0f}% overshoot" if os_pct > 0.4 else "")
    return f"{base} ({tail})"


def three_stage():
    stages = [("original", "Original"), ("gabriel", "Gabriel pass"), ("emil", "Gabriel + Emil pass")]
    mains = [load(f"{d}/expanded.png") for d, _ in stages]
    sets = [load(f"{d}/settings.png") for d, _ in stages]
    states = [(os.path.join(BASE, "emil", n), n)
              for n in ["state-hover.png", "state-press.png", "state-details.png",
                        "state-delete.png", "state-transition.png"]]
    states = [(p, n) for p, n in states if os.path.exists(p)]

    def content_crop(im, pad=12):
        # Crop to the non-black content bbox + pad; these frames are mostly
        # empty black.
        gray = im.convert("L")
        mask = gray.point(lambda v: 255 if v > 20 else 0)
        bbox = mask.getbbox()
        if not bbox:
            return im
        l, t, r, b = bbox
        return im.crop((max(l - pad, 0), max(t - pad, 0),
                        min(r + pad, im.width), min(b + pad, im.height)))

    # 2-column grid at 2x the previous scale (labels need room).
    state_w = 2 * ((MARGIN * 2 + COL_W * 3 + GAP * 2 - MARGIN * 2 - GAP * (len(states) - 1)) // max(len(states), 1))
    state_ims = []
    for p, n in states:
        im_ = content_crop(Image.open(p).convert("RGB"))
        state_ims.append(im_.resize((state_w, int(im_.height * state_w / im_.width)), Image.LANCZOS))

    heights = [panel_h(f"{d}/expanded.png") for d, _ in stages]
    rows = [
        ("open", fmt_spring(0.42, 0.78), fmt_spring(0.30, 1.0), fmt_spring(0.22, 1.0)),
        ("close", fmt_spring(0.32, 0.90), fmt_spring(0.24, 1.0), fmt_spring(0.16, 1.0)),
        ("page change", fmt_spring(0.38, 0.86) + ", 420 pt slide",
         fmt_spring(0.28, 1.0) + ", 420 pt slide",
         fmt_spring(0.24, 1.0) + ", 24 pt + blur"),
        ("row stagger", "25 ms x 12 rows", "none", "none"),
        ("press feedback", "none", "none", "scale 0.97 / 0.96 + opacity 0.85"),
        ("hover states", "back button only", "back button only", "every control + clickable rows"),
        ("number change", "jump", "jump", "numeric roll 0.2 s, bars 0.25 s"),
        ("panel height", f"{heights[0]:.0f} pt", f"{heights[1]:.0f} pt", f"{heights[2]:.0f} pt"),
    ]
    para_h, table_row_h = 90, 22
    header_h = para_h + table_row_h * (len(rows) + 1) + 14

    main_h = max(i.height for i in mains)
    set_h = max(i.height for i in sets)
    # strip: title line + 16 px, then a 2-col grid, each label 8 px above its frame
    strip_rows = []
    for i in range(0, len(state_ims), 2):
        strip_rows.append(state_ims[i:i + 2])
    states_h = 0
    if state_ims:
        states_h = 22 + 16
        for row in strip_rows:
            states_h += 18 + 8 + max(i.height for i in row) + GAP
    W = MARGIN * 2 + COL_W * 3 + GAP * 2
    H = MARGIN + header_h + LABEL_H + main_h + GAP + LABEL_H + set_h + states_h + MARGIN
    im = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(im)

    y = header(d, [
        "NotchUsage — two design passes",
        "pass 1 (Gabriel): type floor 10 pt, contrast floor 6.25:1, compact rows, column summary, no overshoot, no stagger",
        "pass 2 (Emil): press feedback everywhere, hover states, numeric roll, faster asymmetric springs,",
        "24 pt + blur page change, spinner gating — measured from the spring constants in the code",
    ])
    # measured table
    col_x = [MARGIN, MARGIN + 130, MARGIN + 130 + COL_W, MARGIN + 130 + COL_W * 2]
    d.text((col_x[1], y), "Original", font=font(13, bold=True), fill=(230, 230, 230))
    d.text((col_x[2], y), "Gabriel pass", font=font(13, bold=True), fill=(230, 230, 230))
    d.text((col_x[3], y), "Gabriel + Emil", font=font(13, bold=True), fill=(230, 230, 230))
    y += table_row_h
    for name, a, b, c in rows:
        d.text((col_x[0], y), name, font=font(12), fill=(150, 150, 150))
        d.text((col_x[1], y), a, font=font(12), fill=(200, 200, 200))
        d.text((col_x[2], y), b, font=font(12), fill=(200, 200, 200))
        d.text((col_x[3], y), c, font=font(12), fill=(200, 200, 200))
        y += table_row_h

    y0 = MARGIN + header_h + LABEL_H
    for i, ((_, label), img) in enumerate(zip(stages, mains)):
        paste(d, im, img, MARGIN + i * (COL_W + GAP), y0, label)
    y1 = y0 + main_h + GAP + LABEL_H
    for i, ((_, label), img) in enumerate(zip(stages, sets)):
        paste(d, im, img, MARGIN + i * (COL_W + GAP), y1, label)
    if state_ims:
        y2 = y1 + set_h + GAP
        d.text((MARGIN, y2), "States added in the Emil pass (hover, press, details, delete confirm, page transition)",
               font=font(13, bold=True), fill=(230, 230, 230))
        y2 += 22 + 16
        labels = ["hover", "pressed refresh", "details open", "delete confirm", "page transition 50%"]
        for r, row in enumerate(strip_rows):
            row_h = max(i.height for i in row)
            for c, img in enumerate(row):
                i = r * 2 + c
                x = MARGIN + c * (state_w + GAP)
                d.text((x, y2), labels[i] if i < len(labels) else "",
                       font=font(13), fill=(160, 160, 160))
                im.paste(img, (x, y2 + 18 + 8))
            y2 += 18 + 8 + row_h + GAP
    save(im, "three-stage.png")


def collapse_sheet():
    """collapse/{expanded,collapsed-claude,minimal}.png -> collapse/compare.png:
    three columns with each panel's measured height in pt under its label."""
    outdir = os.path.join(BASE, "collapse")
    cols = [("expanded.png", "All open"),
            ("collapsed-claude.png", "Claude collapsed"),
            ("minimal.png", "Everything minimized")]
    ims = []
    for n, _ in cols:
        im_ = Image.open(os.path.join(outdir, n))
        ims.append((im_.resize((COL_W, int(im_.height * COL_W / im_.width)), Image.LANCZOS),
                    im_.height / 2))   # 2x render -> pt
    header_h = 70
    hmax = max(i.height for i, _ in ims)
    W = MARGIN * 2 + COL_W * 3 + GAP * 2
    H = MARGIN + header_h + LABEL_H + hmax + LABEL_H + MARGIN
    im = Image.new("RGB", (W, H), BG)
    d = ImageDraw.Draw(im)
    header(d, [
        "NotchUsage — provider collapse",
        "right-click a row or group header to collapse; single-row providers go one-line",
    ])
    for i, ((_, label), (img, hpt)) in enumerate(zip(cols, ims)):
        x = MARGIN + i * (COL_W + GAP)
        paste(d, im, img, x, MARGIN + header_h + LABEL_H, label)
        d.text((x, MARGIN + header_h + LABEL_H + img.height + 6),
               f"{hpt:.0f} pt", font=font(12), fill=(150, 150, 150))
    out = os.path.join(outdir, "compare.png")
    im.save(out)
    print(out, im.size)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "three":
        three_stage()
    elif len(sys.argv) > 1 and sys.argv[1] == "collapse":
        collapse_sheet()
    else:
        two_stage()
