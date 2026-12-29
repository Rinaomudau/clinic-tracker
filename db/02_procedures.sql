USE clinic;

DELIMITER $$

-- Rules shared by booking and rescheduling. Callers must already hold the
-- doctor and patient row locks. p_exclude_id is the appointment being moved.
DROP PROCEDURE IF EXISTS check_slot $$
CREATE PROCEDURE check_slot(
  IN p_patient_id INT UNSIGNED,
  IN p_doctor_id  INT UNSIGNED,
  IN p_start      DATETIME,
  IN p_end        DATETIME,
  IN p_exclude_id INT UNSIGNED
)
BEGIN
  IF p_start <= NOW() THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment must be in the future';
  END IF;

  IF EXISTS (SELECT 1 FROM public_holidays WHERE holiday_date = DATE(p_start)) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'The clinic is closed on public holidays';
  END IF;

  IF EXISTS (SELECT 1 FROM doctor_leave
              WHERE doctor_id = p_doctor_id
                AND DATE(p_start) BETWEEN start_date AND end_date) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor is on leave that day';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM doctor_schedules
                  WHERE doctor_id = p_doctor_id
                    AND weekday = WEEKDAY(p_start) + 1) THEN   -- WEEKDAY(): Mon=0
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor does not work on that day';
  END IF;

  -- The whole appointment must fit inside one working block
  IF DATE(p_end) <> DATE(p_start) OR NOT EXISTS (
       SELECT 1 FROM doctor_schedules
        WHERE doctor_id = p_doctor_id
          AND weekday = WEEKDAY(p_start) + 1
          AND start_time <= TIME(p_start)
          AND end_time   >= TIME(p_end)) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Outside the doctor''s working hours';
  END IF;

  IF EXISTS (SELECT 1 FROM appointments
              WHERE doctor_id = p_doctor_id AND status = 'scheduled'
                AND appointment_id <> p_exclude_id
                AND start_time < p_end AND end_time > p_start) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Time slot is already booked';
  END IF;

  IF EXISTS (SELECT 1 FROM appointments
              WHERE patient_id = p_patient_id AND status = 'scheduled'
                AND appointment_id <> p_exclude_id
                AND start_time < p_end AND end_time > p_start) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient already has an appointment at that time';
  END IF;
END $$

-- Locks the doctor, then the patient. Every booking path uses this order,
-- which serializes clashing requests without deadlocks.
DROP PROCEDURE IF EXISTS lock_parties $$
CREATE PROCEDURE lock_parties(IN p_doctor_id INT UNSIGNED, IN p_patient_id INT UNSIGNED)
BEGIN
  DECLARE v_active TINYINT;
  DECLARE v_patient INT UNSIGNED;

  SELECT is_active INTO v_active
    FROM doctors WHERE doctor_id = p_doctor_id FOR UPDATE;
  IF v_active IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor not found';
  ELSEIF v_active = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor is not accepting appointments';
  END IF;

  SELECT patient_id INTO v_patient
    FROM patients WHERE patient_id = p_patient_id FOR UPDATE;
  IF v_patient IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Patient not found';
  END IF;
END $$

DROP PROCEDURE IF EXISTS book_appointment $$
CREATE PROCEDURE book_appointment(
  IN  p_patient_id   INT UNSIGNED,
  IN  p_doctor_id    INT UNSIGNED,
  IN  p_start_time   DATETIME,
  IN  p_duration_min INT,
  IN  p_reason       VARCHAR(255),
  OUT p_appointment_id INT UNSIGNED
)
BEGIN
  DECLARE v_end DATETIME;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;

  IF p_duration_min IS NULL OR p_duration_min < 5 OR p_duration_min > 240 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Duration must be between 5 and 240 minutes';
  END IF;
  SET v_end = p_start_time + INTERVAL p_duration_min MINUTE;

  START TRANSACTION;
  CALL lock_parties(p_doctor_id, p_patient_id);
  CALL check_slot(p_patient_id, p_doctor_id, p_start_time, v_end, 0);

  INSERT INTO appointments (patient_id, doctor_id, start_time, end_time, reason)
  VALUES (p_patient_id, p_doctor_id, p_start_time, v_end, p_reason);
  SET p_appointment_id = LAST_INSERT_ID();
  DELETE FROM waiting_list
   WHERE doctor_id = p_doctor_id AND patient_id = p_patient_id
     AND wanted_date = DATE(p_start_time);
  COMMIT;
