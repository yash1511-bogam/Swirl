#!/usr/bin/env python3
"""Draws Swirl's arrows and the cloud services' logos as vector drawables.

    python3 Android/tools/artwork.py

The arrow's corners, sizes and colours are the ones in Shared/LayeredArrow.swift. Run this again when they change.
"""
import math, pathlib, re, xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "Android/app/src/main/res/drawable"

CORNERS = [(374, 192, 62), (650, 192, 62), (650, 484, 34), (846, 484, 66), (512, 842, 70), (178, 484, 66), (374, 484, 34)]
LAYERS = [  # scale, middle, top, bottom (Display P3), strength in one colour
    (1, 500, (0.12, 0.52, 0.86), (0.18, 0.33, 0.80), 0.30),
    (0.802, 552.5, (0.31, 0.21, 0.82), (0.46, 0.18, 0.72), 0.24),
    (0.625, 599, (0.60, 0.17, 0.79), (0.68, 0.17, 0.56), 0.28),
    (0.471, 639.5, (0.81, 0.19, 0.48), (0.76, 0.18, 0.29), 0.34),
    (0.334, 675, (0.88, 0.25, 0.21), (0.80, 0.36, 0.10), 0.45),
    (0.216, 707, (1.00, 0.88, 0.47), (0.98, 0.70, 0.22), 1),
]


def offset(corners, by):
    """The same outline, moved outwards. Outer corners get rounder and inner ones tighter."""
    count, lines = len(corners), []
    for i in range(count):
        (x1, y1, _), (x2, y2, _) = corners[i], corners[(i + 1) % count]
        dx, dy = x2 - x1, y2 - y1
        length = math.hypot(dx, dy)
        nx, ny = dy / length, -dx / length  # clockwise with y down, so this points out
        lines.append(((x1 + nx * by, y1 + ny * by), (dx, dy)))
    out = []
    for i in range(count):
        (px, py), (dx, dy) = lines[i - 1]
        (qx, qy), (ex, ey) = lines[i]
        cross = dx * ey - dy * ex
        t = ((qx - px) * ey - (qy - py) * ex) / cross
        out.append((px + dx * t, py + dy * t, max(0.1, corners[i][2] + (by if cross > 0 else -by))))
    return out


def outline(corners, place):
    """Path data with every corner rounded, like CGPath's addArc(tangent1End:tangent2End:radius:)."""
    parts, count = [], len(corners)
    for i, (x, y, r) in enumerate(corners):
        ax, ay, _ = corners[i - 1]
        bx, by, _ = corners[(i + 1) % count]
        ux, uy = ax - x, ay - y
        vx, vy = bx - x, by - y
        ul, vl = math.hypot(ux, uy), math.hypot(vx, vy)
        ux, uy, vx, vy = ux / ul, uy / ul, vx / vl, vy / vl
        half = math.acos(max(-1, min(1, ux * vx + uy * vy))) / 2
        reach = r / math.tan(half)
        sweep = 1 if (-ux) * vy - (-uy) * vx > 0 else 0
        sx, sy = place(x + ux * reach, y + uy * reach)
        ex, ey = place(x + vx * reach, y + vy * reach)
        radius = r * place.scale
        parts.append(f"{'M' if i == 0 else 'L'}{sx:.2f},{sy:.2f}A{radius:.2f},{radius:.2f},0,0,{sweep},{ex:.2f},{ey:.2f}")
    return "".join(parts) + "Z"


class Place:
    """Puts a layer of the artwork into a drawable: the whole arrow is `height` tall, with its middle at x, y."""

    def __init__(self, layer, x, y, height):
        self.size = layer[0]
        self.scale = layer[0] * height / 616
        self.x, self.y = x, y + (layer[1] - 500) * height / 616

    def __call__(self, x, y):
        return self.x + (x - 512) * self.scale, self.y + (y - 500) * self.scale


def srgb(color):
    linear = [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in color]
    m = [(1.2249, -0.2247, 0), (-0.0420, 1.0419, 0), (-0.0197, -0.0786, 1.0979)]
    out = [sum(a * b for a, b in zip(row, linear)) for row in m]
    out = [min(1, max(0, c)) for c in out]
    out = [12.92 * c if c <= 0.0031308 else 1.055 * c ** (1 / 2.4) - 0.055 for c in out]
    return "#FF" + "".join(f"{round(c * 255):02X}" for c in out)


def vector(name, size, body):
    (OUT / f"{name}.xml").write_text(
        '<vector xmlns:android="http://schemas.android.com/apk/res/android" xmlns:aapt="http://schemas.android.com/aapt"\n'
        f'    android:width="{size}dp" android:height="{size}dp" android:viewportWidth="{size}" android:viewportHeight="{size}">\n'
        f"{body}</vector>\n")


