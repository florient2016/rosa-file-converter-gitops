"""Code shared by the web front (app.py) and the conversion worker (worker.py).

Everything is read from the environment at call time, so the pure modules
(converters.py, jobs.py) can be imported and unit tested without AWS.
  * PostgreSQL on Amazon RDS   conversion history (password from Secrets Manager, through STS)
  * Amazon S3                  original file (uploads/) and result (converted/)
  * Amazon SQS                 the queue of conversions waiting for a worker
"""

import json
import logging
import os
import sys
import time
from functools import lru_cache

import boto3
import psycopg

APP_ENV = os.environ.get("APP_ENV", "dev")  # dev | uat | prod, shown in logs and on the page


class JsonFormatter(logging.Formatter):
    """One JSON object per line: easy to search in the OpenShift console or CloudWatch."""

    def format(self, record):
        payload = {
            "ts": self.formatTime(record, "%Y-%m-%dT%H:%M:%S%z"),
            "level": record.levelname,
            "logger": record.name,
            "env": APP_ENV,
            "msg": record.getMessage(),
        }
        extra = getattr(record, "event", None)
        if extra:
            payload.update(extra)
        if record.exc_info:
            payload["exc"] = self.formatException(record.exc_info)
        return json.dumps(payload, ensure_ascii=False)


def setup_logging(name: str) -> logging.Logger:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    logging.basicConfig(level=logging.INFO, handlers=[handler], force=True)
    return logging.getLogger(name)


def env(name: str, default: str | None = None) -> str:
    value = os.environ.get(name, default)
    if value is None:
        raise RuntimeError(f"environment variable {name} is required")
    return value


@lru_cache(maxsize=1)
def aws_region() -> str:
    return env("AWS_REGION")


@lru_cache(maxsize=None)
def client(service: str):
    return boto3.client(service, region_name=aws_region())


@lru_cache(maxsize=1)
def _secret(_ttl_bucket: int) -> dict:
    """RDS managed secret, cached 5 minutes so a password rotation is picked up."""
    sm = client("secretsmanager")
    return json.loads(sm.get_secret_value(SecretId=env("DB_SECRET_ARN"))["SecretString"])


def db_conn():
    creds = _secret(int(time.time() // 300))
    return psycopg.connect(
        host=env("DB_HOST"),
        port=int(env("DB_PORT", "5432")),
        dbname=env("DB_NAME"),
        user=creds["username"],
        password=creds["password"],
        sslmode=env("DB_SSLMODE", "require"),
        connect_timeout=5,
    )


_schema_ready = False

SCHEMA = [
    """CREATE TABLE IF NOT EXISTS conversions (
           id UUID PRIMARY KEY,
           original_name TEXT NOT NULL,
           source_format TEXT NOT NULL,
           target_format TEXT NOT NULL,
           status TEXT NOT NULL,                -- queued | running | done | failed
           error TEXT,
           size_in BIGINT NOT NULL,
           size_out BIGINT,
           duration_ms INTEGER,
           s3_key_in TEXT NOT NULL,
           s3_key_out TEXT,
           result_name TEXT,
           pod TEXT,
           created_at TIMESTAMPTZ NOT NULL DEFAULT now())""",
    # Columns added by the asynchronous version (harmless on a new database).
    "ALTER TABLE conversions ADD COLUMN IF NOT EXISTS attempts INTEGER NOT NULL DEFAULT 0",
    "ALTER TABLE conversions ADD COLUMN IF NOT EXISTS started_at TIMESTAMPTZ",
    "ALTER TABLE conversions ADD COLUMN IF NOT EXISTS finished_at TIMESTAMPTZ",
    "ALTER TABLE conversions ADD COLUMN IF NOT EXISTS web_pod TEXT",
    "CREATE INDEX IF NOT EXISTS conversions_created_at_idx ON conversions (created_at DESC)",
]


def init_schema(log: logging.Logger):
    """Idempotent: called at start and again before use if the first try failed."""
    global _schema_ready  # noqa: PLW0603
    if _schema_ready:
        return
    with db_conn() as conn:
        for statement in SCHEMA:
            conn.execute(statement)
    _schema_ready = True
    log.info("schema ready")
