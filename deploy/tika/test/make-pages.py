"""make-pages.py DIR --- write the pages check-image.sh has the Tika image read (#1668).

One page of text, drawn as an image with Pillow's own font, in each format: page.png, page.tiff,
page.jpg, scan.pdf (the image alone, so the PDF has no text of its own) and sideways.png. They are
committed, so this runs only to change them:

  docker run --rm -v "$PWD/deploy/tika/test:/d" python:3.13-slim \
    sh -c 'pip install -q pillow==12.0.0 && python /d/make-pages.py /d'
"""
import sys

from PIL import Image, ImageDraw, ImageFont

LINES = [
    "Payouts are sent on the first business day",
    "of each month, to the account on file.",
    "",
    "Refunds take up to ten working days to",
    "arrive. Ask for a receipt with every one.",
    "",
    "The office is closed on public holidays,",
    "and letters are answered the next day.",
]

out = sys.argv[1]
page = Image.new("1", (1100, 620), 1)
draw = ImageDraw.Draw(page)
font = ImageFont.load_default(44)
for i, line in enumerate(LINES):
    draw.text((60, 50 + i * 66), line, font=font, fill=0)
dpi = (150, 150)
page.save(f"{out}/page.png", optimize=True, dpi=dpi)
page.save(f"{out}/page.tiff", compression="group4", dpi=dpi)
page.convert("L").save(f"{out}/page.jpg", quality=40, dpi=dpi)
page.save(f"{out}/scan.pdf", resolution=150)
page.rotate(90, expand=True).save(f"{out}/sideways.png", optimize=True, dpi=dpi)