def colored(x, y, height, edge=0.28):
    body = ""
    for layer in LAYERS:
        place = Place(layer, x, y, height)
        top, bottom = place(512, 192)[1], place(512, 808)[1]
        body += (
            f'  <path android:pathData="{outline(CORNERS, place)}" android:strokeColor="#{round(edge * 255):02X}FFFFFF"'
            f' android:strokeWidth="{height / 110:.2f}">\n    <aapt:attr name="android:fillColor">\n'
            f'      <gradient android:type="linear" android:startX="{x:g}" android:startY="{top:.2f}" android:endX="{x:g}"'
            f' android:endY="{bottom:.2f}" android:startColor="{srgb(layer[2])}" android:endColor="{srgb(layer[3])}"/>\n'
            f"    </aapt:attr>\n  </path>\n")
    return body


def solid(x, y, height, size):
    """Every other layer in one colour, with a clear gap around each: what drawSolid does on the Mac."""
    body, gap = "", 616 / 17
    for i in (0, 2, 4):
        place, path = Place(LAYERS[i], x, y, height), None
        path = outline(CORNERS, place)
        if i < 4:
            inner = LAYERS[i + 2]
            hole = outline(offset(CORNERS, gap / inner[0]), Place(inner, x, y, height))
            body += (
                f'  <group>\n    <clip-path android:pathData="{path}"/>\n    <path android:fillColor="#FFFFFFFF"'
                f' android:fillType="evenOdd" android:pathData="M0,0H{size}V{size}H0Z{hole}"/>\n  </group>\n')
        else:
            body += f'  <path android:fillColor="#FFFFFFFF" android:pathData="{path}"/>\n'
    return body


TURTLE = {
    # The shell with its rim, then the head and legs.
    "ic_turtle": '  <path android:fillColor="#00000000" android:strokeColor="#FFFFFFFF" android:strokeWidth="1.8" android:strokeLineCap="round" android:strokeLineJoin="round" android:pathData="M3.2,14.6C3.4,9.8 6.6,6.6 10.4,6.6C14.2,6.6 17.2,9.8 17.4,14.6ZM17.2,13.2C17.6,10.9 18.4,9.4 19.9,9.4C21.3,9.4 22.1,10.4 22.1,11.6C22.1,13.4 20.4,14.6 17.4,14.6M5.2,14.8L4.6,17.6H7.4L8.3,14.8M12.6,14.8L13.4,17.6H16.2L15.6,14.8M7.8,10.4L10.4,9.2L13,10.4M10.4,14.4V9.4"/>\n',
    "ic_turtle_fill": '  <path android:fillColor="#FFFFFFFF" android:pathData="M10.4,5.7C6,5.7 2.4,9.4 2.2,14.6C2.2,15.1 2.6,15.6 3.2,15.6H4.1L3.7,17.4C3.6,18 4,18.5 4.6,18.5H7.4C7.8,18.5 8.1,18.2 8.3,17.9L9,15.6H11.9L12.6,17.9C12.7,18.2 13,18.5 13.4,18.5H16.2C16.8,18.5 17.3,18 17.1,17.4L16.7,15.6H17.4C21,15.6 23.1,14 23.1,11.6C23.1,9.8 21.8,8.4 19.9,8.4C18.4,8.4 17.3,9.3 16.8,10.7C15.5,7.6 13.1,5.7 10.4,5.7ZM20.1,10.3C20.6,10.3 20.9,10.7 20.9,11.1C20.9,11.6 20.6,11.9 20.1,11.9C19.7,11.9 19.3,11.6 19.3,11.1C19.3,10.7 19.7,10.3 20.1,10.3Z"/>\n',
}


