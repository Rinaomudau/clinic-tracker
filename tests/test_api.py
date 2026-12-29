"""Integration tests. They need the database from docker-compose (or any MySQL
loaded with db/*.sql) and use the same env vars as the app.

    docker compose up -d db
    pytest -q
"""
import os
import threading
from concurrent.futures import ThreadPoolExecutor
from datetime import date, datetime, timedelta

import pymysql
import pytest
from fastapi.testclient import TestClient

from app.auth import MAX_FAILURES, failures
from app.main import DB_CONFIG, app, get_cursor
from app.reminders import send_reminders

RECEPTION = ("reception", "reception-demo")
DOCTOR = ("drmokoena", "doctor-demo")      # doctor_id 1
ADMIN = ("admin", "admin-demo")

client = TestClient(app)
client.auth = ADMIN  # admins may do everything; role tests override per request


@pytest.fixture(autouse=True)
def reset_login_failures():
    failures.clear()


def next_weekday(weekday: int, weeks_ahead: int = 3) -> date:
    """A future date on the given weekday (0=Mon). Far ahead so seed data never collides."""
    today = date.today()
    d = today + timedelta(days=7 * weeks_ahead)
    d += timedelta(days=(weekday - d.weekday()) % 7)
    with get_cursor() as cur:
        cur.execute("SELECT holiday_date FROM public_holidays")
        closed = {r["holiday_date"] for r in cur.fetchall()}
    while d in closed:
        d += timedelta(days=7)
    return d


def slot(weekday, hh, mm=0, weeks_ahead=3):
    return datetime.combine(next_weekday(weekday, weeks_ahead), datetime.min.time()).replace(hour=hh, minute=mm)


def book(patient=1, doctor=1, start=None, minutes=30):
    return client.post("/appointments", json={
        "patient_id": patient, "doctor_id": doctor,
        "start_time": start.isoformat(), "duration_min": minutes, "reason": "test",
    })


def test_health():
    assert client.get("/health").json() == {"ok": 1}


def test_book_then_double_book_is_rejected():
    start = slot(1, 13, weeks_ahead=6)           # a Tuesday 13:00
    first = book(start=start)
    assert first.status_code == 201
    overlap = book(patient=2, start=start + timedelta(minutes=15))
    assert overlap.status_code == 409
    assert "already booked" in overlap.json()["detail"]
    # clean up so the test is repeatable
    client.patch(f"/appointments/{first.json()['appointment_id']}/status", json={"status": "cancelled"})


def test_outside_working_hours_rejected():
    r = book(start=slot(1, 18))
    assert r.status_code == 422


def test_cannot_book_unknown_patient():
    assert book(patient=99999, start=slot(2, 9)).status_code == 422


def test_availability_excludes_booked_slots():
    start = slot(2, 10, weeks_ahead=7)            # Wednesday 10:00
    appt = book(start=start)
    assert appt.status_code == 201
    free = client.get("/doctors/1/availability", params={"day": start.date().isoformat()}).json()
    starts = [s["slot_start"] for s in free]
    assert start.isoformat(sep=" ") not in starts
    assert (start + timedelta(minutes=30)).isoformat(sep=" ") in starts
    client.patch(f"/appointments/{appt.json()['appointment_id']}/status", json={"status": "cancelled"})


def test_status_transitions_are_one_way():
    appt = book(start=slot(3, 11, weeks_ahead=8))
    appt_id = appt.json()["appointment_id"]
    assert client.patch(f"/appointments/{appt_id}/status", json={"status": "cancelled"}).status_code == 200
    assert client.patch(f"/appointments/{appt_id}/status", json={"status": "completed"}).status_code == 409


def test_duplicate_patient_email():
    body = {"first_name": "Test", "last_name": "User", "email": "sipho.nkosi@example.com",
            "date_of_birth": "1990-01-01"}
    assert client.post("/patients", json=body).status_code == 409


def test_reports_return_rows():
    assert client.get("/reports/no-shows").status_code == 200
    assert len(client.get("/reports/revenue").json()) > 0


def admin(sql):
    """Run SQL as root, for setup the API user isn't allowed to do."""
    conn = pymysql.connect(**{**DB_CONFIG, "user": "root",
                              "password": os.getenv("DB_ROOT_PASSWORD", "rootpass")})
    try:
        with conn.cursor() as cur:
            cur.execute(sql)
    finally:
        conn.close()


def cancel(appt_id):
    return client.patch(f"/appointments/{appt_id}/status", json={"status": "cancelled"})


def test_app_user_cannot_insert_appointments_directly():
    with get_cursor() as cur, pytest.raises(pymysql.err.OperationalError, match="command denied"):
        cur.execute("""INSERT INTO appointments (patient_id, doctor_id, start_time, end_time)
                       VALUES (1, 1, '2099-01-05 09:00', '2099-01-05 09:30')""")


