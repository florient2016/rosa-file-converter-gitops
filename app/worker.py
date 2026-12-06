"""file-converter, conversion worker.

Loop: take one message from SQS, download the original from S3, convert it,
upload the result to S3, update the row in PostgreSQL, delete the message.

Production behaviour:
  * long polling (20 s): no busy loop, few SQS requests;
  * the visibility of the message is extended while a conversion runs, so a
    long conversion is never handed to a second worker;
  * a message is deleted only when the result is safely stored. If the pod
    dies in the middle, SQS gives the message to another worker after the
    visibility timeout. After MAX_RECEIVES attempts SQS moves it to the dead
    letter queue (DLQ) and an alert fires;
  * SIGTERM (scale down, new version, node drain): the worker stops taking
    messages and finishes the current conversion before exiting.
Metrics are served on :9090/metrics, the liveness probe checks a heartbeat file.
"""

import os
import shutil
import signal
import socket
import tempfile
import threading
import time

from prometheus_client import Counter, Gauge, Histogram, start_http_server

import common
from converters import ConversionError, convert, output_name
from jobs import InvalidJob, parse_message

log = common.setup_logging("file-converter-worker")

POD = socket.gethostname()
WORK_DIR = os.environ.get("WORK_DIR", tempfile.gettempdir())
HEARTBEAT_FILE = os.environ.get("HEARTBEAT_FILE", "/tmp/worker-heartbeat")
VISIBILITY_TIMEOUT = int(os.environ.get("VISIBILITY_TIMEOUT", "300"))
MAX_RECEIVES = int(os.environ.get("MAX_RECEIVES", "3"))  # same value as the SQS redrive policy
METRICS_PORT = int(os.environ.get("METRICS_PORT", "9090"))

CONVERSIONS_TOTAL = Counter("converter_conversions_total", "Conversions", ["source", "target", "result"])
CONVERSION_SECONDS = Histogram(
    "converter_conversion_seconds", "Time spent converting", ["source", "target"],
    buckets=(0.5, 1, 2, 5, 10, 20, 40, 80, 160),
)
QUEUE_WAIT_SECONDS = Histogram(
    "converter_queue_wait_seconds", "Time between upload and start of the conversion",
    buckets=(1, 2, 5, 10, 30, 60, 120, 300, 600),
)
BYTES_OUT = Counter("converter_result_bytes_total", "Bytes produced")
IN_PROGRESS = Gauge("converter_conversions_in_progress", "Conversions running now")
MESSAGES = Counter("converter_messages_total", "SQS messages handled", ["outcome"])

stopping = threading.Event()


def _on_sigterm(signum, _frame):
    log.info("signal %s received: finishing the current conversion, then exit", signum)
    stopping.set()


def heartbeat():
    with open(HEARTBEAT_FILE, "w", encoding="utf-8") as fh:
        fh.write(str(time.time()))


class VisibilityExtender(threading.Thread):
    """Pushes the visibility timeout back every third of it while a conversion runs."""

    def __init__(self, sqs, queue_url, receipt):
        super().__init__(daemon=True)
        self.sqs, self.queue_url, self.receipt = sqs, queue_url, receipt
        self.done = threading.Event()

    def run(self):
        while not self.done.wait(VISIBILITY_TIMEOUT / 3):
            try:
                self.sqs.change_message_visibility(QueueUrl=self.queue_url, ReceiptHandle=self.receipt,
                                                   VisibilityTimeout=VISIBILITY_TIMEOUT)
            except Exception as exc:  # noqa: BLE001
                log.warning("cannot extend message visibility: %s", exc)


def set_status(conv_id, status, **fields):
    """Final status: done or failed. finished_at is set by PostgreSQL."""
    cols = ["status = %s", "finished_at = now()"] + [f"{k} = %s" for k in fields]
    with common.db_conn() as conn:
        conn.execute(f"UPDATE conversions SET {', '.join(cols)} WHERE id = %s",
                     (status, *fields.values(), conv_id))


