"""Makes the half-size, pre-filtered radar maps used by the tilted (3D) minimap.

    python make_radar_half.py "C:\\...\\moonloader\\resource\\gps_radar"

Reads radar.png and radar_night.png (if present) and writes radar_h.png / radar_night_h.png next to them.
The far side of the tilted map is shown 3-6x smaller than the texture; without a pre-filtered copy it shimmers.
Needs Pillow:  pip install pillow
"""
import os
import sys
from PIL import Image

folder = sys.argv[1] if len(sys.argv) > 1 else "."
made = 0
for name in ("radar.png", "radar_night.png"):
    src = os.path.join(folder, name)
    if not os.path.exists(src):
        continue
    im = Image.open(src).convert("RGBA")
    w, h = im.size
    out = os.path.join(folder, name.replace(".png", "_h.png"))
    im.resize((max(1, w // 2), max(1, h // 2)), Image.LANCZOS).save(out)
    print(f"{name} ({w}x{h}) -> {os.path.basename(out)} ({w // 2}x{h // 2})")
    made += 1
if not made:
    print("no radar.png / radar_night.png found in", os.path.abspath(folder))
    sys.exit(1)
