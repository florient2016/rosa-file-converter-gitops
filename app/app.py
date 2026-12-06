"""file-converter, web front (asynchronous version).

The front never converts anything itself any more. For each upload it:
  1. stores the original file in S3 (uploads/<id>/<name>),
  2. writes a row "queued" in PostgreSQL (RDS),
  3. puts a message in the SQS queue,
  4. answers 202 right away with the URL where the browser follows the status.
The workers (worker.py) do the conversion. The front can therefore run with
several replicas behind the router and survive the loss of a pod or a zone.
"""

import os
import socket
import threading
import time
import uuid

from flask import Flask, Response, jsonify, render_template, request
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from werkzeug.exceptions import RequestEntityTooLarge
from werkzeug.utils import secure_filename

import common
from converters import CONVERSIONS
from jobs import build_message

log = common.setup_logging("file-converter-web")

MAX_UPLOAD_MB = int(os.environ.get("MAX_UPLOAD_MB", "25"))
QUEUE_METRICS_PERIOD = int(os.environ.get("QUEUE_METRICS_PERIOD", "15"))
POD = socket.gethostname()

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = MAX_UPLOAD_MB * 1024 * 1024

REQUESTS = Counter("converter_requests_total", "HTTP requests", ["endpoint", "method", "status"])
LATENCY = Histogram("converter_request_seconds", "Request latency", ["endpoint"])
ENQUEUED = Counter("converter_enqueued_total", "Conversions put in the queue", ["source", "target"])
BYTES_IN = Counter("converter_upload_bytes_total", "Bytes received from users")
DEPENDENCY_UP = Gauge("converter_dependency_up", "1 if the dependency answered the last check", ["dependency"])
QUEUE = Gauge("converter_queue_messages", "Messages in SQS (approximate)", ["queue", "state"])

COLUMNS = ("id, original_name, source_format, target_format, status, error, size_in, size_out, "
           "duration_ms, result_name, created_at, attempts")


def observe(endpoint, method, status, started):
    REQUESTS.labels(endpoint, method, str(status)).inc()
    LATENCY.labels(endpoint).observe(time.time() - started)


def row_to_dict(r):
    return {
        "id": str(r[0]), "original_name": r[1], "source_format": r[2], "target_format": r[3],
        "status": r[4], "error": r[5], "size_in": r[6], "size_out": r[7], "duration_ms": r[8],
        "result_name": r[9], "created_at": r[10].isoformat(), "attempts": r[11],
        "status_url": f"/conversions/{r[0]}",
        "download_url": f"/conversions/{r[0]}/download" if r[4] == "done" else None,
    }


# ---------------------------------------------------------------- background checks
def _queue_poller():
    """Publishes the SQS depth and the state of the dependencies as Prometheus gauges.

    KEDA reads the queue gauge (through the OpenShift Thanos querier) to decide how
    many workers to run; the alerts watch the dead letter queue and the dependencies.
    """
    sqs = common.client("sqs")
    queues = {"main": os.environ["QUEUE_URL"], "dlq": os.environ.get("DLQ_URL", "")}
    while True:
        for name, url in queues.items():
            if not url:
                continue
            try:
                attrs = sqs.get_queue_attributes(
                    QueueUrl=url,
                    AttributeNames=["ApproximateNumberOfMessages", "ApproximateNumberOfMessagesNotVisible"],
                )["Attributes"]
                QUEUE.labels(name, "visible").set(int(attrs["ApproximateNumberOfMessages"]))
                QUEUE.labels(name, "inflight").set(int(attrs["ApproximateNumberOfMessagesNotVisible"]))
            except Exception as exc:  # noqa: BLE001
                log.warning("cannot read queue %s: %s", name, exc)
        check_dependencies()
        time.sleep(QUEUE_METRICS_PERIOD)


# ---------------------------------------------------------------- routes
@app.errorhandler(RequestEntityTooLarge)
def too_large(_exc):
    observe("/convert", "POST", 413, time.time())
    return jsonify(error=f"file too large (max {MAX_UPLOAD_MB} MB)"), 413


@app.get("/")
def index():
    return render_template("index.html", conversions=CONVERSIONS, max_mb=MAX_UPLOAD_MB, pod=POD,
                           env=common.APP_ENV, version=os.environ.get("APP_VERSION", "dev"))


@app.get("/api/formats")
def formats():
    return jsonify(CONVERSIONS)


@app.get("/healthz")
def healthz():
    """Liveness: the process answers. No dependency here, or a DB outage would restart every pod."""
    return jsonify(status="ok")


@app.get("/readyz")
def readyz():
    """Readiness: only the pod itself. RDS, S3 and SQS are shared by every pod: if the
    probe checked them, a database failover would take ALL pods out of the router at
    once. Their state is published as metrics (converter_dependency_up) and alerts."""
    return jsonify(status="ready")


def check_dependencies() -> dict:
    checks = {}
    try:
        common.init_schema(log)
        with common.db_conn() as conn:
            conn.execute("SELECT 1")
        checks["postgres"] = True
    except Exception as exc:  # noqa: BLE001
        log.warning("postgres check failed: %s", exc)
        checks["postgres"] = False
    try:
        common.client("s3").head_bucket(Bucket=os.environ["S3_BUCKET"])
        checks["s3"] = True
    except Exception as exc:  # noqa: BLE001
        log.warning("s3 check failed: %s", exc)
        checks["s3"] = False
    try:
        common.client("sqs").get_queue_attributes(QueueUrl=os.environ["QUEUE_URL"], AttributeNames=["QueueArn"])
        checks["sqs"] = True
    except Exception as exc:  # noqa: BLE001
        log.warning("sqs check failed: %s", exc)
        checks["sqs"] = False
    for name, ok in checks.items():
        DEPENDENCY_UP.labels(name).set(1 if ok else 0)
    return checks


