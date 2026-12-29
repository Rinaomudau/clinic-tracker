USE clinic;

-- Sample data. Dates are relative to today so the demo never goes stale:
-- @mon is the Monday of the current week; past visits fall in the 4 weeks before it,
-- upcoming visits are booked through the stored procedure for next week.

SET @mon = CURDATE() - INTERVAL WEEKDAY(CURDATE()) DAY;

-- South African public holidays. Add each new year's dates (see gov.za).
INSERT INTO public_holidays (holiday_date, name) VALUES
  ('2026-12-25', 'Christmas Day'),
  ('2026-12-26', 'Day of Goodwill'),
  ('2027-01-01', 'New Year''s Day'),
  ('2027-03-21', 'Human Rights Day'),
  ('2027-03-22', 'Human Rights Day (observed)'),
  ('2027-03-26', 'Good Friday'),
  ('2027-03-29', 'Family Day'),
  ('2027-04-27', 'Freedom Day'),
  ('2027-05-01', 'Workers Day'),
  ('2027-06-16', 'Youth Day'),
  ('2027-08-09', 'National Womens Day'),
  ('2027-09-24', 'Heritage Day'),
  ('2027-12-16', 'Day of Reconciliation'),
  ('2027-12-25', 'Christmas Day'),
  ('2027-12-26', 'Day of Goodwill'),
  ('2027-12-27', 'Day of Goodwill (observed)');

INSERT INTO specialties (name) VALUES
  ('General Practice'), ('Paediatrics'), ('Dermatology'), ('Cardiology');

INSERT INTO doctors (specialty_id, first_name, last_name, email, consult_fee) VALUES
  (1, 'Thabo',  'Mokoena',  'thabo.mokoena@clinic.example',  550.00),
  (1, 'Aisha',  'Patel',    'aisha.patel@clinic.example',    550.00),
  (2, 'Lerato', 'Dlamini',  'lerato.dlamini@clinic.example', 650.00),
  (3, 'Pieter', 'van Wyk',  'pieter.vanwyk@clinic.example',  850.00),
  (4, 'Naledi', 'Khumalo',  'naledi.khumalo@clinic.example', 1200.00);

-- weekday: 1=Mon ... 5=Fri. The gap from 12:00 to 13:00 is lunch.
INSERT INTO doctor_schedules (doctor_id, weekday, start_time, end_time) VALUES
  (1,1,'08:00','12:00'),
  (1,1,'13:00','16:00'),
  (1,2,'08:00','12:00'),
  (1,2,'13:00','16:00'),
  (1,3,'08:00','12:00'),
  (1,3,'13:00','16:00'),
  (1,4,'08:00','12:00'),
  (1,4,'13:00','16:00'),
  (1,5,'08:00','12:00'),
  (1,5,'13:00','16:00'),
  (2,1,'08:00','12:00'),
  (2,1,'13:00','16:00'),
  (2,3,'08:00','12:00'),
  (2,3,'13:00','16:00'),
  (3,1,'09:00','12:00'),
  (3,1,'13:00','15:00'),
  (3,2,'09:00','12:00'),
  (3,2,'13:00','15:00'),
  (3,3,'09:00','12:00'),
  (3,3,'13:00','15:00'),
  (3,4,'09:00','12:00'),
  (3,4,'13:00','15:00'),
  (4,2,'10:00','12:00'),
  (4,2,'13:00','16:00'),
  (4,4,'10:00','12:00'),
  (4,4,'13:00','16:00'),
  (5,1,'08:00','12:00'),
  (5,1,'13:00','14:00'),
  (5,2,'08:00','12:00'),
  (5,2,'13:00','14:00'),
  (5,3,'08:00','12:00'),
  (5,3,'13:00','14:00'),
  (2,5,'08:00','13:00');

INSERT INTO patients (first_name, last_name, email, phone, date_of_birth) VALUES
  ('Sipho',   'Nkosi',     'sipho.nkosi@example.com',     '0821110001', '1988-03-14'),
  ('Zanele',  'Mahlangu',  'zanele.m@example.com',        '0821110002', '1995-07-02'),
  ('Johan',   'Botha',     'johan.botha@example.com',     '0821110003', '1979-11-23'),
  ('Fatima',  'Ismail',    'fatima.ismail@example.com',   '0821110004', '2016-05-09'),
  ('Michael', 'Naidoo',    'michael.naidoo@example.com',  '0821110005', '1991-01-30'),
  ('Lindiwe', 'Zulu',      'lindiwe.zulu@example.com',    '0821110006', '1984-09-17'),
  ('Ethan',   'Jacobs',    'ethan.jacobs@example.com',    '0821110007', '2019-12-01'),
  ('Nomsa',   'Dube',      'nomsa.dube@example.com',      '0821110008', '1966-04-25'),
  ('Kagiso',  'Molefe',    'kagiso.molefe@example.com',   '0821110009', '2001-08-12'),
  ('Annelie', 'Pretorius', 'annelie.p@example.com',       '0821110010', '1973-06-06');

