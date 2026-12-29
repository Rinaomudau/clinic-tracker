-- The Docker image gives clinic_app every privilege on the database. Narrow that,
-- so appointments can only be created through book_appointment(), which runs
-- with its definer's rights.
REVOKE ALL PRIVILEGES ON clinic.* FROM 'clinic_app'@'%';

GRANT SELECT, EXECUTE ON clinic.*            TO 'clinic_app'@'%';
GRANT INSERT          ON clinic.patients     TO 'clinic_app'@'%';
GRANT UPDATE (status) ON clinic.appointments TO 'clinic_app'@'%';
GRANT INSERT, DELETE  ON clinic.waiting_list TO 'clinic_app'@'%';
GRANT INSERT          ON clinic.reminders    TO 'clinic_app'@'%';
