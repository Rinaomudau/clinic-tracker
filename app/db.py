"""Database connection and small helpers shared by the app."""
import os
from contextlib import contextmanager
from datetime import date, datetime

import pymysql
import pymysql.cursors
from fastapi import HTTPException

DB_CONFIG = dict(
    host=os.getenv("DB_HOST", "127.0.0.1"),
    port=int(os.getenv("DB_PORT", "3306")),
    user=os.getenv("DB_USER", "clinic_app"),
    password=os.getenv("DB_PASSWORD", "clinic_pass"),
    database=os.getenv("DB_NAME", "clinic"),
    cursorclass=pymysql.cursors.DictCursor,
    autocommit=True,
)
BUSINESS_RULE_ERROR = 1644


@contextmanager
def get_cursor(actor=None):
    conn = pymysql.connect(**DB_CONFIG)
    try:
        with conn.cursor() as cur:
            if actor:
                cur.execute("SET @app_user = %s", (actor,))
            yield cur
    finally:
        conn.close()


@contextmanager
def business_rules():
    """Turn rules raised by the database into HTTP errors."""
    try:
        yield
    except pymysql.err.OperationalError as e:
        if e.args[0] != BUSINESS_RULE_ERROR:
            raise
        msg = e.args[1]
        if msg == "Appointment not found":
            code = 404
        elif "already" in msg:
            code = 409
        else:
            code = 422
        raise HTTPException(code, msg)


def serialize(row):
    if row is None:
        return None
    out = {}
    for k, v in row.items():
        out[k] = v.isoformat(sep=" ") if isinstance(v, datetime) else (
            v.isoformat() if isinstance(v, date) else float(v) if hasattr(v, "as_tuple") else v
        )
    return out
