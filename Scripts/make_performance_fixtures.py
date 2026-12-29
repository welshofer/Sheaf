#!/usr/bin/env python3
"""Generate deterministic, content-free PDF workloads for native viewer profiling."""
import argparse
import hashlib
import json
from pathlib import Path
import random
import zlib


class PDF:
    def __init__(self, path):
        self.file = path.open("xb")
        self.file.write(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
        self.offsets = {}

    def object(self, number, value):
        self.offsets[number] = self.file.tell()
        self.file.write(f"{number} 0 obj\n".encode() + value + b"\nendobj\n")

    def stream(self, number, value, attributes=b""):
        self.object(number, b"<< /Length " + str(len(value)).encode() + b" " + attributes +
                    b" >>\nstream\n" + value + b"\nendstream")

    def finish(self):
        start = self.file.tell()
        count = max(self.offsets) + 1
        assert set(self.offsets) == set(range(1, count))
        self.file.write(f"xref\n0 {count}\n0000000000 65535 f \n".encode())
        for number in range(1, count):
            self.file.write(f"{self.offsets[number]:010d} 00000 n \n".encode())
        self.file.write(f"trailer\n<< /Size {count} /Root 1 0 R >>\nstartxref\n{start}\n%%EOF\n".encode())
        self.file.close()


def make_pdf(path, count, raster):
    pdf = PDF(path)
    stride = 3 if raster else 2
    kids = " ".join(f"{4 + stride * n} 0 R" for n in range(count))
    pdf.object(1, b"<< /Type /Catalog /Pages 2 0 R >>")
    pdf.object(2, f"<< /Type /Pages /Count {count} /Kids [{kids}] >>".encode())
    pdf.object(3, b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
    for n in range(count):
        page = 4 + stride * n
        rotation = (n % 4) * 90 if raster else 0
        resources = f"/XObject << /Scan {page + 2} 0 R >>" if raster else "/Font << /F1 3 0 R >>"
        pdf.object(page, f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Rotate {rotation} /Resources << {resources} >> /Contents {page + 1} 0 R >>".encode())
        if raster:
            # One 3 MiB grayscale raster at a time. A fixed PRNG seed produces
            # distinct, incompressible image regions without any real photographs.
            width, height = 1536, 2048
            pixels = bytearray(random.Random(20260917 + n).randbytes(width * height))
            for y in range(height):
                # White margins and synthetic printed-line bands surround noise panels.
                if y < 100 or y >= height - 100 or (y < 700 and y % 48 > 7):
                    pixels[y * width:(y + 1) * width] = b"\xff" * width
                else:
                    pixels[y * width:y * width + 100] = b"\xff" * 100
                    pixels[(y + 1) * width - 100:(y + 1) * width] = b"\xff" * 100
            pdf.stream(page + 1, b"q 612 0 0 792 0 0 cm /Scan Do Q")
            pdf.stream(page + 2, zlib.compress(pixels),
                       f"/Type /XObject /Subtype /Image /Width {width} /Height {height} /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode".encode())
        else:
            lines = [f"Sheaf synthetic text workload page {n + 1} of {count}"] + [
                f"Line {line:02d}: Leica machine learning benchmark page{n + 1}needle. "
                "Generated test content only." for line in range(1, 48)]
            content = "BT /F1 10 Tf 36 752 Td 14 TL\n" + "\n".join(f"({line}) Tj T*" for line in lines) + "\nET"
            pdf.stream(page + 1, content.encode())
    pdf.finish()
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return {"file": path.name, "sha256": digest.hexdigest(), "bytes": path.stat().st_size,
            "pages": count, "mediaBoxPoints": [612, 792], "rasterOnly": raster,
            "rasterPixels": [1536, 2048] if raster else None,
            "pageRotations": [0, 90, 180, 270] if raster else [0]}


def generate(destination, text_pages=300, scan_pages=120):
    destination.mkdir(parents=True, exist_ok=False)
    fixtures = [make_pdf(destination / "Synthetic text.pdf", text_pages, False),
                make_pdf(destination / "Synthetic scans.pdf", scan_pages, True)]
    manifest = {"format": 1, "generatorSeed": 20260917, "fixtures": fixtures}
    (destination / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    return manifest


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="New directory; existing directories are never overwritten")
    parser.add_argument("--text-pages", type=int, default=300)
    parser.add_argument("--scan-pages", type=int, default=120)
    args = parser.parse_args()
    if not (1 <= args.text_pages <= 1000 and 1 <= args.scan_pages <= 200):
        parser.error("Use 1–1000 text pages and 1–200 scanned pages")
    print(json.dumps(generate(args.destination, args.text_pages, args.scan_pages), indent=2))
