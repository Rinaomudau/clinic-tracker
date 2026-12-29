# Clinic Appointment Tracker

A MySQL-backed appointment system for a small clinic, with a REST API and a reception screen on top. The focus is on **database design and SQL**: the rules that matter (no double-booking, working hours) are enforced inside the database, so every client gets the same guarantees.

**Stack:** MySQL 8 · Python / FastAPI · PyMySQL · plain HTML/JS · Docker Compose · pytest · GitHub Actions

![Reception screen](docs/screenshot.png)

## Features

- Book, move, cancel and complete appointments
- Register patients and view their visit history
- Deposits, balances and refunds
- Waiting list, offered to reception when a slot frees up
- Audit log of who booked, moved or changed each appointment
- Outstanding balance, no-show and net revenue reports
- Day-before reminders, written to the service log (no real email is sent)
- Role-based logins with lockout after repeated wrong passwords

## Run it

```bash
docker compose up --build
```

- Reception screen: http://localhost:8000
- API docs (Swagger UI): http://localhost:8000/docs (use **Authorize** to log in)
- Demo logins:

  | Username | Password | Role |
  |---|---|---|
  | `reception` | `reception-demo` | Patients, bookings, payments |
  | `drmokoena` | `doctor-demo` | Own appointments; mark completed or no-show |
  | `admin` | `admin-demo` | Everything, including leave and reports |

  These are for the demo only. Before deploying, replace them and the database passwords, and serve over HTTPS.
- Reminders: `docker compose logs reminders`
- MySQL is on `localhost:3306` (db `clinic`, user `clinic_app`, password `clinic_pass`)
- The `db/*.sql` scripts run automatically on first start, in order: schema, procedures and triggers, seed data, grants. If you ran an earlier version, reset first (below) so they run again. Reporting queries live in `queries/reports.sql` for you to run by hand (`docker compose exec db mysql -uroot -prootpass clinic`).
- Reset to a clean state: `docker compose down -v && docker compose up --build`

Run the tests (with the DB up):

```bash
pip install -r requirements.txt
pytest -q
```

## Data model

```mermaid
erDiagram
    specialties ||--o{ doctors : "has"
    doctors ||--o{ doctor_schedules : "works"
    doctors ||--o{ appointments : "sees"
    patients ||--o{ appointments : "books"
    appointments ||--o{ payments : "paid by"
    doctors ||--o{ doctor_leave : "takes"
    doctors |o--o{ users : "logs in as"
    appointments ||--o{ refunds : "refunded by"
    appointments ||--o{ appointment_audit : "logged in"
    appointments ||--o{ reminders : "reminded by"
    patients ||--o{ waiting_list : "waits on"
    doctors ||--o{ waiting_list : "wanted on"

    specialties { int specialty_id PK
                  varchar name UK }
    doctors { int doctor_id PK
              int specialty_id FK
              varchar email UK
              decimal consult_fee
              bool is_active }
    doctor_schedules { int schedule_id PK
                       int doctor_id FK
                       tinyint weekday
                       time start_time
                       time end_time }
    patients { int patient_id PK
               varchar email UK
               date date_of_birth }
    appointments { int appointment_id PK
                   int patient_id FK
                   int doctor_id FK
                   datetime start_time
                   datetime end_time
                   enum status }
    payments { int payment_id PK
               int appointment_id FK
               decimal amount
               enum method }
```

## Design decisions