def handle(job: dict, receive_count: int) -> str:
    """Runs one conversion. Returns 'done', 'failed' or 'duplicate' (all final: the message is deleted)."""
    conv_id, source, target = job["id"], job["source"], job["target"]
    bucket = os.environ["S3_BUCKET"]
    s3 = common.client("s3")

    with common.db_conn() as conn:
        row = conn.execute(
            """UPDATE conversions SET status = 'running', pod = %s, started_at = now(), attempts = %s
               WHERE id = %s AND status <> 'done' RETURNING EXTRACT(EPOCH FROM (now() - created_at))""",
            (POD, receive_count, conv_id),
        ).fetchone()
        if row is None:
            # Already converted (a worker died between the RDS update and the SQS delete)
            # or unknown id: the message is handled at most once in practice.
            exists = conn.execute("SELECT status FROM conversions WHERE id = %s", (conv_id,)).fetchone()
            if exists:
                log.info("conversion %s already done, duplicate message ignored", conv_id)
                return "duplicate"
            raise RuntimeError(f"conversion {conv_id} not found in the database")
    QUEUE_WAIT_SECONDS.observe(float(row[0]))

    workdir = tempfile.mkdtemp(prefix=f"{conv_id}-", dir=WORK_DIR)
    IN_PROGRESS.inc()
    t0 = time.time()
    try:
        src_path = os.path.join(workdir, f"input.{source}")
        s3.download_file(bucket, job["key_in"], src_path)
        try:
            out_path = convert(src_path, source, target, workdir)
        except ConversionError as exc:  # the file itself is the problem: retrying is useless
            set_status(conv_id, "failed", error=str(exc)[:500],
                       duration_ms=int((time.time() - t0) * 1000))
            return "failed"
        result_name = output_name(job["original_name"], target)
        key_out = f"converted/{conv_id}/{result_name}"
        s3.upload_file(out_path, bucket, key_out)
        size_out = os.path.getsize(out_path)
        BYTES_OUT.inc(size_out)
        duration = time.time() - t0
        set_status(conv_id, "done", error=None, size_out=size_out, s3_key_out=key_out,
                   result_name=result_name, duration_ms=int(duration * 1000))
        CONVERSION_SECONDS.labels(source, target).observe(duration)
        return "done"
    finally:
        IN_PROGRESS.dec()
        shutil.rmtree(workdir, ignore_errors=True)


def main():
    signal.signal(signal.SIGTERM, _on_sigterm)
    signal.signal(signal.SIGINT, _on_sigterm)
    start_http_server(METRICS_PORT)
    queue_url = os.environ["QUEUE_URL"]
    sqs = common.client("sqs")
    try:
        common.init_schema(log)
    except Exception as exc:  # noqa: BLE001
        log.error("schema init failed (the web front will retry): %s", exc)
    log.info("worker started, queue %s", queue_url)

    while not stopping.is_set():
        heartbeat()
        try:
            resp = sqs.receive_message(QueueUrl=queue_url, MaxNumberOfMessages=1, WaitTimeSeconds=20,
                                       VisibilityTimeout=VISIBILITY_TIMEOUT,
                                       MessageSystemAttributeNames=["ApproximateReceiveCount"])
        except Exception as exc:  # noqa: BLE001
            log.warning("receive failed, retrying in 5 s: %s", exc)
            time.sleep(5)
            continue
        for msg in resp.get("Messages", []):
            receipt = msg["ReceiptHandle"]
            receive_count = int(msg.get("Attributes", {}).get("ApproximateReceiveCount", "1"))
            try:
                job = parse_message(msg["Body"])
            except InvalidJob as exc:
                log.error("invalid message dropped: %s", exc)
                sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=receipt)
                MESSAGES.labels("invalid").inc()
                continue

            extender = VisibilityExtender(sqs, queue_url, receipt)
            extender.start()
            try:
                result = handle(job, receive_count)
            except Exception as exc:  # noqa: BLE001  (S3/RDS outage, killed LibreOffice...)
                # Not deleted: SQS gives the message again after the visibility timeout,
                # and moves it to the DLQ after MAX_RECEIVES attempts.
                log.exception("conversion %s failed (attempt %s/%s)", job["id"], receive_count, MAX_RECEIVES)
                MESSAGES.labels("retry").inc()
                if receive_count >= MAX_RECEIVES:
                    try:
                        set_status(job["id"], "failed", error=f"{type(exc).__name__}: {exc}"[:500])
                    except Exception:  # noqa: BLE001
                        log.warning("could not mark %s as failed", job["id"])
                continue
            finally:
                extender.done.set()

            sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=receipt)
            CONVERSIONS_TOTAL.labels(job["source"], job["target"], result).inc()
            MESSAGES.labels(result).inc()
            log.info("conversion finished", extra={"event": {"event": "converted", "id": job["id"],
                                                              "result": result, "pod": POD}})
    log.info("worker stopped cleanly")


if __name__ == "__main__":
    main()
