"""Unit tests run by the CI pipeline before the image is built."""

import pytest
from PIL import Image

from converters import CONVERSIONS, IMAGES, ConversionError, convert, output_name


def test_every_target_is_different_from_its_source():
    for source, targets in CONVERSIONS.items():
        assert source not in targets, source


def test_every_source_has_at_least_one_target():
    assert all(CONVERSIONS[s] for s in CONVERSIONS)


def test_images_can_become_pdf():
    for img in IMAGES:
        assert "pdf" in CONVERSIONS[img]


@pytest.mark.parametrize(
    ("name", "target", "expected"),
    [
        ("rapport.pdf", "docx", "rapport.docx"),
        ("rapport.pdf", "png", "rapport.zip"),  # one PNG per page, zipped
        ("photo.jpg", "png", "photo.png"),
    ],
)
def test_output_name(name, target, expected):
    assert output_name(name, target) == expected


def test_unsupported_conversion_is_refused(tmp_path):
    with pytest.raises(ConversionError):
        convert(str(tmp_path / "x.png"), "png", "docx", str(tmp_path))


def test_png_to_jpg_with_transparency(tmp_path):
    src = tmp_path / "in.png"
    Image.new("RGBA", (20, 10), (255, 0, 0, 128)).save(src)
    out = convert(str(src), "png", "jpg", str(tmp_path))
    with Image.open(out) as img:
        assert img.format == "JPEG"
        assert img.size == (20, 10)


def test_png_to_pdf(tmp_path):
    src = tmp_path / "in.png"
    Image.new("RGB", (20, 10), "white").save(src)
    out = convert(str(src), "png", "pdf", str(tmp_path))
    with open(out, "rb") as fh:
        assert fh.read(5) == b"%PDF-"