def test_patient_cannot_be_with_two_doctors_at_once():
    start = slot(0, 11, weeks_ahead=9)            # Monday: doctors 1 and 2 both work
    first = book(doctor=1, start=start)
    assert first.status_code == 201
    try:
        assert book(doctor=2, start=start).status_code == 409
    finally:
        cancel(first.json()["appointment_id"])


@pytest.mark.parametrize("status", ["completed", "no_show"])
def test_future_appointment_cannot_be_closed(status):
    appt_id = book(start=slot(3, 9, weeks_ahead=10)).json()["appointment_id"]
    try:
        r = client.patch(f"/appointments/{appt_id}/status", json={"status": status})
        assert r.status_code == 422
    finally:
        cancel(appt_id)


def test_inactive_doctor_has_no_availability():
    day = next_weekday(0).isoformat()
    admin("UPDATE doctors SET is_active = 0 WHERE doctor_id = 2")
    try:
        assert client.get("/doctors/2/availability", params={"day": day}).json() == []
    finally:
        admin("UPDATE doctors SET is_active = 1 WHERE doctor_id = 2")


def race_for(start, clients=20):
    """Open the connections first, then call book_appointment() on all at the same instant."""
    gate = threading.Barrier(clients)

    def attempt(i):
        with get_cursor() as cur:
            gate.wait()
            try:
                cur.execute("CALL book_appointment(%s, 1, %s, 30, 'race', @id)", (1 + i % 10, start))
            except pymysql.err.OperationalError as e:
                return e.args[1]
            cur.execute("SELECT @id AS id")
            return cur.fetchone()["id"]

    with ThreadPoolExecutor(clients) as pool:
        return list(pool.map(attempt, range(clients)))


def test_twenty_parallel_bookings_one_wins():
    for week in range(20, 25):                # several rounds: races are a matter of timing
        results = race_for(slot(0, 14, weeks_ahead=week))
        won = [r for r in results if isinstance(r, int)]
        lost = [r for r in results if not isinstance(r, int)]
        for appt_id in won:
            cancel(appt_id)
        assert len(won) == 1, f"{len(won)} bookings got the same slot"
        assert all("already" in msg for msg in lost), lost


def test_payments_deposit_balance_and_no_overpaying():
    appt_id = book(start=slot(0, 15, weeks_ahead=11)).json()["appointment_id"]
    url = f"/appointments/{appt_id}/payments"
    try:
        assert client.post(url, json={"amount": 200, "method": "cash"}).status_code == 201
        info = client.get(url).json()
        assert (info["fee"], info["paid"], info["balance"]) == (550, 200, 350)
        assert client.post(url, json={"amount": 350.01, "method": "card"}).status_code == 422
        assert client.post(url, json={"amount": 350, "method": "card"}).status_code == 201
    finally:
        cancel(appt_id)
    assert client.post(url, json={"amount": 1, "method": "cash"}).status_code == 422


def test_outstanding_balances():
    rows = client.get("/reports/outstanding").json()
    assert rows and all(r["balance"] > 0 for r in rows)


def test_reschedule_follows_the_booking_rules():
    old, new = slot(1, 9, weeks_ahead=13), slot(1, 10, weeks_ahead=13)
    a = book(start=old).json()["appointment_id"]
    b = book(patient=2, start=slot(1, 11, weeks_ahead=13)).json()["appointment_id"]
    move = lambda when: client.patch(f"/appointments/{a}", json={"start_time": when.isoformat()})
    try:
        assert move(slot(1, 11, weeks_ahead=13)).status_code == 409    # taken
        assert move(slot(1, 12, weeks_ahead=13)).status_code == 422    # lunch
        assert move(old + timedelta(minutes=15)).status_code == 200    # may overlap itself
        assert move(new).status_code == 200
        assert book(patient=3, start=old).status_code == 201           # old slot is free
    finally:
        for r in client.get("/appointments", params={"day": old.date().isoformat(), "status": "scheduled"}).json():
            cancel(r["appointment_id"])
    assert move(old).status_code == 409                                # cancelled


def test_lunch_break_is_not_bookable():
    day = next_weekday(1, 14)
    assert book(start=slot(1, 11, 45, weeks_ahead=14)).status_code == 422
    free = client.get("/doctors/1/availability", params={"day": day.isoformat()}).json()
    times = {s["slot_start"][11:16] for s in free}
    assert "11:30" in times and "13:00" in times and "12:00" not in times and "12:30" not in times


def test_public_holiday_is_closed():
    day = next_weekday(2, 15)
    admin(f"INSERT INTO public_holidays VALUES ('{day}', 'Test holiday')")
    try:
        r = book(start=datetime.combine(day, datetime.min.time()).replace(hour=9))
        assert r.status_code == 422 and "holiday" in r.json()["detail"]
        assert client.get("/doctors/1/availability", params={"day": day.isoformat()}).json() == []
    finally:
        admin(f"DELETE FROM public_holidays WHERE holiday_date = '{day}'")


