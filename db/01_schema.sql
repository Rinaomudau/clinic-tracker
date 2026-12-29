-- Clinic Appointment Tracker: schema
-- Targets MySQL 8.0+

CREATE DATABASE IF NOT EXISTS clinic
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;
USE clinic;

CREATE TABLE specialties (
  specialty_id   INT UNSIGNED NOT NULL AUTO_INCREMENT,
  name           VARCHAR(80)  NOT NULL,
  PRIMARY KEY (specialty_id),
  UNIQUE KEY uq_specialties_name (name)
) ENGINE=InnoDB;

CREATE TABLE doctors (
  doctor_id      INT UNSIGNED NOT NULL AUTO_INCREMENT,
  specialty_id   INT UNSIGNED NOT NULL,
  first_name     VARCHAR(60)  NOT NULL,
  last_name      VARCHAR(60)  NOT NULL,
  email          VARCHAR(120) NOT NULL,
  consult_fee    DECIMAL(8,2) NOT NULL DEFAULT 0.00,
  is_active      TINYINT(1)   NOT NULL DEFAULT 1,
  PRIMARY KEY (doctor_id),
  UNIQUE KEY uq_doctors_email (email),
  CONSTRAINT fk_doctors_specialty FOREIGN KEY (specialty_id)
    REFERENCES specialties (specialty_id),
  CONSTRAINT ck_doctors_fee CHECK (consult_fee >= 0)
) ENGINE=InnoDB;

-- Weekly working hours per doctor. weekday: 1=Monday ... 7=Sunday (ISO)
CREATE TABLE doctor_schedules (
  schedule_id    INT UNSIGNED NOT NULL AUTO_INCREMENT,
  doctor_id      INT UNSIGNED NOT NULL,
  weekday        TINYINT UNSIGNED NOT NULL,
  start_time     TIME NOT NULL,
  end_time       TIME NOT NULL,
  PRIMARY KEY (schedule_id),
  -- Several blocks per day, so a lunch break is the gap between two rows
  UNIQUE KEY uq_schedule_block (doctor_id, weekday, start_time),
  CONSTRAINT fk_schedule_doctor FOREIGN KEY (doctor_id)
    REFERENCES doctors (doctor_id) ON DELETE CASCADE,
  CONSTRAINT ck_schedule_weekday CHECK (weekday BETWEEN 1 AND 7),
  CONSTRAINT ck_schedule_times CHECK (end_time > start_time)
) ENGINE=InnoDB;

CREATE TABLE patients (
  patient_id     INT UNSIGNED NOT NULL AUTO_INCREMENT,
  first_name     VARCHAR(60)  NOT NULL,
  last_name      VARCHAR(60)  NOT NULL,
  email          VARCHAR(120) NOT NULL,
  phone          VARCHAR(25)  NULL,
  date_of_birth  DATE         NOT NULL,
  created_at     TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (patient_id),
  UNIQUE KEY uq_patients_email (email),
  KEY idx_patients_name (last_name, first_name)
) ENGINE=InnoDB;

CREATE TABLE appointments (
  appointment_id INT UNSIGNED NOT NULL AUTO_INCREMENT,
  patient_id     INT UNSIGNED NOT NULL,
  doctor_id      INT UNSIGNED NOT NULL,
  start_time     DATETIME NOT NULL,
  end_time       DATETIME NOT NULL,
  status         ENUM('scheduled','completed','cancelled','no_show')
                 NOT NULL DEFAULT 'scheduled',
  reason         VARCHAR(255) NULL,
  fee            DECIMAL(8,2) NULL,  -- copied from the doctor when booked
  created_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (appointment_id),
  KEY idx_appt_doctor_time (doctor_id, start_time, end_time),
  KEY idx_appt_patient (patient_id, start_time),
  KEY idx_appt_status (status),
  CONSTRAINT fk_appt_patient FOREIGN KEY (patient_id)
    REFERENCES patients (patient_id),
  CONSTRAINT fk_appt_doctor FOREIGN KEY (doctor_id)
    REFERENCES doctors (doctor_id),
  CONSTRAINT ck_appt_times CHECK (end_time > start_time)
) ENGINE=InnoDB;

