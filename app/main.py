"""Clinic Appointment Tracker API.

Thin FastAPI layer over MySQL. The important rules (no double-booking, working
hours) live in the database (stored procedure + constraints), so any client
gets the same guarantees.
"""
from datetime import date, datetime
from pathlib import Path
from typing import Literal, Optional

import pymysql
from fastapi import Depends, FastAPI, HTTPException, Query
from fastapi.responses import FileResponse
from pydantic import BaseModel, EmailStr, Field, NaiveDatetime

from app.auth import current_user, own_doctor_only, require
from app.db import DB_CONFIG, business_rules, get_cursor, serialize

app = FastAPI(title="Clinic Appointment Tracker", version="3.0.0")

desk = require("receptionist")
anyone = require("receptionist", "doctor")
admin = require()


class PatientIn(BaseModel):
    first_name: str = Field(min_length=1, max_length=60)
    last_name: str = Field(min_length=1, max_length=60)
    email: EmailStr
    phone: Optional[str] = Field(default=None, max_length=25)
    date_of_birth: date


class AppointmentIn(BaseModel):
    patient_id: int
    doctor_id: int
    start_time: NaiveDatetime  # clinic local time, no offset
    duration_min: int = Field(default=30, ge=5, le=240)
    reason: Optional[str] = Field(default=None, max_length=255)


class StatusUpdate(BaseModel):
    status: Literal["completed", "cancelled", "no_show"]


class Reschedule(BaseModel):
    start_time: NaiveDatetime
    duration_min: Optional[int] = Field(default=None, ge=5, le=240)


class PaymentIn(BaseModel):
    amount: float = Field(gt=0, le=999999, multiple_of=0.01)
    method: Literal["cash", "card", "medical_aid", "eft"]


class WaitIn(BaseModel):
    patient_id: int
    doctor_id: int
    wanted_date: date


class LeaveIn(BaseModel):
    start_date: date
    end_date: date


@app.get("/", include_in_schema=False)
def front_end():
    return FileResponse(Path(__file__).parent / "static" / "index.html")


@app.get("/me")
def me(user=Depends(current_user)):
    return user


@app.get("/health")
def health():
    with get_cursor() as cur:
        cur.execute("SELECT 1 AS ok")
        return cur.fetchone()


@app.get("/doctors")
def list_doctors(specialty: Optional[str] = None, user=Depends(anyone)):
    sql = """SELECT d.doctor_id, d.first_name, d.last_name, s.name AS specialty, d.consult_fee
               FROM doctors d JOIN specialties s ON s.specialty_id = d.specialty_id
              WHERE d.is_active = 1"""
    params = []
    if specialty:
        sql += " AND s.name = %s"
        params.append(specialty)
    with get_cursor() as cur:
        cur.execute(sql + " ORDER BY d.last_name", params)
        return [serialize(r) for r in cur.fetchall()]


@app.get("/doctors/{doctor_id}/availability")
def availability(doctor_id: int, day: date, slot_minutes: int = Query(30, ge=10, le=120),
                 user=Depends(anyone)):
    own_doctor_only(user, doctor_id)
    sql = """
    WITH RECURSIVE slots AS (
      SELECT TIMESTAMP(%(day)s, ds.start_time) AS slot_start,
             TIMESTAMP(%(day)s, ds.end_time)   AS day_end
        FROM doctor_schedules ds
        JOIN doctors d ON d.doctor_id = ds.doctor_id AND d.is_active = 1
       WHERE ds.doctor_id = %(doc)s AND ds.weekday = WEEKDAY(%(day)s) + 1
      UNION ALL
      SELECT slot_start + INTERVAL %(m)s MINUTE, day_end FROM slots
       WHERE slot_start + INTERVAL 2 * %(m)s MINUTE <= day_end
    )
    SELECT s.slot_start, s.slot_start + INTERVAL %(m)s MINUTE AS slot_end
      FROM slots s
     WHERE s.slot_start > NOW()
       AND s.slot_start + INTERVAL %(m)s MINUTE <= s.day_end
       AND NOT EXISTS (SELECT 1 FROM public_holidays h WHERE h.holiday_date = %(day)s)
       AND NOT EXISTS (
            SELECT 1 FROM doctor_leave l
             WHERE l.doctor_id = %(doc)s AND %(day)s BETWEEN l.start_date AND l.end_date)
       AND NOT EXISTS (
            SELECT 1 FROM appointments a
             WHERE a.doctor_id = %(doc)s AND a.status = 'scheduled'
               AND a.start_time < s.slot_start + INTERVAL %(m)s MINUTE
               AND a.end_time   > s.slot_start)
     ORDER BY s.slot_start"""
    with get_cursor() as cur:
        cur.execute("SELECT 1 FROM doctors WHERE doctor_id = %s", (doctor_id,))
        if not cur.fetchone():
            raise HTTPException(404, "Doctor not found")
        cur.execute(sql, {"day": day, "doc": doctor_id, "m": slot_minutes})
        return [serialize(r) for r in cur.fetchall()]


