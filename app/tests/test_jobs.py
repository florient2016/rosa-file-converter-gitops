import json
import uuid

import pytest

from jobs import InvalidJob, build_message, parse_message

ID = str(uuid.uuid4())


def test_round_trip():
    body = build_message(ID, f"uploads/{ID}/a.pdf", "pdf", "docx", "a.pdf")
    job = parse_message(body)
    assert job["id"] == ID and job["target"] == "docx"


@pytest.mark.parametrize(
    "body",
    [
        "not json",
        "[]",
        json.dumps({"v": 1, "id": ID, "key_in": f"uploads/{ID}/a.pdf", "source": "pdf", "target": "xlsx",
                    "original_name": "a.pdf"}),  # unsupported conversion
        json.dumps({"v": 1, "id": "123", "key_in": "uploads/123/a.pdf", "source": "pdf", "target": "docx",
                    "original_name": "a.pdf"}),  # id is not a UUID
        json.dumps({"v": 1, "id": ID, "key_in": "converted/x/a.pdf", "source": "pdf", "target": "docx",
                    "original_name": "a.pdf"}),  # reads outside uploads/<id>/
        json.dumps({"v": 2, "id": ID, "key_in": f"uploads/{ID}/a.pdf", "source": "pdf", "target": "docx",
                    "original_name": "a.pdf"}),  # unknown version
    ],
)
def test_invalid_messages_are_rejected(body):
    with pytest.raises(InvalidJob):
        parse_message(body)


def test_build_refuses_bad_job():
    with pytest.raises(InvalidJob):
        build_message(ID, f"uploads/{ID}/a.txt", "txt", "png", "a.txt")
