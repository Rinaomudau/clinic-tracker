import argparse
import logging
import time

from app.db import get_cursor

log = logging.getLogger("reminders")


def send_reminders() -> int:
    sent = 0
    with get_cursor() as cur:
        cur.execute("""SELECT a.appointment_id, a.start_time, p.email,
                              CONCAT(d.first_name, ' ', d.last_name) AS doctor
                         FROM appointments a
                         JOIN patients p ON p.patient_id = a.patient_id
                         JOIN doctors d ON d.doctor_id = a.doctor_id
                        WHERE a.status = 'scheduled'
                          AND a.start_time >= CURDATE() + INTERVAL 1 DAY
                          AND a.start_time <  CURDATE() + INTERVAL 2 DAY
                        ORDER BY a.start_time""")
        for row in cur.fetchall():
            new = cur.execute("INSERT IGNORE INTO reminders (appointment_id, start_time) VALUES (%s, %s)",
                              (row["appointment_id"], row["start_time"]))
            if new:
                log.info("Reminder to %s: Dr %s at %s", row["email"], row["doctor"], row["start_time"])
                sent += 1
    return sent


def main():
    parser = argparse.ArgumentParser(description="Log reminders for tomorrow's appointments")
    parser.add_argument("--every", type=int, metavar="SECONDS", help="keep running at this interval")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
    while True:
        log.info("%d new reminder(s)", send_reminders())
        if not args.every:
            break
        time.sleep(args.every)


if __name__ == "__main__":
    main()
