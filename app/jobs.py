"""The message exchanged between the web front and the workers through SQS.

Pure Python (no AWS call) so it is covered by the unit tests of the CI pipeline.
"""

import json
import uuid

from converters import CONVERSIONS

VERSION = 1


class InvalidJob(ValueError):
    pass


def build_message(conv_id: str, key_in: str, source: str, target: str, original_name: str) -> str:
    job = {"v": VERSION, "id": conv_id, "key_in": key_in, "source": source, "target": target,
           "original_name": original_name}
    validate(job)
    return json.dumps(job, separators=(",", ":"))


def parse_message(body: str) -> dict:
    try:
        job = json.loads(body)
    except (TypeError, json.JSONDecodeError) as exc:
        raise InvalidJob(f"not JSON: {exc}") from exc
    if not isinstance(job, dict):
        raise InvalidJob("message is not an object")
    validate(job)
    return job


def validate(job: dict) -> None:
    for field in ("id", "key_in", "source", "target", "original_name"):
        if not isinstance(job.get(field), str) or not job[field]:
            raise InvalidJob(f"field '{field}' missing or empty")
    if job.get("v") != VERSION:
        raise InvalidJob(f"unsupported message version {job.get('v')!r}")
    try:
        uuid.UUID(job["id"])
    except ValueError as exc:
        raise InvalidJob("id is not a UUID") from exc
    if not job["key_in"].startswith(f"uploads/{job['id']}/"):
        raise InvalidJob("key_in must be under uploads/<id>/")
    if job["target"] not in CONVERSIONS.get(job["source"], []):
        raise InvalidJob(f"conversion {job['source']} -> {job['target']} not supported")