-- Past appointments (inserted directly: history doesn't go through the booking rules)
-- offsets are days from @mon (negative = previous weeks)
INSERT INTO appointments (patient_id, doctor_id, start_time, end_time, status, reason) VALUES
  (1,1, TIMESTAMP(@mon - INTERVAL 28 DAY, '09:00:00'), TIMESTAMP(@mon - INTERVAL 28 DAY, '09:30:00'), 'completed', 'Flu symptoms'),
  (2,2, TIMESTAMP(@mon - INTERVAL 28 DAY, '10:00:00'), TIMESTAMP(@mon - INTERVAL 28 DAY, '10:30:00'), 'completed', 'Back pain'),
  (3,5, TIMESTAMP(@mon - INTERVAL 27 DAY, '08:30:00'), TIMESTAMP(@mon - INTERVAL 27 DAY, '09:15:00'), 'no_show',   'Blood pressure review'),
  (4,3, TIMESTAMP(@mon - INTERVAL 27 DAY, '09:30:00'), TIMESTAMP(@mon - INTERVAL 27 DAY, '10:00:00'), 'completed', 'Vaccination'),
  (5,1, TIMESTAMP(@mon - INTERVAL 26 DAY, '11:00:00'), TIMESTAMP(@mon - INTERVAL 26 DAY, '11:30:00'), 'completed', 'Medical certificate'),
  (6,4, TIMESTAMP(@mon - INTERVAL 25 DAY, '10:30:00'), TIMESTAMP(@mon - INTERVAL 25 DAY, '11:15:00'), 'completed', 'Skin rash'),
  (8,5, TIMESTAMP(@mon - INTERVAL 21 DAY, '09:00:00'), TIMESTAMP(@mon - INTERVAL 21 DAY, '09:45:00'), 'completed', 'ECG'),
  (3,5, TIMESTAMP(@mon - INTERVAL 21 DAY, '10:00:00'), TIMESTAMP(@mon - INTERVAL 21 DAY, '10:45:00'), 'no_show',   'Blood pressure review'),
  (7,3, TIMESTAMP(@mon - INTERVAL 20 DAY, '09:00:00'), TIMESTAMP(@mon - INTERVAL 20 DAY, '09:30:00'), 'completed', 'Ear infection'),
  (9,1, TIMESTAMP(@mon - INTERVAL 20 DAY, '14:00:00'), TIMESTAMP(@mon - INTERVAL 20 DAY, '14:30:00'), 'cancelled', 'Check-up'),
  (1,2, TIMESTAMP(@mon - INTERVAL 19 DAY, '08:30:00'), TIMESTAMP(@mon - INTERVAL 19 DAY, '09:00:00'), 'completed', 'Follow-up'),
  (10,4,TIMESTAMP(@mon - INTERVAL 18 DAY, '11:00:00'), TIMESTAMP(@mon - INTERVAL 18 DAY, '11:45:00'), 'completed', 'Mole check'),
  (2,1, TIMESTAMP(@mon - INTERVAL 14 DAY, '09:00:00'), TIMESTAMP(@mon - INTERVAL 14 DAY, '09:30:00'), 'completed', 'Headache'),
  (5,2, TIMESTAMP(@mon - INTERVAL 14 DAY, '10:00:00'), TIMESTAMP(@mon - INTERVAL 14 DAY, '10:30:00'), 'no_show',   'Check-up'),
  (8,5, TIMESTAMP(@mon - INTERVAL 13 DAY, '08:00:00'), TIMESTAMP(@mon - INTERVAL 13 DAY, '08:45:00'), 'completed', 'Cholesterol results'),
  (4,3, TIMESTAMP(@mon - INTERVAL 13 DAY, '11:00:00'), TIMESTAMP(@mon - INTERVAL 13 DAY, '11:30:00'), 'completed', 'Rash'),
  (6,1, TIMESTAMP(@mon - INTERVAL 12 DAY, '13:00:00'), TIMESTAMP(@mon - INTERVAL 12 DAY, '13:30:00'), 'completed', 'Sore throat'),
  (9,2, TIMESTAMP(@mon - INTERVAL 11 DAY, '09:00:00'), TIMESTAMP(@mon - INTERVAL 11 DAY, '09:30:00'), 'completed', 'Check-up'),
  (1,1, TIMESTAMP(@mon - INTERVAL 7 DAY,  '09:00:00'), TIMESTAMP(@mon - INTERVAL 7 DAY,  '09:30:00'), 'completed', 'Prescription renewal'),
  (3,1, TIMESTAMP(@mon - INTERVAL 7 DAY,  '10:00:00'), TIMESTAMP(@mon - INTERVAL 7 DAY,  '10:30:00'), 'completed', 'Chest tightness'),
  (7,3, TIMESTAMP(@mon - INTERVAL 6 DAY,  '10:00:00'), TIMESTAMP(@mon - INTERVAL 6 DAY,  '10:30:00'), 'completed', 'Growth check'),
  (10,2,TIMESTAMP(@mon - INTERVAL 5 DAY,  '08:00:00'), TIMESTAMP(@mon - INTERVAL 5 DAY,  '08:30:00'), 'cancelled', 'Check-up'),
  (2,4, TIMESTAMP(@mon - INTERVAL 4 DAY,  '10:00:00'), TIMESTAMP(@mon - INTERVAL 4 DAY,  '10:45:00'), 'completed', 'Acne review'),
  (8,5, TIMESTAMP(@mon - INTERVAL 5 DAY,  '09:00:00'), TIMESTAMP(@mon - INTERVAL 5 DAY,  '09:45:00'), 'completed', 'Stress test');

-- Payments for most completed visits (a few intentionally left unpaid for the report)
INSERT INTO payments (appointment_id, amount, method, paid_at)
SELECT a.appointment_id,
       d.consult_fee,
       ELT(1 + (a.appointment_id MOD 4), 'cash', 'card', 'medical_aid', 'eft'),
       a.end_time
  FROM appointments a
  JOIN doctors d ON d.doctor_id = a.doctor_id
 WHERE a.status = 'completed'
   AND a.appointment_id MOD 7 <> 0;

-- Upcoming appointments go through the stored procedure (so the rules are exercised).
-- A date that lands on a public holiday moves to the following week.
DELIMITER $$
CREATE PROCEDURE seed_book(p_patient INT, p_doctor INT, p_day DATE, p_time TIME, p_min INT, p_reason VARCHAR(255))
BEGIN
  WHILE EXISTS (SELECT 1 FROM public_holidays WHERE holiday_date = p_day) DO
    SET p_day = p_day + INTERVAL 7 DAY;
  END WHILE;
  CALL book_appointment(p_patient, p_doctor, TIMESTAMP(p_day, p_time), p_min, p_reason, @id);
END $$
DELIMITER ;

CALL seed_book(1, 1, @mon + INTERVAL 8 DAY, '09:00:00', 30, 'Annual check-up');
CALL seed_book(2, 3, @mon + INTERVAL 8 DAY, '10:00:00', 30, 'Vaccination');
CALL seed_book(8, 5, @mon + INTERVAL 9 DAY, '08:30:00', 45, 'Blood pressure follow-up');
CALL seed_book(6, 4, @mon + INTERVAL 10 DAY, '11:00:00', 45, 'Skin check');
CALL seed_book(5, 1, @mon + INTERVAL 11 DAY, '14:00:00', 30, 'Back pain');
DROP PROCEDURE seed_book;

-- DEMO logins only (passwords are in the README). Never deploy these.
INSERT INTO users (username, password_hash, role, doctor_id) VALUES
  ('reception', 'a7b188705be582044336e6e2043ea806$a9f080084f96d647d4a601fc439419fb7721735034ac47d442172c4fe82dccdfe6019b31edfb6f3e2a887b27f1af2a76039bbf1ea11e434e48793c8ff3173d7d', 'receptionist', NULL),
  ('drmokoena', 'f08feb8b882fd8787c51875623fb0997$43d1f2d09932c830e12b35f3bb816a84765aa5835166e86ac441f7e9713860854d936bc4eec64436e4b851684382e20763572c77a4b2ffd4d3766eaed3497098', 'doctor', 1),
  ('admin',     '7b95734d62894084a40ae013a10d2d23$f6bb10031daf5c0b77da46119c6db166f0ed13c6e9baaa6be7b69b8c0f848fc1ac83147f0dc5ff430b75ed7a7df54c88cbb037f89bfe00137038dec8e62356bd', 'admin', NULL);