- **Normalized to 3NF.** Specialties live in their own table; working hours are separate from doctors; payments are separate from appointments (deposit and balance). The fee is copied onto the appointment, so a later price change doesn't rewrite history.
- **Constraints do the policing:** `NOT NULL`, `UNIQUE` emails, foreign keys, and `CHECK` constraints (`end_time > start_time`, `amount > 0`, `weekday BETWEEN 1 AND 7`).
- **Composite index** `(doctor_id, start_time, end_time)` serves both the overlap check and "this doctor's day" queries. `EXPLAIN` in `queries/reports.sql` confirms it's used.
- **Double-booking is prevented in `book_appointment()`** (`db/02_procedures.sql`): it runs in a transaction and locks the doctor's row with `SELECT ... FOR UPDATE`, so two simultaneous requests for the same slot can't both succeed. Overlap test: a new booking conflicts when `existing.start < new.end AND existing.end > new.start`, so back-to-back appointments are allowed.
- **A patient can't be in two places:** the procedure also locks the patient's row and rejects overlapping appointments, even with different doctors.
- **Least privilege** (`db/04_grants.sql`): the API's database user can't insert into `appointments` directly, so bookings have to go through the procedure.
- **Audit log by triggers.** The API passes the logged-in username to MySQL in a session variable; changes made outside the API record the database user.
- **Refunds are separate rows**, never edits to payments. Only cancelled appointments can be refunded, up to the amount held, and revenue reports are net of refunds.
- **Reminders are idempotent:** a primary key on appointment and start time stops duplicates, and a moved appointment gets a new reminder.
- **Login lockout:** 5 failures for the same username and address blocks that pair for 5 minutes. It is held in memory, so it resets on restart and suits a single API process.
- **A trigger** stops finished appointments changing status, and future ones being marked completed or no-show.
- **Times are clinic local time** (`Africa/Johannesburg`, set in `docker-compose.yml`); send them without a time zone offset.
- **One set of rules** (`check_slot`) serves both booking and rescheduling: working blocks, lunch, public holidays, leave and clashes.
- **Proven under load:** a test calls `book_appointment()` from 20 connections at once and expects exactly one to succeed.
- **Payments lock the appointment row**, so two tills can't overpay it.
- **Passwords** are stored as salted scrypt hashes.
- **Public holidays** are seeded for 2027 (plus Christmas 2026); add each new year's dates.
- **Business-rule errors** use `SIGNAL SQLSTATE '45000'`; the API maps them to HTTP 404 (not found), 409 (conflict) or 422 (invalid).
- **All queries are parameterized**, so user input never gets concatenated into SQL.
- Status changes use `UPDATE ... WHERE status = 'scheduled'`, so a finished appointment can't be changed back, even under concurrent requests.

## SQL showcase (`queries/reports.sql`)

Joins, `GROUP BY`/`HAVING`, conditional aggregates, `NOT EXISTS` and anti-joins, a view, window functions (`RANK`, `LAG`), and a **recursive CTE** that generates free appointment slots.

## API

| Method | Path | Purpose |
|---|---|---|
| GET | `/doctors` | List active doctors (filter by `specialty`) |
| GET | `/doctors/{id}/availability?day=YYYY-MM-DD` | Free slots for a day |
| GET / POST | `/patients` | Search / register patients |
| GET | `/appointments` | Filter by doctor, patient, day, status |
| PATCH | `/appointments/{id}` | Reschedule |
| GET / POST | `/appointments/{id}/payments` | Balance / take a payment |
| GET / POST | `/doctors/{id}/leave` | See / add leave |
| GET | `/reports/outstanding` | Completed visits still owing |
| POST | `/appointments/{id}/refunds` | Refund a cancelled appointment |
| GET | `/appointments/{id}/history` | Audit log |
| GET | `/patients/{id}/history` | Visits, no-shows and amount paid |
| GET / POST | `/waiting-list` | See / join the waiting list |
| DELETE | `/waiting-list/{id}` | Remove from the list |
| POST | `/appointments` | Book (calls the stored procedure) |
| PATCH | `/appointments/{id}/status` | Mark completed / cancelled / no_show |
| GET | `/reports/no-shows`, `/reports/revenue` | Reporting queries |

## Ideas to extend it

- Send reminders by real email or SMS
- A screen for adding doctor leave (API only for now)
- Token-based sessions
- Deploy it and add the live link here