@app.get("/patients")
def list_patients(search: Optional[str] = None, limit: int = Query(50, ge=1, le=200),
                  user=Depends(desk)):
    sql = "SELECT patient_id, first_name, last_name, email, phone, date_of_birth FROM patients"
    params = []
    if search:
        sql += " WHERE last_name LIKE %s OR first_name LIKE %s OR email LIKE %s"
        params = [f"{search}%"] * 3
    sql += " ORDER BY last_name, first_name LIMIT %s"
    params.append(limit)
    with get_cursor() as cur:
        cur.execute(sql, params)
        return [serialize(r) for r in cur.fetchall()]


@app.post("/patients", status_code=201)
def create_patient(p: PatientIn, user=Depends(desk)):
    try:
        with get_cursor() as cur:
            cur.execute(
                """INSERT INTO patients (first_name, last_name, email, phone, date_of_birth)
                   VALUES (%s, %s, %s, %s, %s)""",
                (p.first_name, p.last_name, p.email, p.phone, p.date_of_birth),
            )
            return {"patient_id": cur.lastrowid}
    except pymysql.err.IntegrityError:
        raise HTTPException(409, "A patient with that email already exists")


@app.get("/appointments")
def list_appointments(
    doctor_id: Optional[int] = None,
    patient_id: Optional[int] = None,
    day: Optional[date] = None,
    status: Optional[Literal["scheduled", "completed", "cancelled", "no_show"]] = None,
    user=Depends(anyone),
):
    if user["role"] == "doctor":
        if doctor_id:
            own_doctor_only(user, doctor_id)
        doctor_id = user["doctor_id"]
    sql = "SELECT * FROM v_appointment_details WHERE 1=1"
    params = []
    if doctor_id:
        sql += " AND doctor_id = %s"; params.append(doctor_id)
    if patient_id:
        sql += " AND patient_id = %s"; params.append(patient_id)
    if day:
        sql += " AND start_time >= %s AND start_time < %s + INTERVAL 1 DAY"; params += [day, day]
    if status:
        sql += " AND status = %s"; params.append(status)
    with get_cursor() as cur:
        cur.execute(sql + " ORDER BY start_time", params)
        rows = [serialize(r) for r in cur.fetchall()]
    if user["role"] == "doctor":  # money is the front desk's business
        for r in rows:
            del r["fee"], r["paid"]
    return rows


def waiting_for(cur, doctor_id, day):
    cur.execute("""SELECT w.wait_id, w.patient_id, CONCAT(p.first_name, ' ', p.last_name) AS patient_name,
                          p.phone
                     FROM waiting_list w JOIN patients p ON p.patient_id = w.patient_id
                    WHERE w.doctor_id = %s AND w.wanted_date = %s AND w.wanted_date >= CURDATE()
                    ORDER BY w.wait_id""", (doctor_id, day))
    return list(cur.fetchall())


@app.post("/appointments", status_code=201)
def book(a: AppointmentIn, user=Depends(desk)):
    with business_rules(), get_cursor(user["username"]) as cur:
        cur.execute("CALL book_appointment(%s, %s, %s, %s, %s, @new_id)",
                    (a.patient_id, a.doctor_id, a.start_time, a.duration_min, a.reason))
        cur.execute("SELECT @new_id AS appointment_id")
        return cur.fetchone()


@app.patch("/appointments/{appointment_id}")
def reschedule(appointment_id: int, body: Reschedule, user=Depends(desk)):
    with business_rules(), get_cursor(user["username"]) as cur:
        cur.execute("SELECT doctor_id, start_time FROM appointments WHERE appointment_id = %s",
                    (appointment_id,))
        old = cur.fetchone()
        cur.execute("CALL reschedule_appointment(%s, %s, %s)",
                    (appointment_id, body.start_time, body.duration_min))
        freed_a_day = old["start_time"].date() != body.start_time.date()
        waiting = waiting_for(cur, old["doctor_id"], old["start_time"].date()) if freed_a_day else []
    return {"appointment_id": appointment_id, "start_time": body.start_time.isoformat(sep=" "),
            "waiting": waiting}