END $$

-- Moves a scheduled appointment to a new time, keeping its id, fee and payments
DROP PROCEDURE IF EXISTS reschedule_appointment $$
CREATE PROCEDURE reschedule_appointment(
  IN p_appointment_id INT UNSIGNED,
  IN p_start_time     DATETIME,
  IN p_duration_min   INT            -- NULL keeps the current length
)
BEGIN
  DECLARE v_patient, v_doctor INT UNSIGNED;
  DECLARE v_status VARCHAR(20);
  DECLARE v_minutes INT;
  DECLARE v_end DATETIME;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;

  -- Read before the transaction: these two columns never change, and a plain
  -- read inside it would fix the snapshot before the locks are held.
  SELECT patient_id, doctor_id INTO v_patient, v_doctor
    FROM appointments WHERE appointment_id = p_appointment_id;
  IF v_patient IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment not found';
  END IF;

  START TRANSACTION;
  CALL lock_parties(v_doctor, v_patient);
  SELECT status, TIMESTAMPDIFF(MINUTE, start_time, end_time) INTO v_status, v_minutes
    FROM appointments WHERE appointment_id = p_appointment_id FOR UPDATE;
  IF v_status <> 'scheduled' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment is already closed';
  END IF;

  SET v_minutes = COALESCE(p_duration_min, v_minutes);
  IF v_minutes < 5 OR v_minutes > 240 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Duration must be between 5 and 240 minutes';
  END IF;
  SET v_end = p_start_time + INTERVAL v_minutes MINUTE;
  CALL check_slot(v_patient, v_doctor, p_start_time, v_end, p_appointment_id);

  UPDATE appointments SET start_time = p_start_time, end_time = v_end
   WHERE appointment_id = p_appointment_id;
  COMMIT;
END $$

-- Records a payment. The appointment row lock stops two payments overpaying.
DROP PROCEDURE IF EXISTS record_payment $$
CREATE PROCEDURE record_payment(
  IN  p_appointment_id INT UNSIGNED,
  IN  p_amount         DECIMAL(8,2),
  IN  p_method         VARCHAR(20),
  OUT p_payment_id     INT UNSIGNED
)
BEGIN
  DECLARE v_status VARCHAR(20);
  DECLARE v_fee, v_paid DECIMAL(10,2);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;

  START TRANSACTION;
  SELECT status, fee INTO v_status, v_fee
    FROM appointments WHERE appointment_id = p_appointment_id FOR UPDATE;
  IF v_status IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment not found';
  END IF;
  IF v_status NOT IN ('scheduled','completed') THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cannot take payment for a cancelled or missed visit';
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_paid
    FROM payments WHERE appointment_id = p_appointment_id;
  IF p_amount IS NULL OR p_amount <= 0 OR v_paid + p_amount > v_fee THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Amount must be more than 0 and no more than the balance';
  END IF;

  INSERT INTO payments (appointment_id, amount, method)
  VALUES (p_appointment_id, p_amount, p_method);
  SET p_payment_id = LAST_INSERT_ID();
  COMMIT;
END $$

DROP PROCEDURE IF EXISTS record_refund $$
CREATE PROCEDURE record_refund(
  IN  p_appointment_id INT UNSIGNED,
  IN  p_amount         DECIMAL(8,2),
  IN  p_method         VARCHAR(20),
  OUT p_refund_id      INT UNSIGNED
)
BEGIN
  DECLARE v_status VARCHAR(20);
  DECLARE v_paid, v_refunded DECIMAL(10,2);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;

  START TRANSACTION;
  SELECT status INTO v_status
    FROM appointments WHERE appointment_id = p_appointment_id FOR UPDATE;
  IF v_status IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment not found';
  END IF;
  IF v_status <> 'cancelled' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only cancelled appointments can be refunded';
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_paid
    FROM payments WHERE appointment_id = p_appointment_id;
  SELECT COALESCE(SUM(amount), 0) INTO v_refunded
    FROM refunds WHERE appointment_id = p_appointment_id;
  IF p_amount IS NULL OR p_amount <= 0 OR v_refunded + p_amount > v_paid THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Refund must be more than 0 and no more than what is held';
  END IF;

  INSERT INTO refunds (appointment_id, amount, method)
  VALUES (p_appointment_id, p_amount, p_method);
  SET p_refund_id = LAST_INSERT_ID();
  COMMIT;
