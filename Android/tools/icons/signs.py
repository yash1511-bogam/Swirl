#!/usr/bin/env python3
"""Draws the signs of the settings and the setup: fine, round lines over a soft fill, all in one colour that the app gives them.

    python3 Android/tools/icons/signs.py
"""
import math, os

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../app/src/main/res/drawable")


def circle(x, y, r): return f"M{x - r:g},{y:g}a{r:g},{r:g},0,1,0,{2 * r:g},0a{r:g},{r:g},0,1,0,{-2 * r:g},0z"
def box(x, y, w, h, r): return f"M{x + r:g},{y:g}h{w - 2 * r:g}a{r:g},{r:g},0,0,1,{r:g},{r:g}v{h - 2 * r:g}a{r:g},{r:g},0,0,1,{-r:g},{r:g}h{2 * r - w:g}a{r:g},{r:g},0,0,1,{-r:g},{-r:g}v{2 * r - h:g}a{r:g},{r:g},0,0,1,{r:g},{-r:g}z"


def gear(teeth=8, outer=9.1, inner=7.0, top=0.30, foot=0.52):
    """Teeth with sloping sides. The round line around them takes the edges off."""
    step, points = 2 * math.pi / teeth, []
    for index in range(teeth):
        middle = index * step - math.pi / 2
        for turn, radius in ((-foot / 2, inner), (-top / 2, outer), (top / 2, outer), (foot / 2, inner)):
            points.append((12 + radius * math.cos(middle + turn * step / 0.785), 12 + radius * math.sin(middle + turn * step / 0.785)))
    return "M" + "L".join(f"{x:.2f},{y:.2f}" for x, y in points) + "z"


bell = "M12,3.5a5.6,5.6,0,0,0,-5.6,5.6v3.1l-1.6,3.1a1,1,0,0,0,0.9,1.5h12.6a1,1,0,0,0,0.9,-1.5l-1.6,-3.1v-3.1a5.6,5.6,0,0,0,-5.6,-5.6z"
hand = "M9.5,13v-7.7a1.75,1.75,0,0,1,3.5,0v5.4l4.2,0.9a2.2,2.2,0,0,1,1.7,2.4l-0.5,3.8a3.4,3.4,0,0,1,-3.4,2.95h-3.1a3.6,3.6,0,0,1,-2.8,-1.35l-3.5,-4.4a1.5,1.5,0,0,1,2.2,-2z"
shield = "M12,3.3l7,2.6v5.3c0,4.4,-2.9,7.9,-7,9.5c-4.1,-1.6,-7,-5.1,-7,-9.5v-5.3z"
heart = "M12,20l-7.2,-7.1a4.7,4.7,0,0,1,6.65,-6.65l0.55,0.55l0.55,-0.55a4.7,4.7,0,0,1,6.65,6.65z"
page = "M7.25,3.75h6.35a2,2,0,0,1,1.42,0.59l3.64,3.64a2,2,0,0,1,0.59,1.42v8.35a2.5,2.5,0,0,1,-2.5,2.5h-9.5a2.5,2.5,0,0,1,-2.5,-2.5v-11.5a2.5,2.5,0,0,1,2.5,-2.5z"
lock = box(4.75, 10.6, 14.5, 9.8, 2.9)
folder = "M3.75,8a2.5,2.5,0,0,1,2.5,-2.5h3.2a2.5,2.5,0,0,1,1.9,0.87l0.97,1.13h5.43a2.5,2.5,0,0,1,2.5,2.5v6.5a2.5,2.5,0,0,1,-2.5,2.5h-11.5a2.5,2.5,0,0,1,-2.5,-2.5z"
tiles = [box(4, 4, 6.75, 6.75, 2.1), box(13.25, 4, 6.75, 6.75, 2.1), box(4, 13.25, 6.75, 6.75, 2.1), box(13.25, 13.25, 6.75, 6.75, 2.1)]