@app.get("/status")
def status():
    """State of every dependency, for humans and for scripts/50-verify.sh."""
    checks = check_dependencies()
    return jsonify(env=common.APP_ENV, pod=POD, version=os.environ.get("APP_VERSION", "dev"),
                   dependencies=checks), (200 if all(checks.values()) else 503)


@app.post("/convert")
def convert_file():
    """multipart/form-data: file=<the file>, target=<format, e.g. docx>. Answers 202 + status URL."""
    started = time.time()
    upload = request.files.get("file")
    target = (request.form.get("target") or "").lower().strip()
    if not upload or not upload.filename:
        observe("/convert", "POST", 400, started)
        return jsonify(error="no file sent (form field 'file')"), 400

    source = upload.filename.rsplit(".", 1)[-1].lower() if "." in upload.filename else ""
    original_name = secure_filename(upload.filename)
    if not original_name.lower().endswith("." + source):  # e.g. a name made only of non latin letters
        original_name = f"file.{source}"
    if source not in CONVERSIONS:
        observe("/convert", "POST", 400, started)
        return jsonify(error=f"format '.{source}' not supported", supported=sorted(CONVERSIONS)), 400
    if target not in CONVERSIONS[source]:
        observe("/convert", "POST", 400, started)
        return jsonify(error=f"cannot convert {source} to '{target}'", targets=CONVERSIONS[source]), 400

    conv_id = str(uuid.uuid4())
    key_in = f"uploads/{conv_id}/{original_name}"

    # 1. S3: streamed straight from the request, nothing written on the pod disk.
    s3 = common.client("s3")
    s3.upload_fileobj(upload.stream, os.environ["S3_BUCKET"], key_in,
                      ExtraArgs={"ContentType": upload.mimetype or "application/octet-stream"})
    size_in = s3.head_object(Bucket=os.environ["S3_BUCKET"], Key=key_in)["ContentLength"]
    BYTES_IN.inc(size_in)

    # 2. RDS: the row exists before the message, so a fast worker always finds it.
    common.init_schema(log)
    with common.db_conn() as conn:
        row = conn.execute(
            f"""INSERT INTO conversions (id, original_name, source_format, target_format, status,
                       size_in, s3_key_in, web_pod)
                VALUES (%s, %s, %s, %s, 'queued', %s, %s, %s) RETURNING {COLUMNS}""",
            (conv_id, original_name, source, target, size_in, key_in, POD),
        ).fetchone()

    # 3. SQS
    common.client("sqs").send_message(
        QueueUrl=os.environ["QUEUE_URL"],
        MessageBody=build_message(conv_id, key_in, source, target, original_name),
    )
    ENQUEUED.labels(source, target).inc()
    log.info("conversion queued", extra={"event": {"event": "queued", "id": conv_id, "from": source,
                                                    "to": target, "size": size_in, "pod": POD}})
    observe("/convert", "POST", 202, started)
    return jsonify(row_to_dict(row)), 202, {"Location": f"/conversions/{conv_id}"}


@app.get("/conversions")
def list_conversions():
    started = time.time()
    with common.db_conn() as conn:
        rows = conn.execute(f"SELECT {COLUMNS} FROM conversions ORDER BY created_at DESC LIMIT 50").fetchall()
    observe("/conversions", "GET", 200, started)
    return jsonify([row_to_dict(r) for r in rows])


@app.get("/conversions/<uuid:conv_id>")
def get_conversion(conv_id):
    started = time.time()
    with common.db_conn() as conn:
        row = conn.execute(f"SELECT {COLUMNS} FROM conversions WHERE id = %s", (str(conv_id),)).fetchone()
    if not row:
        observe("/conversions/id", "GET", 404, started)
        return jsonify(error="conversion not found"), 404
    observe("/conversions/id", "GET", 200, started)
    return jsonify(row_to_dict(row))


@app.get("/conversions/<uuid:conv_id>/download")
def download(conv_id):
    started = time.time()
    with common.db_conn() as conn:
        row = conn.execute(
            "SELECT s3_key_out, result_name FROM conversions WHERE id = %s AND status = 'done'", (str(conv_id),)
        ).fetchone()
    if not row:
        observe("/download", "GET", 404, started)
        return jsonify(error="conversion not found or not finished"), 404
    obj = common.client("s3").get_object(Bucket=os.environ["S3_BUCKET"], Key=row[0])
    observe("/download", "GET", 200, started)
    return Response(
        obj["Body"].iter_chunks(chunk_size=256 * 1024),
        mimetype=obj.get("ContentType") or "application/octet-stream",
        headers={"Content-Disposition": f'attachment; filename="{row[1]}"',
                 "Content-Length": str(obj["ContentLength"])},
    )


@app.get("/metrics")
def metrics():
    return generate_latest(), 200, {"Content-Type": CONTENT_TYPE_LATEST}


try:
    common.init_schema(log)
except Exception as exc:  # noqa: BLE001
    log.error("schema init failed, will retry in the background and on the next upload: %s", exc)

threading.Thread(target=_queue_poller, name="background-checks", daemon=True).start()
