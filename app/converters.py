"""Conversion engines used by file-converter.

Three engines, each for what it does best:
  * pdf2docx      PDF  -> Word (.docx), keeps the layout (text, tables, images)
  * PyMuPDF       PDF  -> text or images (one PNG per page, zipped)
  * LibreOffice   office documents (Word, Excel, PowerPoint, OpenDocument...)
                  -> PDF or another office format, run headless
  * Pillow        images -> other image format or PDF

CONVERSIONS says which target formats are offered for each source format.
"""

import os
import shutil
import subprocess
import uuid
import zipfile

LIBREOFFICE_TIMEOUT = int(os.environ.get("LIBREOFFICE_TIMEOUT", "150"))

IMAGES = ["png", "jpg", "jpeg", "webp", "bmp", "gif", "tiff"]
IMAGE_TARGETS = ["png", "jpg", "webp", "pdf"]

CONVERSIONS = {
    "pdf": ["docx", "txt", "png"],
    "docx": ["pdf", "odt", "txt", "html"],
    "doc": ["pdf", "docx", "odt"],
    "odt": ["pdf", "docx"],
    "rtf": ["pdf", "docx"],
    "txt": ["pdf", "docx"],
    "html": ["pdf", "docx"],
    "xlsx": ["pdf", "ods", "csv"],
    "xls": ["pdf", "xlsx", "ods"],
    "ods": ["pdf", "xlsx"],
    "csv": ["xlsx", "pdf"],
    "pptx": ["pdf", "odp"],
    "ppt": ["pdf", "pptx"],
    "odp": ["pdf", "pptx"],
    **{img: [t for t in IMAGE_TARGETS if t != img] for img in IMAGES},
}

# LibreOffice "filter" names: the format name alone is ambiguous for a few targets.
LO_FILTERS = {
    "txt": "txt:Text (encoded):UTF8",
    "csv": "csv:Text - txt - csv (StarCalc):44,34,76",
    "html": "html:XHTML Writer File:UTF8",
}


class ConversionError(Exception):
    pass


def output_name(original_name: str, target: str) -> str:
    base = os.path.splitext(original_name)[0] or "file"
    return f"{base}.zip" if target == "png" and original_name.lower().endswith(".pdf") else f"{base}.{target}"


def convert(src_path: str, source: str, target: str, workdir: str) -> str:
    """Convert src_path (format `source`) into `target` inside workdir. Returns the output path."""
    if target not in CONVERSIONS.get(source, []):
        raise ConversionError(f"conversion {source} -> {target} is not supported")
    out_base = os.path.join(workdir, "out")
    os.makedirs(out_base, exist_ok=True)

    if source == "pdf":
        return _from_pdf(src_path, target, out_base)
    if source in IMAGES:
        return _from_image(src_path, target, out_base)
    return _libreoffice(src_path, target, out_base, workdir)


def _from_pdf(src, target, out_dir):
    import fitz  # PyMuPDF

    if target == "docx":
        from pdf2docx import Converter

        dst = os.path.join(out_dir, "result.docx")
        cv = Converter(src)
        try:
            cv.convert(dst)
        finally:
            cv.close()
        return dst

    with fitz.open(src) as doc:
        if target == "txt":
            dst = os.path.join(out_dir, "result.txt")
            with open(dst, "w", encoding="utf-8") as fh:
                for page in doc:
                    fh.write(page.get_text())
                    fh.write("\n\f\n")
            return dst
        if target == "png":
            dst = os.path.join(out_dir, "result.zip")
            with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED) as zf:
                for i, page in enumerate(doc, start=1):
                    zf.writestr(f"page-{i:03d}.png", page.get_pixmap(dpi=150).tobytes("png"))
            return dst
    raise ConversionError(f"pdf -> {target} is not supported")


def _from_image(src, target, out_dir):
    from PIL import Image

    dst = os.path.join(out_dir, f"result.{target}")
    with Image.open(src) as img:
        if target in ("jpg", "pdf") and img.mode not in ("RGB", "L"):
            img = img.convert("RGB")  # JPEG and PDF have no transparency
        fmt = {"jpg": "JPEG", "png": "PNG", "webp": "WEBP", "pdf": "PDF"}[target]
        img.save(dst, fmt)
    return dst


def _libreoffice(src, target, out_dir, workdir):
    # A private LibreOffice profile per conversion: two conversions running
    # at the same time must not share (and lock) the same profile.
    profile = os.path.join(workdir, f"lo-profile-{uuid.uuid4().hex}")
    cmd = [
        "soffice",
        f"-env:UserInstallation=file://{profile}",
        "--headless",
        "--norestore",
        "--nolockcheck",
        "--convert-to",
        LO_FILTERS.get(target, target),
        "--outdir",
        out_dir,
        src,
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=LIBREOFFICE_TIMEOUT, check=False)
    except subprocess.TimeoutExpired as exc:
        raise ConversionError(f"LibreOffice took more than {LIBREOFFICE_TIMEOUT}s") from exc
    finally:
        shutil.rmtree(profile, ignore_errors=True)

    produced = [f for f in os.listdir(out_dir) if f.lower().endswith("." + target)]
    if proc.returncode != 0 or not produced:
        raise ConversionError(f"LibreOffice failed: {(proc.stderr or proc.stdout).strip()[:500]}")
    return os.path.join(out_dir, produced[0])