@app.patch("/appointments/{appointment_id}/status")
def update_status(appointment_id: int, body: StatusUpdate, user=Depends(anyone)):
    with business_rules(), get_cursor(user["username"]) as cur:
        cur.execute("SELECT doctor_id, start_time, status FROM appointments WHERE appointment_id = %s",
                    (appointment_id,))
        row = cur.fetchone()
        if not row:
            raise HTTPException(404, "Appointment not found")
        own_doctor_only(user, row["doctor_id"])
        if user["role"] == "doctor" and body.status == "cancelled":
            raise HTTPException(403, "Cancellations go through reception")
        n = cur.execute(
            "UPDATE appointments SET status = %s WHERE appointment_id = %s AND status = 'scheduled'",
            (body.status, appointment_id),
        )
        if n == 0:
            cur.execute("SELECT status FROM appointments WHERE appointment_id = %s", (appointment_id,))
            raise HTTPException(409, f"Appointment is already {cur.fetchone()['status']}")
        waiting = []
        if body.status == "cancelled" and user["role"] != "doctor":
            waiting = waiting_for(cur, row["doctor_id"], row["start_time"].date())
        return {"appointment_id": appointment_id, "status": body.status, "waiting": waiting}


@app.get("/appointments/{appointment_id}/payments")
def list_payments(appointment_id: int, user=Depends(desk)):
    with get_cursor() as cur:
        cur.execute("SELECT fee, paid FROM v_appointment_details WHERE appointment_id = %s",
                    (appointment_id,))
        row = cur.fetchone()
        if not row:
            raise HTTPException(404, "Appointment not found")
        cur.execute("""SELECT payment_id, amount, method, paid_at FROM payments
                        WHERE appointment_id = %s ORDER BY payment_id""", (appointment_id,))
        payments = [serialize(r) for r in cur.fetchall()]
        cur.execute("""SELECT refund_id, amount, method, refunded_at FROM refunds
                        WHERE appointment_id = %s ORDER BY refund_id""", (appointment_id,))
        refunds = [serialize(r) for r in cur.fetchall()]
    return {"fee": float(row["fee"]), "paid": float(row["paid"]),
            "balance": float(row["fee"] - row["paid"]), "payments": payments, "refunds": refunds}


@app.post("/appointments/{appointment_id}/payments", status_code=201)
def pay(appointment_id: int, p: PaymentIn, user=Depends(desk)):
    with business_rules(), get_cursor() as cur:
        cur.execute("CALL record_payment(%s, %s, %s, @pay_id)",
                    (appointment_id, f"{p.amount:.2f}", p.method))
        cur.execute("SELECT @pay_id AS payment_id")
        return cur.fetchone()


@app.post("/appointments/{appointment_id}/refunds", status_code=201)
def refund(appointment_id: int, p: PaymentIn, user=Depends(desk)):
    with business_rules(), get_cursor() as cur:
        cur.execute("CALL record_refund(%s, %s, %s, @refund_id)",
                    (appointment_id, f"{p.amount:.2f}", p.method))
        cur.execute("SELECT @refund_id AS refund_id")
        return cur.fetchone()


@app.get("/appointments/{appointment_id}/history")
def appointment_history(appointment_id: int, user=Depends(desk)):
    with get_cursor() as cur:
        cur.execute("""SELECT action, old_status, new_status, old_start, new_start, changed_by, changed_at
                         FROM appointment_audit WHERE appointment_id = %s ORDER BY audit_id""",
                    (appointment_id,))
        rows = [serialize(r) for r in cur.fetchall()]
    if not rows:
        raise HTTPException(404, "Appointment not found")
    return rows


@app.get("/patients/{patient_id}/history")
def patient_history(patient_id: int, user=Depends(desk)):
    with get_cursor() as cur:
        cur.execute("""SELECT patient_id, first_name, last_name, email, phone, date_of_birth
                         FROM patients WHERE patient_id = %s""", (patient_id,))
        patient = cur.fetchone()
        if not patient:
            raise HTTPException(404, "Patient not found")
        cur.execute("""SELECT * FROM v_appointment_details
                        WHERE patient_id = %s ORDER BY start_time DESC""", (patient_id,))
        visits = [serialize(r) for r in cur.fetchall()]
    return {
        "patient": serialize(patient),
        "appointments": visits,
        "no_shows": sum(v["status"] == "no_show" for v in visits),
        "total_paid": round(sum(v["paid"] for v in visits), 2),
    }