# name: (soft fill, lines, full)
signs = {
    "general": (gear(), gear() + circle(12, 12, 2.9), ""),
    "appearance": ("", circle(12, 12, 8.4), "M12,3.6a8.4,8.4,0,0,1,0,16.8z"),
    "touch": (hand, hand + "M6.6,8.6a5.1,5.1,0,1,1,9.4,-1", ""),
    "haptics": (box(8, 4.25, 8, 15.5, 2.4), box(8, 4.25, 8, 15.5, 2.4) + "M4.9,8.75v6.5M19.1,8.75v6.5M2.1,10.75v2.5M21.9,10.75v2.5", ""),
    "notifications": (bell, bell + "M9.7,19.7a2.5,2.5,0,0,0,4.6,0", ""),
    "widgets": (tiles[0] + tiles[2] + tiles[3], "".join(tiles[index] for index in (0, 2, 3)), tiles[1]),
    "downloads": ("M4.25,15.5h15.5v2.25a2.5,2.5,0,0,1,-2.5,2.5h-10.5a2.5,2.5,0,0,1,-2.5,-2.5z",
                  "M12,3.75v10.9M7.7,10.5l4.3,4.3l4.3,-4.3M4.25,15.75v2a2.5,2.5,0,0,0,2.5,2.5h10.5a2.5,2.5,0,0,0,2.5,-2.5v-2", ""),
    "queue": (box(3.75, 3.9, 16.5, 5.6, 2.2), box(3.75, 3.9, 16.5, 5.6, 2.2) + "M9.25,14.25h10.5M9.25,19.25h10.5", circle(5.3, 14.25, 1.25) + circle(5.3, 19.25, 1.25)),
    "bandwidth": ("M5.6,18.1a8.75,8.75,0,1,1,12.8,0z", "M5.6,18.1a8.75,8.75,0,1,1,12.8,0M12.9,11.2l3.1,-3.6", circle(12, 12.3, 1.7)),
    "battery": (box(2.9, 7.4, 16, 9.2, 2.8), box(2.9, 7.4, 16, 9.2, 2.8) + "M21.4,10.7v2.6", box(5.3, 9.8, 7.4, 4.4, 1.2)),
    "connection": (circle(12, 12, 8.4), circle(12, 12, 8.4) + "M3.6,12h16.8M12,3.6c2.5,2.4,3.6,5.3,3.6,8.4s-1.1,6,-3.6,8.4c-2.5,-2.4,-3.6,-5.3,-3.6,-8.4s1.1,-6,3.6,-8.4z", ""),
    "privacy": (shield, shield + "M8.9,11.9l2.2,2.2l4.1,-4.3", ""),
    "advanced": (circle(15.2, 7.5, 2.4) + circle(8.8, 16.5, 2.4), "M4,7.5h8.8M17.6,7.5h2.4M4,16.5h2.4M11.2,16.5h8.8" + circle(15.2, 7.5, 2.4) + circle(8.8, 16.5, 2.4), ""),
    "help": (circle(12, 12, 8.4), circle(12, 12, 8.4) + "M9.4,9.5a2.65,2.65,0,0,1,5.2,0.75c0,1.75,-2.6,2.1,-2.6,3.65", circle(12, 16.75, 1.05)),
    "source": (heart, heart, ""),
    "terms": (page, page + "M14,3.75v3.6a1.6,1.6,0,0,0,1.6,1.6h3.6M8.6,12.6h6.8M8.6,16.1h4.6", ""),
    "policy": (lock, lock + "M8.1,10.6v-2.9a3.9,3.9,0,0,1,7.8,0v2.9", circle(12, 15.5, 1.35)),
    "folder": (folder, folder, ""),
    "network": ("", "M3.6,9.7a12.1,12.1,0,0,1,16.8,0M6.7,13.1a7.7,7.7,0,0,1,10.6,0M9.7,16.4a3.4,3.4,0,0,1,4.6,0", circle(12, 19.2, 1.2)),
    "drive": (box(3.6, 6, 16.8, 12, 3.2), box(3.6, 6, 16.8, 12, 3.2) + "M3.8,13.2h16.4", circle(16.6, 15.6, 1.05)),
}

for name, (soft, lines, full) in signs.items():
    parts = []
    if soft: parts.append(f'  <path android:fillColor="#FFFFFFFF" android:fillAlpha="0.2" android:pathData="{soft}"/>')
    if full: parts.append(f'  <path android:fillColor="#FFFFFFFF" android:pathData="{full}"/>')
    parts.append(f'  <path android:strokeColor="#FFFFFFFF" android:strokeWidth="1.6" android:strokeLineCap="round" android:strokeLineJoin="round" android:pathData="{lines}"/>')
    with open(os.path.join(out, f"ic_sign_{name}.xml"), "w") as file:
        file.write('<vector xmlns:android="http://schemas.android.com/apk/res/android" android:width="24dp" android:height="24dp"\n'
                   '    android:viewportWidth="24" android:viewportHeight="24">\n' + "\n".join(parts) + "\n</vector>\n")
print(len(signs), "signs")