def test_leave_blocks_booking_and_needs_an_empty_diary():
    start = slot(3, 9, weeks_ahead=16)
    day = start.date().isoformat()
    body = {"start_date": day, "end_date": day}
    appt_id = book(start=start).json()["appointment_id"]
    try:
        assert client.post("/doctors/1/leave", json=body).status_code == 422
        cancel(appt_id)
        assert client.post("/doctors/1/leave", json=body).status_code == 201
        assert "leave" in book(start=start).json()["detail"]
        assert client.get("/doctors/1/availability", params={"day": day}).json() == []
    finally:
        admin(f"DELETE FROM doctor_leave WHERE start_date = '{day}'")


def test_login_is_required():
    assert client.get("/patients", auth=("reception", "wrong")).status_code == 401
    assert TestClient(app).get("/appointments").status_code == 401


def test_roles_limit_what_users_can_do():
    assert client.get("/patients", auth=RECEPTION).status_code == 200
    assert client.get("/reports/revenue", auth=RECEPTION).status_code == 403
    assert client.get("/patients", auth=DOCTOR).status_code == 403
    assert client.get("/appointments", auth=DOCTOR, params={"doctor_id": 2}).status_code == 403
    mine = client.get("/appointments", auth=DOCTOR).json()
    assert mine and all(r["doctor_id"] == 1 and "fee" not in r for r in mine)
    other = client.get("/appointments", params={"doctor_id": 2}).json()[0]["appointment_id"]
    r = client.patch(f"/appointments/{other}/status", json={"status": "completed"}, auth=DOCTOR)
    assert r.status_code == 403


def test_refunds_only_for_cancelled_and_never_more_than_held():
    appt_id = book(start=slot(0, 9, weeks_ahead=30)).json()["appointment_id"]
    base = f"/appointments/{appt_id}"
    client.post(f"{base}/payments", json={"amount": 200, "method": "cash"})
    refund = lambda amount: client.post(f"{base}/refunds", json={"amount": amount, "method": "cash"})
    try:
        assert refund(50).status_code == 422
    finally:
        cancel(appt_id)
    assert refund(150).status_code == 201
    assert refund(50.01).status_code == 422
    assert refund(50).status_code == 201
    info = client.get(f"{base}/payments").json()
    assert info["paid"] == 0 and len(info["refunds"]) == 2


def test_audit_log_records_who_did_what():
    start = slot(1, 9, weeks_ahead=31)
    appt_id = client.post("/appointments", auth=RECEPTION, json={
        "patient_id": 1, "doctor_id": 1, "start_time": start.isoformat()}).json()["appointment_id"]
    client.patch(f"/appointments/{appt_id}", json={"start_time": (start + timedelta(hours=1)).isoformat()})
    cancel(appt_id)
    log = client.get(f"/appointments/{appt_id}/history").json()
    assert [(r["action"], r["changed_by"]) for r in log] == [
        ("booked", "reception"), ("rescheduled", "admin"), ("status_changed", "admin")]


def test_waiting_list_is_offered_on_cancel_and_cleared_on_booking():
    start = slot(2, 9, weeks_ahead=32)
    body = {"patient_id": 2, "doctor_id": 1, "wanted_date": start.date().isoformat()}
    appt_id = book(start=start).json()["appointment_id"]
    assert client.post("/waiting-list", json=body).status_code == 201
    assert client.post("/waiting-list", json=body).status_code == 409
    assert [w["patient_id"] for w in cancel(appt_id).json()["waiting"]] == [2]
    rebooked = book(patient=2, start=start).json()["appointment_id"]
    try:
        assert not any(w["wanted_date"] == body["wanted_date"] for w in client.get("/waiting-list").json())
    finally:
        cancel(rebooked)


def test_patient_history():
    data = client.get("/patients/3/history").json()
    assert data["patient"]["last_name"] == "Botha" and data["no_shows"] >= 2
    assert client.get("/patients/99999/history").status_code == 404
    assert client.get("/patients/3/history", auth=DOCTOR).status_code == 403


def test_repeated_wrong_passwords_are_locked_out():
    for _ in range(MAX_FAILURES):
        assert client.get("/me", auth=("reception", "wrong")).status_code == 401
    assert client.get("/me", auth=RECEPTION).status_code == 429
    assert client.get("/me", auth=ADMIN).status_code == 200


def test_reminders_are_sent_once():
    tomorrow = date.today() + timedelta(days=1)
    admin(f"""INSERT INTO appointments (patient_id, doctor_id, start_time, end_time)
              VALUES (1, 1, '{tomorrow} 07:00', '{tomorrow} 07:30')""")
    assert send_reminders() >= 1
    assert send_reminders() == 0
    admin(f"""UPDATE appointments SET status = 'cancelled'
              WHERE start_time = '{tomorrow} 07:00' AND status = 'scheduled'""")