@app.get("/waiting-list")
def list_waiting(user=Depends(desk)):
    with get_cursor() as cur:
        cur.execute("""SELECT w.wait_id, w.wanted_date, w.patient_id, w.doctor_id,
                              CONCAT(p.first_name, ' ', p.last_name) AS patient_name, p.phone,
                              CONCAT('Dr ', d.first_name, ' ', d.last_name) AS doctor_name
                         FROM waiting_list w
                         JOIN patients p ON p.patient_id = w.patient_id
                         JOIN doctors d ON d.doctor_id = w.doctor_id
                        WHERE w.wanted_date >= CURDATE()
                        ORDER BY w.wanted_date, w.wait_id""")
        return [serialize(r) for r in cur.fetchall()]


@app.post("/waiting-list", status_code=201)
def join_waiting_list(w: WaitIn, user=Depends(desk)):
    if w.wanted_date < date.today():
        raise HTTPException(422, "Choose today or a later date")
    try:
        with get_cursor() as cur:
            cur.execute("""INSERT INTO waiting_list (patient_id, doctor_id, wanted_date)
                           VALUES (%s, %s, %s)""", (w.patient_id, w.doctor_id, w.wanted_date))
            return {"wait_id": cur.lastrowid}
    except pymysql.err.IntegrityError as e:
        if e.args[0] == 1062:
            raise HTTPException(409, "That patient is already on the list for that day")
        raise HTTPException(422, "Unknown patient or doctor")


@app.delete("/waiting-list/{wait_id}", status_code=204)
def leave_waiting_list(wait_id: int, user=Depends(desk)):
    with get_cursor() as cur:
        if not cur.execute("DELETE FROM waiting_list WHERE wait_id = %s", (wait_id,)):
            raise HTTPException(404, "Waiting list entry not found")


@app.get("/doctors/{doctor_id}/leave")
def list_leave(doctor_id: int, user=Depends(anyone)):
    own_doctor_only(user, doctor_id)
    with get_cursor() as cur:
        cur.execute("""SELECT leave_id, start_date, end_date FROM doctor_leave
                        WHERE doctor_id = %s AND end_date >= CURDATE() ORDER BY start_date""",
                    (doctor_id,))
        return [serialize(r) for r in cur.fetchall()]


@app.post("/doctors/{doctor_id}/leave", status_code=201)
def create_leave(doctor_id: int, leave: LeaveIn, user=Depends(admin)):
    with business_rules(), get_cursor() as cur:
        cur.execute("CALL add_leave(%s, %s, %s, @leave_id)",
                    (doctor_id, leave.start_date, leave.end_date))
        cur.execute("SELECT @leave_id AS leave_id")
        return cur.fetchone()


@app.get("/reports/outstanding")
def outstanding_report(user=Depends(desk)):
    with get_cursor() as cur:
        cur.execute("""SELECT appointment_id, start_time, patient_name, doctor_name,
                              fee, paid, fee - paid AS balance
                         FROM v_appointment_details
                        WHERE status = 'completed' AND paid < fee
                        ORDER BY start_time""")
        return [serialize(r) for r in cur.fetchall()]


@app.get("/reports/no-shows")
def no_show_report(user=Depends(admin)):
    sql = """SELECT d.doctor_id, CONCAT(d.first_name,' ',d.last_name) AS doctor,
                    COUNT(*) AS total_past_appts,
                    SUM(a.status = 'no_show') AS no_shows,
                    ROUND(100 * SUM(a.status = 'no_show') / COUNT(*), 1) AS no_show_pct
               FROM appointments a JOIN doctors d ON d.doctor_id = a.doctor_id
              WHERE a.status IN ('completed','no_show')
              GROUP BY d.doctor_id, doctor ORDER BY no_show_pct DESC"""
    with get_cursor() as cur:
        cur.execute(sql)
        return [serialize(r) for r in cur.fetchall()]


@app.get("/reports/revenue")
def revenue_report(user=Depends(admin)):
    sql = """SELECT s.name AS specialty, DATE_FORMAT(p.paid_at,'%%Y-%%m') AS month,
                    SUM(p.amount) AS revenue
               FROM (SELECT appointment_id, amount, paid_at FROM payments
                     UNION ALL
                     SELECT appointment_id, -amount, refunded_at FROM refunds) p
               JOIN appointments a ON a.appointment_id = p.appointment_id
               JOIN doctors d ON d.doctor_id = a.doctor_id
               JOIN specialties s ON s.specialty_id = d.specialty_id
              GROUP BY s.name, month ORDER BY month, revenue DESC"""
    with get_cursor() as cur:
        cur.execute(sql)
        return [serialize(r) for r in cur.fetchall()]