CREATE TABLE payments (
  payment_id     INT UNSIGNED NOT NULL AUTO_INCREMENT,
  appointment_id INT UNSIGNED NOT NULL,
  amount         DECIMAL(8,2) NOT NULL,
  method         ENUM('cash','card','medical_aid','eft') NOT NULL,
  paid_at        TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (payment_id),
  KEY idx_payments_appt (appointment_id),
  CONSTRAINT fk_payments_appt FOREIGN KEY (appointment_id)
    REFERENCES appointments (appointment_id),
  CONSTRAINT ck_payments_amount CHECK (amount > 0)
) ENGINE=InnoDB;

CREATE TABLE public_holidays (
  holiday_date   DATE        NOT NULL,
  name           VARCHAR(80) NOT NULL,
  PRIMARY KEY (holiday_date)
) ENGINE=InnoDB;

CREATE TABLE doctor_leave (
  leave_id       INT UNSIGNED NOT NULL AUTO_INCREMENT,
  doctor_id      INT UNSIGNED NOT NULL,
  start_date     DATE NOT NULL,
  end_date       DATE NOT NULL,  -- inclusive
  PRIMARY KEY (leave_id),
  KEY idx_leave_doctor (doctor_id, start_date, end_date),
  CONSTRAINT fk_leave_doctor FOREIGN KEY (doctor_id) REFERENCES doctors (doctor_id),
  CONSTRAINT ck_leave_dates CHECK (end_date >= start_date)
) ENGINE=InnoDB;

CREATE TABLE users (
  user_id        INT UNSIGNED NOT NULL AUTO_INCREMENT,
  username       VARCHAR(60)  NOT NULL,
  password_hash  VARCHAR(200) NOT NULL,  -- salt$scrypt, both hex
  role           ENUM('receptionist','doctor','admin') NOT NULL,
  doctor_id      INT UNSIGNED NULL,
  PRIMARY KEY (user_id),
  UNIQUE KEY uq_users_username (username),
  CONSTRAINT fk_users_doctor FOREIGN KEY (doctor_id) REFERENCES doctors (doctor_id),
  CONSTRAINT ck_users_doctor CHECK (role <> 'doctor' OR doctor_id IS NOT NULL)
) ENGINE=InnoDB;

CREATE TABLE refunds (
  refund_id      INT UNSIGNED NOT NULL AUTO_INCREMENT,
  appointment_id INT UNSIGNED NOT NULL,
  amount         DECIMAL(8,2) NOT NULL,
  method         ENUM('cash','card','medical_aid','eft') NOT NULL,
  refunded_at    TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (refund_id),
  KEY idx_refunds_appt (appointment_id),
  CONSTRAINT fk_refunds_appt FOREIGN KEY (appointment_id)
    REFERENCES appointments (appointment_id),
  CONSTRAINT ck_refunds_amount CHECK (amount > 0)
) ENGINE=InnoDB;

CREATE TABLE appointment_audit (
  audit_id       INT UNSIGNED NOT NULL AUTO_INCREMENT,
  appointment_id INT UNSIGNED NOT NULL,
  action         ENUM('booked','rescheduled','status_changed') NOT NULL,
  old_status     VARCHAR(20) NULL,
  new_status     VARCHAR(20) NOT NULL,
  old_start      DATETIME NULL,
  new_start      DATETIME NOT NULL,
  changed_by     VARCHAR(120) NOT NULL,
  changed_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (audit_id),
  KEY idx_audit_appt (appointment_id, audit_id),
  CONSTRAINT fk_audit_appt FOREIGN KEY (appointment_id)
    REFERENCES appointments (appointment_id)
) ENGINE=InnoDB;

CREATE TABLE waiting_list (
  wait_id        INT UNSIGNED NOT NULL AUTO_INCREMENT,
  patient_id     INT UNSIGNED NOT NULL,
  doctor_id      INT UNSIGNED NOT NULL,
  wanted_date    DATE NOT NULL,
  created_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (wait_id),
  UNIQUE KEY uq_waiting (doctor_id, wanted_date, patient_id),
  CONSTRAINT fk_waiting_patient FOREIGN KEY (patient_id) REFERENCES patients (patient_id),
  CONSTRAINT fk_waiting_doctor FOREIGN KEY (doctor_id) REFERENCES doctors (doctor_id)
) ENGINE=InnoDB;

CREATE TABLE reminders (
  appointment_id INT UNSIGNED NOT NULL,
  start_time     DATETIME NOT NULL,
  created_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (appointment_id, start_time),
  CONSTRAINT fk_reminders_appt FOREIGN KEY (appointment_id)
    REFERENCES appointments (appointment_id)
) ENGINE=InnoDB;