def logos():
    """The services' own logos, from the Mac app's assets."""
    for folder in sorted((ROOT / "App/Assets.xcassets").glob("Cloud-*.imageset")):
        name = folder.name[len("Cloud-"):-len(".imageset")]
        svg = ET.parse(next(folder.glob("*.svg"))).getroot()
        left, top, width, height = map(float, svg.get("viewBox").split())
        body = ""

        def walk(node, fill, dx, dy):
            nonlocal body
            fill = node.get("fill", fill)
            if move := re.match(r"translate\(([\d.]+), ?([\d.]+)\)", node.get("transform", "")):
                dx, dy = dx + float(move[1]), dy + float(move[2])
            tag, data = node.tag.split("}")[-1], None
            if tag == "path":
                data = node.get("d")
            elif tag == "circle":
                x, y, r = (float(node.get(k)) for k in ("cx", "cy", "r"))
                data = f"M{x - r},{y}A{r},{r},0,1,1,{x + r},{y}A{r},{r},0,1,1,{x - r},{y}Z"
            elif tag == "rect":
                data = f"M0,0H{node.get('width')}V{node.get('height')}H0Z"
            if data and fill and fill != "none":
                # Azure's lower half is a soft grey gradient, which one grey stands in for.
                colour = "#CCCCCC" if fill.startswith("url") else fill
                if len(colour) == 4:
                    colour = "#" + "".join(c * 2 for c in colour[1:])
                body += (f'  <group android:translateX="{dx - left:g}" android:translateY="{dy - top:g}">\n'
                         f'    <path android:fillColor="{colour}" android:fillType="evenOdd" android:pathData="{" ".join(data.split())}"/>\n  </group>\n')
            for child in node:
                walk(child, fill, dx, dy)

        walk(svg, "#000000", 0, 0)
        file = re.sub("([A-Z])", r"_\1", name).lower()
        (OUT / f"cloud_{file}.xml").write_text(
            '<vector xmlns:android="http://schemas.android.com/apk/res/android" android:width="32dp" android:height="32dp"\n'
            f'    android:viewportWidth="{width:g}" android:viewportHeight="{height:g}">\n{body}</vector>\n')


OUT.mkdir(parents=True, exist_ok=True)
# The launcher's safe zone is the middle 66 of 108.
vector("ic_launcher_foreground", 108, colored(54, 54, 56))
vector("ic_launcher_monochrome", 108, solid(54, 54, 52, 108))
vector("ic_arrows", 48, colored(24, 24, 42))
vector("ic_notification", 24, solid(12, 12, 21, 24))
for name, body in TURTLE.items():
    vector(name, 24, body)
logos()


def icon(name):
    """The paths of one of the icons made by icons/ExtractIcons.java, or of the turtle."""
    return re.findall(r'pathData="([^"]+)"', (OUT / f"ic_{name}.xml").read_text())


def shortcut(name, paths):
    """A symbol on a pale disc, the size launchers expect for shortcuts."""
    body = '  <path android:fillColor="#FFE3EDFB" android:pathData="M24,2A22,22,0,1,1,24,46A22,22,0,1,1,24,2Z"/>\n'
    body += '  <group android:translateX="12" android:translateY="12">\n'
    body += "".join(f'    <path android:fillColor="#FF0B61A4" android:pathData="{path}"/>\n' for path in paths)
    vector(name, 48, body + "  </group>\n")


shortcut("shortcut_paste", icon("paste"))
shortcut("shortcut_media", icon("video_library"))
shortcut("shortcut_transfer", icon("swap"))


def line(x, y, wide, color):
    return f'  <path android:fillColor="{color}" android:pathData="M{x},{y}h{wide:g}a4,4,0,0,1,0,8h-{wide:g}a4,4,0,0,1,0,-8Z"/>\n'


# Before Android 15 widgets are chosen by a picture, which can't have the person's transfers in it.
body = '  <path android:fillColor="#FFF3F6FB" android:pathData="M28,0H292A28,28,0,0,1,320,28V132A28,28,0,0,1,292,160H28A28,28,0,0,1,0,132V28A28,28,0,0,1,28,0Z"/>\n'
body += colored(52, 58, 60) + line(28, 112, 50, "#FF8A97A8") + line(28, 130, 34, "#FF8A97A8")
for row, part in enumerate((0.72, 0.41, 0.18)):
    y = 26 + row * 42
    body += line(124, y, 110 - row * 22, "#FF8A97A8") + line(124, y + 16, 164, "#FFD5DEEA") + line(124, y + 16, 164 * part, "#FF0B61A4")
(OUT / "widget_preview.xml").write_text(
    '<vector xmlns:android="http://schemas.android.com/apk/res/android" xmlns:aapt="http://schemas.android.com/aapt" android:width="200dp" android:height="100dp"\n'
    f'    android:viewportWidth="320" android:viewportHeight="160">\n{body}</vector>\n')
vector("slow_widget_preview", 72, '  <path android:fillColor="#FF0B61A4" android:pathData="M22,0H50A22,22,0,0,1,72,22V50A22,22,0,0,1,50,72H22A22,22,0,0,1,0,50V22A22,22,0,0,1,22,0Z"/>\n'
       '  <group android:translateX="18" android:translateY="18" android:scaleX="1.5" android:scaleY="1.5">\n'
       + "".join(f'    <path android:fillColor="#FFFFFFFF" android:pathData="{path}"/>\n' for path in icon("turtle_fill")) + "  </group>\n")
print("Outline for the app:", outline(CORNERS, Place((1, 500), 512, 500, 616)))
