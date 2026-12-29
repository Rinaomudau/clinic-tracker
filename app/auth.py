"""HTTP Basic logins with three roles. Use HTTPS anywhere but your own machine."""
import hashlib
import hmac
import threading
import time

from fastapi import Depends, HTTPException, Request
from fastapi.security import HTTPBasic, HTTPBasicCredentials

from app.db import get_cursor

basic = HTTPBasic(auto_error=False)
DUMMY_HASH = "00" * 16 + "$" + "00" * 64  # unknown users cost the same time

MAX_FAILURES = 5
LOCKOUT_SECONDS = 300
failures: dict[tuple[str, str], list[float]] = {}
failures_lock = threading.Lock()


def recent_failures(key):
    cutoff = time.monotonic() - LOCKOUT_SECONDS
    with failures_lock:
        failures[key] = [t for t in failures.get(key, []) if t > cutoff]
        return len(failures[key])


def verify(password: str, stored: str) -> bool:
    salt, digest = stored.split("$")
    actual = hashlib.scrypt(password.encode(), salt=bytes.fromhex(salt), n=2**14, r=8, p=1)
    return hmac.compare_digest(actual.hex(), digest)


def current_user(request: Request, creds: HTTPBasicCredentials = Depends(basic)):
    if creds is None:
        raise HTTPException(401, "Please log in")
    key = (request.client.host if request.client else "", creds.username.lower())
    if recent_failures(key) >= MAX_FAILURES:
        raise HTTPException(429, "Too many failed logins. Try again in a few minutes")
    with get_cursor() as cur:
        cur.execute("SELECT username, password_hash, role, doctor_id FROM users WHERE username = %s",
                    (creds.username,))
        user = cur.fetchone()
    ok = verify(creds.password, user["password_hash"] if user else DUMMY_HASH)
    if not user or not ok:
        with failures_lock:
            failures.setdefault(key, []).append(time.monotonic())
        raise HTTPException(401, "Wrong username or password")
    with failures_lock:
        failures.pop(key, None)
    return {k: user[k] for k in ("username", "role", "doctor_id")}


def require(*roles):
    def check(user=Depends(current_user)):
        if user["role"] != "admin" and user["role"] not in roles:
            raise HTTPException(403, "Your role can't do that")
        return user
    return check


def own_doctor_only(user, doctor_id):
    if user["role"] == "doctor" and doctor_id != user["doctor_id"]:
        raise HTTPException(403, "Doctors can only see their own appointments")