END $$

-- Adds leave, refusing if patients are still booked in that period
DROP PROCEDURE IF EXISTS add_leave $$
CREATE PROCEDURE add_leave(
  IN p_doctor_id INT UNSIGNED, IN p_start DATE, IN p_end DATE, OUT p_leave_id INT UNSIGNED
)
BEGIN
  DECLARE v_doctor INT UNSIGNED;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;

  START TRANSACTION;
  SELECT doctor_id INTO v_doctor FROM doctors WHERE doctor_id = p_doctor_id FOR UPDATE;
  IF v_doctor IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Doctor not found';
  END IF;
  IF p_end < p_start THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Leave ends before it starts';
  END IF;
  IF EXISTS (SELECT 1 FROM appointments
              WHERE doctor_id = p_doctor_id AND status = 'scheduled'
                AND start_time >= p_start AND start_time < p_end + INTERVAL 1 DAY) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Move or cancel the appointments in that period first';
  END IF;
  INSERT INTO doctor_leave (doctor_id, start_date, end_date) VALUES (p_doctor_id, p_start, p_end);
  SET p_leave_id = LAST_INSERT_ID();
  COMMIT;
END $$

DROP TRIGGER IF EXISTS trg_appointment_fee $$
CREATE TRIGGER trg_appointment_fee
BEFORE INSERT ON appointments
FOR EACH ROW
BEGIN
  IF NEW.fee IS NULL THEN
    SET NEW.fee = (SELECT consult_fee FROM doctors WHERE doctor_id = NEW.doctor_id);
  END IF;
END $$

-- Status rules hold for every client, not just the API
DROP TRIGGER IF EXISTS trg_appointment_status $$
CREATE TRIGGER trg_appointment_status
BEFORE UPDATE ON appointments
FOR EACH ROW
BEGIN
  IF NEW.status <> OLD.status THEN
    IF OLD.status <> 'scheduled' THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Only scheduled appointments can change status';
    END IF;
    IF NEW.status IN ('completed','no_show') AND OLD.start_time > NOW() THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Appointment has not started yet';
    END IF;
  END IF;
END $$

DROP TRIGGER IF EXISTS trg_audit_insert $$
CREATE TRIGGER trg_audit_insert
AFTER INSERT ON appointments
FOR EACH ROW
BEGIN
  INSERT INTO appointment_audit (appointment_id, action, new_status, new_start, changed_by)
  VALUES (NEW.appointment_id, 'booked', NEW.status, NEW.start_time, COALESCE(@app_user, USER()));
END $$

DROP TRIGGER IF EXISTS trg_audit_update $$
CREATE TRIGGER trg_audit_update
AFTER UPDATE ON appointments
FOR EACH ROW
BEGIN
  IF NEW.status <> OLD.status OR NEW.start_time <> OLD.start_time OR NEW.end_time <> OLD.end_time THEN
    INSERT INTO appointment_audit
      (appointment_id, action, old_status, new_status, old_start, new_start, changed_by)
    VALUES
      (NEW.appointment_id, IF(NEW.status <> OLD.status, 'status_changed', 'rescheduled'),
       OLD.status, NEW.status, OLD.start_time, NEW.start_time, COALESCE(@app_user, USER()));
  END IF;
END $$

DELIMITER ;

CREATE OR REPLACE VIEW v_appointment_details AS
SELECT a.appointment_id,
       a.start_time,
       a.end_time,
       a.status,
       a.reason,
       a.fee,
       COALESCE((SELECT SUM(amount) FROM payments x WHERE x.appointment_id = a.appointment_id), 0)
         - COALESCE((SELECT SUM(amount) FROM refunds r WHERE r.appointment_id = a.appointment_id), 0) AS paid,
       p.patient_id,
       CONCAT(p.first_name, ' ', p.last_name) AS patient_name,
       d.doctor_id,
       CONCAT('Dr ', d.first_name, ' ', d.last_name) AS doctor_name,
       s.name AS specialty
  FROM appointments a
  JOIN patients    p ON p.patient_id   = a.patient_id
  JOIN doctors     d ON d.doctor_id    = a.doctor_id
  JOIN specialties s ON s.specialty_id = d.specialty_id;
