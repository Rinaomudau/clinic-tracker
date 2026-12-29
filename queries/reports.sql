USE clinic;

-- Reporting queries. Run them one at a time.

-- 1. Appointments per doctor this month, with no-show rate (JOIN + GROUP BY + conditional aggregate)
SELECT d.doctor_id,
       CONCAT(d.first_name, ' ', d.last_name) AS doctor,
       COUNT(*)                                                AS total_appts,
       SUM(a.status = 'completed')                             AS completed,
       SUM(a.status = 'no_show')                               AS no_shows,
       ROUND(100 * SUM(a.status = 'no_show') / COUNT(*), 1)    AS no_show_pct
  FROM appointments a
  JOIN doctors d ON d.doctor_id = a.doctor_id
 WHERE a.start_time >= DATE_FORMAT(CURDATE(), '%Y-%m-01')
   AND a.start_time <  DATE_FORMAT(CURDATE(), '%Y-%m-01') + INTERVAL 1 MONTH
 GROUP BY d.doctor_id, doctor
 ORDER BY total_appts DESC;

-- 2. Net revenue by specialty and month (UNION ALL + multi-table JOIN)
SELECT s.name AS specialty,
       DATE_FORMAT(p.paid_at, '%Y-%m') AS month,
       SUM(p.amount) AS revenue
  FROM (SELECT appointment_id, amount, paid_at FROM payments
        UNION ALL
        SELECT appointment_id, -amount, refunded_at FROM refunds) p
  JOIN appointments a ON a.appointment_id = p.appointment_id
  JOIN doctors d      ON d.doctor_id = a.doctor_id
  JOIN specialties s  ON s.specialty_id = d.specialty_id
 GROUP BY s.name, month
 ORDER BY month, revenue DESC;

-- 3. Patients with 2+ no-shows (GROUP BY + HAVING)
SELECT p.patient_id,
       CONCAT(p.first_name, ' ', p.last_name) AS patient,
       COUNT(*) AS no_shows
  FROM appointments a
  JOIN patients p ON p.patient_id = a.patient_id
 WHERE a.status = 'no_show'
 GROUP BY p.patient_id, patient
HAVING COUNT(*) >= 2
 ORDER BY no_shows DESC;

-- 4. Patients who have never booked (LEFT JOIN ... IS NULL anti-join)
SELECT p.patient_id, p.first_name, p.last_name
  FROM patients p
  LEFT JOIN appointments a ON a.patient_id = p.patient_id
 WHERE a.appointment_id IS NULL;

-- 5. Completed appointments with no payment (unpaid revenue leakage; NOT EXISTS subquery)
SELECT v.appointment_id, v.patient_name, v.doctor_name, v.start_time
  FROM v_appointment_details v
 WHERE v.status = 'completed'
   AND NOT EXISTS (SELECT 1 FROM payments pay WHERE pay.appointment_id = v.appointment_id);

-- 6. Busiest weekday and hour (aggregation on date functions)
SELECT DAYNAME(start_time) AS weekday,
       HOUR(start_time)    AS hour_of_day,
       COUNT(*)            AS bookings
  FROM appointments
 WHERE status IN ('scheduled','completed')
 GROUP BY weekday, hour_of_day
 ORDER BY bookings DESC
 LIMIT 5;

-- 7. Rank doctors by appointments within each specialty (window function)
SELECT specialty, doctor, total_appts,
       RANK() OVER (PARTITION BY specialty ORDER BY total_appts DESC) AS rank_in_specialty
  FROM (
        SELECT s.name AS specialty,
               CONCAT(d.first_name, ' ', d.last_name) AS doctor,
               COUNT(a.appointment_id) AS total_appts
          FROM doctors d
          JOIN specialties s ON s.specialty_id = d.specialty_id
          LEFT JOIN appointments a ON a.doctor_id = d.doctor_id
         GROUP BY s.name, doctor
       ) t;

-- 8. Days since each patient's previous visit (window function: LAG)
SELECT patient_id, start_time,
       DATEDIFF(start_time,
                LAG(start_time) OVER (PARTITION BY patient_id ORDER BY start_time)) AS days_since_last_visit
  FROM appointments
 WHERE status = 'completed';

-- 9. Free 30-minute slots for a doctor on a given date (recursive CTE)
--    Change the two @variables to try other doctors/dates.
SET @doctor = 1;
SET @day    = DATE_ADD(CURDATE(), INTERVAL (8 - WEEKDAY(CURDATE())) DAY);  -- next Tuesday-ish

WITH RECURSIVE slots AS (
  SELECT TIMESTAMP(@day, ds.start_time) AS slot_start,
         TIMESTAMP(@day, ds.end_time)   AS day_end
    FROM doctor_schedules ds
   WHERE ds.doctor_id = @doctor
     AND ds.weekday = WEEKDAY(@day) + 1
  UNION ALL
  SELECT slot_start + INTERVAL 30 MINUTE, day_end
    FROM slots
   WHERE slot_start + INTERVAL 60 MINUTE <= day_end
)
SELECT s.slot_start, s.slot_start + INTERVAL 30 MINUTE AS slot_end
  FROM slots s
 WHERE NOT EXISTS (
        SELECT 1 FROM appointments a
         WHERE a.doctor_id = @doctor
           AND a.status = 'scheduled'
           AND a.start_time < s.slot_start + INTERVAL 30 MINUTE
           AND a.end_time   > s.slot_start)
 ORDER BY s.slot_start;

-- 10. Index check: EXPLAIN should show idx_appt_doctor_time being used
EXPLAIN
SELECT * FROM appointments
 WHERE doctor_id = 1
   AND start_time >= CURDATE()
   AND start_time <  CURDATE() + INTERVAL 7 DAY;
