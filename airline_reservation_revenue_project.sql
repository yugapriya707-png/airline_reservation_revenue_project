/* =====================================================================
   PROJECT 03 : AIRLINE RESERVATION, SEAT INVENTORY & REVENUE MANAGEMENT
   Platform   : MySQL 8.0+ (MySQL Workbench)          Type : SINGLE FILE
   ---------------------------------------------------------------------
   ORACLE PL/SQL  ->  MYSQL MAPPING
     PKG_xxx packages .......... stored procedures named pkg_xxx_<action>
     Ref cursors ............... procedure that returns a result set
     Row locks ................. SELECT ... FOR UPDATE / SKIP LOCKED
     DBMS_LOCK ................. not needed: row locks are enough
     Collections (groups) ...... JSON array of passengers
     Scheduler ................. CREATE EVENT
     Outbox + retry worker ..... event_outbox table + pkg_outbox_process
     Dynamic SQL (allow-listed)  PREPARE / EXECUTE with CASE allow-list
     Analytic SQL .............. window functions (RANK, AVG OVER)
   HOW TO RUN : open in MySQL Workbench -> lightning bolt (Execute All).
   Safe to re-run: drops and rebuilds database airline_db.
   TWO-SESSION RACE DEMO (optional, after the script has run):
     Tab 1:  CALL pkg_booking_engine_create_hold(<instance>,'Y',
               'a@x.com', CAST('[{"first_name":"A","last_name":"One",
               "passport_no":"R1","seat_no":"2C"}]' AS JSON),
               15,0,10,@b,@p,@s);  SELECT @s;        -- holds lock 10 sec
     Tab 2 (within 10 sec): same call with passport_no "R2", seat 2C.
     Result: exactly one tab succeeds, the other says seat not available.
   ===================================================================== */
SET SQL_SAFE_UPDATES = 0;
SET NAMES utf8mb4 COLLATE utf8mb4_0900_ai_ci;
DROP DATABASE IF EXISTS airline_db;
CREATE DATABASE airline_db CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE airline_db;

/* ============================ 1. TABLES ============================ */
CREATE TABLE airport (
  airport_code CHAR(3) PRIMARY KEY,
  name VARCHAR(80) NOT NULL, city VARCHAR(60) NOT NULL, country VARCHAR(40) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE route (
  route_id INT AUTO_INCREMENT PRIMARY KEY,
  origin CHAR(3) NOT NULL, dest CHAR(3) NOT NULL,
  distance_km INT NOT NULL, base_fare DECIMAL(12,2) NOT NULL CHECK (base_fare > 0),
  UNIQUE KEY uq_route (origin, dest),
  CONSTRAINT ck_route CHECK (origin <> dest),
  CONSTRAINT fk_route_o FOREIGN KEY (origin) REFERENCES airport(airport_code),
  CONSTRAINT fk_route_d FOREIGN KEY (dest)   REFERENCES airport(airport_code)
) ENGINE=InnoDB;

CREATE TABLE aircraft (
  aircraft_id INT AUTO_INCREMENT PRIMARY KEY,
  model VARCHAR(40) NOT NULL, registration VARCHAR(12) NOT NULL UNIQUE
) ENGINE=InnoDB;

CREATE TABLE seat (
  seat_id INT AUTO_INCREMENT PRIMARY KEY,
  aircraft_id INT NOT NULL, seat_no VARCHAR(4) NOT NULL,
  cabin ENUM('BUSINESS','ECONOMY') NOT NULL,
  UNIQUE KEY uq_seat (aircraft_id, seat_no),
  CONSTRAINT fk_seat_ac FOREIGN KEY (aircraft_id) REFERENCES aircraft(aircraft_id)
) ENGINE=InnoDB;

CREATE TABLE flight (
  flight_id INT AUTO_INCREMENT PRIMARY KEY,
  flight_no VARCHAR(8) NOT NULL UNIQUE, route_id INT NOT NULL,
  dep_time TIME NOT NULL, arr_time TIME NOT NULL, aircraft_id INT NOT NULL,
  CONSTRAINT fk_fl_route FOREIGN KEY (route_id)    REFERENCES route(route_id),
  CONSTRAINT fk_fl_ac    FOREIGN KEY (aircraft_id) REFERENCES aircraft(aircraft_id)
) ENGINE=InnoDB;

CREATE TABLE flight_instance (
  instance_id INT AUTO_INCREMENT PRIMARY KEY,
  flight_id INT NOT NULL, flight_date DATE NOT NULL,
  dep_ts DATETIME NOT NULL, arr_ts DATETIME NOT NULL, aircraft_id INT NOT NULL,
  status ENUM('SCHEDULED','CANCELLED','DEPARTED') NOT NULL DEFAULT 'SCHEDULED',
  UNIQUE KEY uq_fi (flight_id, flight_date),
  CONSTRAINT fk_fi_fl FOREIGN KEY (flight_id)   REFERENCES flight(flight_id),
  CONSTRAINT fk_fi_ac FOREIGN KEY (aircraft_id) REFERENCES aircraft(aircraft_id)
) ENGINE=InnoDB;

CREATE TABLE fare_class (
  fare_code VARCHAR(2) PRIMARY KEY,
  cabin ENUM('BUSINESS','ECONOMY') NOT NULL,
  name VARCHAR(40) NOT NULL, multiplier DECIMAL(4,2) NOT NULL
) ENGINE=InnoDB;

/* dynamic pricing rules: all matching rules are multiplied together */
CREATE TABLE fare_rule (
  rule_id INT AUTO_INCREMENT PRIMARY KEY,
  rule_name VARCHAR(40) NOT NULL,
  min_days INT NULL, max_days INT NULL,          /* days before departure   */
  min_load DECIMAL(6,2) NULL, max_load DECIMAL(6,2) NULL,  /* [min,max) load % */
  multiplier DECIMAL(5,3) NOT NULL CHECK (multiplier > 0),
  active TINYINT(1) NOT NULL DEFAULT 1
) ENGINE=InnoDB;

CREATE TABLE inventory (                         /* seats per fare class per flight */
  inventory_id INT AUTO_INCREMENT PRIMARY KEY,
  instance_id INT NOT NULL, fare_code VARCHAR(2) NOT NULL,
  seats_total INT NOT NULL, seats_available INT NOT NULL,
  base_fare DECIMAL(12,2) NOT NULL,
  UNIQUE KEY uq_inv (instance_id, fare_code),
  CONSTRAINT ck_inv CHECK (seats_available >= 0 AND seats_available <= seats_total),
  CONSTRAINT fk_inv_fi FOREIGN KEY (instance_id) REFERENCES flight_instance(instance_id),
  CONSTRAINT fk_inv_fc FOREIGN KEY (fare_code)   REFERENCES fare_class(fare_code)
) ENGINE=InnoDB;

CREATE TABLE passenger (
  passenger_id INT AUTO_INCREMENT PRIMARY KEY,
  first_name VARCHAR(40) NOT NULL, last_name VARCHAR(40) NOT NULL,
  dob DATE NULL, passport_no VARCHAR(20) NOT NULL UNIQUE
) ENGINE=InnoDB;

CREATE TABLE booking (
  booking_id INT AUTO_INCREMENT PRIMARY KEY,
  pnr VARCHAR(10) NULL UNIQUE,
  instance_id INT NOT NULL, contact_email VARCHAR(100),
  status ENUM('HELD','CONFIRMED','CANCELLED','EXPIRED') NOT NULL DEFAULT 'HELD',
  hold_expires_at DATETIME NULL, total_amount DECIMAL(12,2) NOT NULL DEFAULT 0,
  group_size INT NOT NULL DEFAULT 1,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY ix_bk_hold (status, hold_expires_at),
  CONSTRAINT fk_bk_fi FOREIGN KEY (instance_id) REFERENCES flight_instance(instance_id)
) ENGINE=InnoDB;

/* ONE row per seat per flight: PRIMARY KEY guarantees one active owner */
CREATE TABLE flight_seat (
  instance_id INT NOT NULL, seat_id INT NOT NULL,
  seat_no VARCHAR(4) NOT NULL, cabin ENUM('BUSINESS','ECONOMY') NOT NULL,
  status ENUM('AVAILABLE','HELD','BOOKED') NOT NULL DEFAULT 'AVAILABLE',
  booking_id INT NULL, hold_expires_at DATETIME NULL,
  PRIMARY KEY (instance_id, seat_id),
  UNIQUE KEY uq_fs_no (instance_id, seat_no),
  KEY ix_fs_booking (booking_id),
  CONSTRAINT fk_fs_fi FOREIGN KEY (instance_id) REFERENCES flight_instance(instance_id),
  CONSTRAINT fk_fs_st FOREIGN KEY (seat_id)     REFERENCES seat(seat_id)
) ENGINE=InnoDB;

CREATE TABLE booking_pax (
  booking_pax_id INT AUTO_INCREMENT PRIMARY KEY,
  booking_id INT NOT NULL, passenger_id INT NOT NULL, seat_id INT NOT NULL,
  fare_code VARCHAR(2) NOT NULL, fare_amount DECIMAL(12,2) NOT NULL,
  status ENUM('HELD','CONFIRMED','CANCELLED','EXPIRED') NOT NULL DEFAULT 'HELD',
  UNIQUE KEY uq_bp (booking_id, passenger_id),
  CONSTRAINT fk_bp_bk FOREIGN KEY (booking_id)   REFERENCES booking(booking_id),
  CONSTRAINT fk_bp_px FOREIGN KEY (passenger_id) REFERENCES passenger(passenger_id)
) ENGINE=InnoDB;

CREATE TABLE ticket (
  ticket_id INT AUTO_INCREMENT PRIMARY KEY,
  ticket_no VARCHAR(20) NOT NULL UNIQUE, booking_pax_id INT NOT NULL UNIQUE,
  status ENUM('ISSUED','VOID') NOT NULL DEFAULT 'ISSUED',
  issued_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_tk_bp FOREIGN KEY (booking_pax_id) REFERENCES booking_pax(booking_pax_id)
) ENGINE=InnoDB;

CREATE TABLE payment_callback (                 /* PRIMARY KEY = idempotency key */
  payment_ref VARCHAR(40) PRIMARY KEY,
  booking_id INT NOT NULL, amount DECIMAL(12,2) NOT NULL,
  received_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

CREATE TABLE waitlist (
  waitlist_id INT AUTO_INCREMENT PRIMARY KEY,   /* join order = promotion order */
  instance_id INT NOT NULL, fare_code VARCHAR(2) NOT NULL,
  passenger_id INT NOT NULL, contact_email VARCHAR(100),
  status ENUM('WAITING','PROMOTED','CANCELLED','FAILED') NOT NULL DEFAULT 'WAITING',
  booking_id INT NULL, note VARCHAR(200) NULL,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  KEY ix_wl (instance_id, fare_code, status)
) ENGINE=InnoDB;

CREATE TABLE booking_history (
  history_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  booking_id INT NOT NULL, event_name VARCHAR(30) NOT NULL,
  old_status VARCHAR(12), new_status VARCHAR(12), details VARCHAR(300),
  logged_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, KEY ix_bh (booking_id)
) ENGINE=InnoDB;

CREATE TABLE event_outbox (
  event_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  aggregate_type VARCHAR(20) NOT NULL, aggregate_id INT NOT NULL,
  event_type VARCHAR(30) NOT NULL, payload JSON NULL,
  status ENUM('PENDING','SENT','DEAD') NOT NULL DEFAULT 'PENDING',
  attempts INT NOT NULL DEFAULT 0,
  next_attempt_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  last_error VARCHAR(200) NULL,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, sent_at DATETIME NULL,
  KEY ix_ob (status, next_attempt_at)
) ENGINE=InnoDB;

CREATE TABLE outbox_endpoint (id TINYINT PRIMARY KEY, is_up TINYINT NOT NULL) ENGINE=InnoDB;

CREATE TABLE exception_log (
  exc_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  source_name VARCHAR(60) NOT NULL, ref_id BIGINT, error_no INT, error_msg VARCHAR(500),
  logged_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

CREATE TABLE test_result (
  test_id INT AUTO_INCREMENT PRIMARY KEY, scenario VARCHAR(120), outcome VARCHAR(300)
) ENGINE=InnoDB;

/* ========================= 2. REFERENCE DATA ======================== */
INSERT INTO airport VALUES
 ('MAA','Chennai International','Chennai','India'),
 ('DEL','Indira Gandhi International','Delhi','India'),
 ('BLR','Kempegowda International','Bengaluru','India'),
 ('BOM','Chhatrapati Shivaji Maharaj','Mumbai','India');
INSERT INTO route(origin,dest,distance_km,base_fare) VALUES
 ('MAA','DEL',1760,6000),('MAA','BLR',290,3000),('DEL','MAA',1760,6000);
INSERT INTO aircraft(model,registration) VALUES ('A320-mini','VT-AAA'),('ATR-mini','VT-BBB');
/* aircraft 1: 4 business + 12 economy ; aircraft 2: 2 business + 3 economy */
INSERT INTO seat(aircraft_id,seat_no,cabin)
SELECT 1, CONCAT(r.n,l.c), 'BUSINESS' FROM (SELECT 1 n UNION ALL SELECT 2) r
  JOIN (SELECT 'A' c UNION ALL SELECT 'B') l ORDER BY r.n, l.c;
INSERT INTO seat(aircraft_id,seat_no,cabin)
SELECT 1, CONCAT(r.n,l.c), 'ECONOMY' FROM (SELECT 3 n UNION ALL SELECT 4 UNION ALL SELECT 5) r
  JOIN (SELECT 'A' c UNION ALL SELECT 'B' UNION ALL SELECT 'C' UNION ALL SELECT 'D') l ORDER BY r.n, l.c;
INSERT INTO seat(aircraft_id,seat_no,cabin) VALUES
 (2,'1A','BUSINESS'),(2,'1B','BUSINESS'),(2,'2A','ECONOMY'),(2,'2B','ECONOMY'),(2,'2C','ECONOMY');
INSERT INTO flight(flight_no,route_id,dep_time,arr_time,aircraft_id) VALUES
 ('AR101',1,'06:30:00','09:15:00',1),
 ('AR103',1,'14:00:00','16:45:00',1),
 ('AR202',2,'08:00:00','09:00:00',2);
INSERT INTO fare_class VALUES
 ('J','BUSINESS','Business Flex',3.00),
 ('Y','ECONOMY','Economy Flex',1.50),
 ('L','ECONOMY','Economy Saver',1.00);
INSERT INTO fare_rule(rule_name,min_days,max_days,min_load,max_load,multiplier) VALUES
 ('Early bird (60+ days)',60,NULL,NULL,NULL,0.850),
 ('Last minute (0-14 days)',0,14,NULL,NULL,1.250),
 ('Load 50-75%',NULL,NULL,50,75,1.150),
 ('Load 75%+',NULL,NULL,75,101,1.400);
INSERT INTO outbox_endpoint VALUES (1,1);

/* ===================== 3. HELPERS, FUNCTIONS ======================== */
DELIMITER $$

CREATE PROCEDURE sp_log_error(IN p_source VARCHAR(60), IN p_ref BIGINT, IN p_errno INT, IN p_msg VARCHAR(500))
BEGIN
  INSERT INTO exception_log(source_name, ref_id, error_no, error_msg) VALUES (p_source, p_ref, p_errno, p_msg);
END$$

CREATE PROCEDURE sp_log_history(IN p_booking INT, IN p_event VARCHAR(30), IN p_old VARCHAR(12),
                                IN p_new VARCHAR(12), IN p_details VARCHAR(300))
BEGIN
  INSERT INTO booking_history(booking_id, event_name, old_status, new_status, details)
  VALUES (p_booking, p_event, p_old, p_new, p_details);
END$$

CREATE PROCEDURE sp_emit_event(IN p_type VARCHAR(20), IN p_id INT, IN p_event VARCHAR(30), IN p_payload JSON)
BEGIN
  INSERT INTO event_outbox(aggregate_type, aggregate_id, event_type, payload)
  VALUES (p_type, p_id, p_event, p_payload);
END$$

/* ---------------------------- PKG_FARE_RULES ---------------------- */
CREATE FUNCTION fn_dynamic_fare(p_instance INT, p_fare VARCHAR(2)) RETURNS DECIMAL(12,2)
READS SQL DATA
BEGIN
  DECLARE v_base DECIMAL(12,2) DEFAULT NULL;
  DECLARE v_mult DECIMAL(6,3) DEFAULT 1;
  DECLARE v_total INT DEFAULT 0;
  DECLARE v_sold INT DEFAULT 0;
  DECLARE v_load DECIMAL(6,2) DEFAULT 0;
  DECLARE v_days INT DEFAULT 0;
  DECLARE v_rule DOUBLE DEFAULT 1;

  SELECT base_fare INTO v_base FROM inventory WHERE instance_id = p_instance AND fare_code = p_fare;
  IF v_base IS NULL THEN RETURN NULL; END IF;
  SELECT multiplier INTO v_mult FROM fare_class WHERE fare_code = p_fare;
  SELECT COALESCE(SUM(seats_total),0), COALESCE(SUM(seats_total - seats_available),0)
    INTO v_total, v_sold FROM inventory WHERE instance_id = p_instance;
  SET v_load = IF(v_total = 0, 0, 100 * v_sold / v_total);
  SELECT DATEDIFF(flight_date, CURDATE()) INTO v_days FROM flight_instance WHERE instance_id = p_instance;
  SELECT COALESCE(EXP(SUM(LN(multiplier))), 1) INTO v_rule
    FROM fare_rule
   WHERE active = 1
     AND (min_days IS NULL OR v_days >= min_days) AND (max_days IS NULL OR v_days <= max_days)
     AND (min_load IS NULL OR v_load >= min_load) AND (max_load IS NULL OR v_load < max_load);
  RETURN ROUND(v_base * v_mult * v_rule, 2);
END$$

CREATE PROCEDURE pkg_fare_rules_quote(IN p_instance INT)
BEGIN
  SELECT i.fare_code, fc.name, i.seats_available, i.base_fare,
         fn_dynamic_fare(i.instance_id, i.fare_code) AS dynamic_fare
    FROM inventory i JOIN fare_class fc ON fc.fare_code = i.fare_code
   WHERE i.instance_id = p_instance ORDER BY i.fare_code;
END$$

/* ------------------------- PKG_SEAT_INVENTORY --------------------- */
CREATE PROCEDURE pkg_seat_inventory_open_flight(IN p_flight INT, IN p_date DATE,
                                                OUT p_instance INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_dep TIME; DECLARE v_arr TIME; DECLARE v_ac INT; DECLARE v_fare DECIMAL(12,2);
  DECLARE v_biz INT DEFAULT 0; DECLARE v_eco INT DEFAULT 0; DECLARE v_y INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('OPEN_FLIGHT', p_flight, v_errno, v_msg);
    COMMIT;
    SET p_instance = NULL; SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  SET p_instance = NULL;
  START TRANSACTION;
  SELECT f.dep_time, f.arr_time, f.aircraft_id, r.base_fare INTO v_dep, v_arr, v_ac, v_fare
    FROM flight f JOIN route r ON r.route_id = f.route_id WHERE f.flight_id = p_flight;
  IF v_ac IS NULL THEN SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Flight not found'; END IF;

  INSERT INTO flight_instance(flight_id, flight_date, dep_ts, arr_ts, aircraft_id)
  VALUES (p_flight, p_date, TIMESTAMP(p_date, v_dep),
          IF(v_arr > v_dep, TIMESTAMP(p_date, v_arr), TIMESTAMP(DATE_ADD(p_date, INTERVAL 1 DAY), v_arr)), v_ac);
  SET p_instance = LAST_INSERT_ID();

  INSERT INTO flight_seat(instance_id, seat_id, seat_no, cabin)
  SELECT p_instance, seat_id, seat_no, cabin FROM seat WHERE aircraft_id = v_ac ORDER BY seat_id;

  SELECT COALESCE(SUM(cabin='BUSINESS'),0), COALESCE(SUM(cabin='ECONOMY'),0)
    INTO v_biz, v_eco FROM seat WHERE aircraft_id = v_ac;
  SET v_y = FLOOR(v_eco * 0.4);
  IF v_biz > 0 THEN
    INSERT INTO inventory(instance_id, fare_code, seats_total, seats_available, base_fare)
    VALUES (p_instance, 'J', v_biz, v_biz, v_fare);
  END IF;
  IF v_y > 0 THEN
    INSERT INTO inventory(instance_id, fare_code, seats_total, seats_available, base_fare)
    VALUES (p_instance, 'Y', v_y, v_y, v_fare);
  END IF;
  IF v_eco - v_y > 0 THEN
    INSERT INTO inventory(instance_id, fare_code, seats_total, seats_available, base_fare)
    VALUES (p_instance, 'L', v_eco - v_y, v_eco - v_y, v_fare);
  END IF;
  COMMIT;
  SET p_status = 'SUCCESS: flight opened for sale';
END$$

/* internal: reserve ONE seat. Lock order is always inventory row -> seat row. */
CREATE PROCEDURE sp_hold_one_seat(IN p_booking INT, IN p_instance INT, IN p_fare VARCHAR(2),
                                  IN p_seat_no VARCHAR(4), IN p_pax INT, IN p_expires DATETIME,
                                  OUT p_seat_id INT, OUT p_amount DECIMAL(12,2))
BEGIN
  DECLARE v_avail INT DEFAULT NULL;
  DECLARE v_cabin VARCHAR(10) DEFAULT NULL;
  DECLARE v_status VARCHAR(10) DEFAULT NULL;

  SET p_seat_id = NULL;
  SELECT seats_available INTO v_avail FROM inventory
   WHERE instance_id = p_instance AND fare_code = p_fare FOR UPDATE;
  IF v_avail IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Fare class is not offered on this flight';
  END IF;
  IF v_avail <= 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No inventory left in this fare class';
  END IF;
  SELECT cabin INTO v_cabin FROM fare_class WHERE fare_code = p_fare;

  IF p_seat_no IS NULL THEN
    SELECT seat_id INTO p_seat_id FROM flight_seat
     WHERE instance_id = p_instance AND status = 'AVAILABLE' AND cabin = v_cabin
     ORDER BY seat_id LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF p_seat_id IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No free seat left in this cabin';
    END IF;
  ELSE
    SELECT seat_id, status INTO p_seat_id, v_status FROM flight_seat
     WHERE instance_id = p_instance AND seat_no = p_seat_no AND cabin = v_cabin FOR UPDATE;
    IF p_seat_id IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seat does not exist in the cabin of this fare class';
    END IF;
    IF v_status <> 'AVAILABLE' THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seat is no longer available';
    END IF;
  END IF;

  SET p_amount = fn_dynamic_fare(p_instance, p_fare);      /* price BEFORE this seat is taken */
  UPDATE flight_seat SET status = 'HELD', booking_id = p_booking, hold_expires_at = p_expires
   WHERE instance_id = p_instance AND seat_id = p_seat_id;
  UPDATE inventory SET seats_available = seats_available - 1
   WHERE instance_id = p_instance AND fare_code = p_fare;
  INSERT INTO booking_pax(booking_id, passenger_id, seat_id, fare_code, fare_amount, status)
  VALUES (p_booking, p_pax, p_seat_id, p_fare, p_amount, 'HELD');
END$$

/* internal: give seats + inventory back exactly once (only HELD/CONFIRMED rows count) */
CREATE PROCEDURE sp_release_booking(IN p_booking INT, IN p_pax_status VARCHAR(12), IN p_booking_status VARCHAR(12))
BEGIN
  DECLARE v_instance INT;
  SELECT instance_id INTO v_instance FROM booking WHERE booking_id = p_booking;
  UPDATE inventory i
    JOIN (SELECT fare_code, COUNT(*) AS c FROM booking_pax
           WHERE booking_id = p_booking AND status IN ('HELD','CONFIRMED') GROUP BY fare_code) x
      ON x.fare_code = i.fare_code
     SET i.seats_available = i.seats_available + x.c
   WHERE i.instance_id = v_instance;
  UPDATE flight_seat SET status = 'AVAILABLE', booking_id = NULL, hold_expires_at = NULL
   WHERE instance_id = v_instance AND booking_id = p_booking;
  UPDATE ticket t JOIN booking_pax bp ON bp.booking_pax_id = t.booking_pax_id
     SET t.status = 'VOID' WHERE bp.booking_id = p_booking AND t.status = 'ISSUED';
  UPDATE booking_pax SET status = p_pax_status
   WHERE booking_id = p_booking AND status IN ('HELD','CONFIRMED');
  UPDATE booking SET status = p_booking_status, hold_expires_at = NULL WHERE booking_id = p_booking;
END$$

/* ------------------------ PKG_BOOKING_ENGINE ---------------------- */
/* internal core (no transaction): used by create_hold and waitlist promotion.
   Group booking = JSON array; p_allow_partial 0 = all-or-nothing, 1 = keep what works */
CREATE PROCEDURE sp_create_hold_core(IN p_instance INT, IN p_fare VARCHAR(2), IN p_email VARCHAR(100),
    IN p_passengers JSON, IN p_minutes INT, IN p_allow_partial TINYINT,
    OUT p_booking_id INT, OUT p_held INT, OUT p_failed INT)
BEGIN
  DECLARE v_i INT DEFAULT 0;
  DECLARE v_n INT DEFAULT 0;
  DECLARE v_exp DATETIME;
  DECLARE v_fstat VARCHAR(12) DEFAULT NULL;
  DECLARE v_dep DATETIME;
  DECLARE v_pid INT; DECLARE v_fn VARCHAR(40); DECLARE v_ln VARCHAR(40);
  DECLARE v_pp VARCHAR(20); DECLARE v_dob DATE; DECLARE v_seat_no VARCHAR(4);
  DECLARE v_seat INT; DECLARE v_amt DECIMAL(12,2); DECLARE v_total DECIMAL(12,2) DEFAULT 0;
  DECLARE v_dups INT DEFAULT 0; DECLARE v_errno INT DEFAULT 0; DECLARE v_msg VARCHAR(500);

  SET p_booking_id = NULL; SET p_held = 0; SET p_failed = 0;
  IF p_passengers IS NULL OR JSON_TYPE(p_passengers) <> 'ARRAY' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Passengers must be a JSON array';
  END IF;
  SET v_n = JSON_LENGTH(p_passengers);
  IF v_n < 1 OR v_n > 9 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Group size must be between 1 and 9';
  END IF;
  SELECT status, dep_ts INTO v_fstat, v_dep FROM flight_instance WHERE instance_id = p_instance;
  IF v_fstat IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Flight not found';
  END IF;
  IF v_fstat <> 'SCHEDULED' OR v_dep <= NOW() THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Flight is not open for booking';
  END IF;

  SET v_exp = DATE_ADD(NOW(), INTERVAL p_minutes MINUTE);
  INSERT INTO booking(instance_id, contact_email, status, hold_expires_at, group_size)
  VALUES (p_instance, p_email, 'HELD', v_exp, v_n);
  SET p_booking_id = LAST_INSERT_ID();

  WHILE v_i < v_n DO
    BEGIN
      DECLARE EXIT HANDLER FOR SQLEXCEPTION
      BEGIN
        IF p_allow_partial = 1 THEN
          GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
          CALL sp_log_error('GROUP_HOLD', p_booking_id, v_errno, v_msg);
          SET p_failed = p_failed + 1;
        ELSE
          RESIGNAL;
        END IF;
      END;

      SET v_pid     = CAST(JSON_UNQUOTE(JSON_EXTRACT(p_passengers, CONCAT('$[', v_i, '].passenger_id'))) AS UNSIGNED);
      SET v_fn      = JSON_UNQUOTE(JSON_EXTRACT(p_passengers, CONCAT('$[', v_i, '].first_name')));
      SET v_ln      = JSON_UNQUOTE(JSON_EXTRACT(p_passengers, CONCAT('$[', v_i, '].last_name')));
      SET v_pp      = JSON_UNQUOTE(JSON_EXTRACT(p_passengers, CONCAT('$[', v_i, '].passport_no')));
      SET v_dob     = JSON_UNQUOTE(JSON_EXTRACT(p_passengers, CONCAT('$[', v_i, '].dob')));
      SET v_seat_no = JSON_UNQUOTE(JSON_EXTRACT(p_passengers, CONCAT('$[', v_i, '].seat_no')));

      IF v_pid IS NULL THEN
        IF v_fn IS NULL OR v_ln IS NULL OR v_pp IS NULL THEN
          SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Passenger needs first_name, last_name and passport_no';
        END IF;
        INSERT INTO passenger(first_name, last_name, dob, passport_no) VALUES (v_fn, v_ln, v_dob, v_pp)
        ON DUPLICATE KEY UPDATE passenger_id = LAST_INSERT_ID(passenger_id);
        SET v_pid = LAST_INSERT_ID();
      END IF;

      SELECT COUNT(*) INTO v_dups FROM booking_pax bp JOIN booking b ON b.booking_id = bp.booking_id
       WHERE bp.passenger_id = v_pid AND b.instance_id = p_instance AND bp.status IN ('HELD','CONFIRMED');
      IF v_dups > 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Passenger already holds a seat on this flight';
      END IF;

      CALL sp_hold_one_seat(p_booking_id, p_instance, p_fare, v_seat_no, v_pid, v_exp, v_seat, v_amt);
      SET v_total = v_total + v_amt;
      SET p_held = p_held + 1;
    END;
    SET v_i = v_i + 1;
  END WHILE;

  IF p_held = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'No seat could be held for this request';
  END IF;
  UPDATE booking SET total_amount = v_total, group_size = p_held,
                     pnr = CONCAT('AR', LPAD(p_booking_id, 5, '0'))
   WHERE booking_id = p_booking_id;
  CALL sp_log_history(p_booking_id, 'HELD', NULL, 'HELD', CONCAT(p_held, ' seat(s) held, fare ', p_fare));
  CALL sp_emit_event('BOOKING', p_booking_id, 'BOOKING_HELD',
                     JSON_OBJECT('booking_id', p_booking_id, 'seats', p_held, 'total', v_total));
END$$

CREATE PROCEDURE pkg_booking_engine_create_hold(
  IN p_instance INT, IN p_fare VARCHAR(2), IN p_email VARCHAR(100), IN p_passengers JSON,
  IN p_minutes INT, IN p_allow_partial TINYINT, IN p_debug_sleep INT,
  OUT p_booking_id INT, OUT p_pnr VARCHAR(10), OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_held INT DEFAULT 0;
  DECLARE v_failed INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('CREATE_HOLD', p_instance, v_errno, v_msg);
    COMMIT;
    SET p_booking_id = NULL; SET p_pnr = NULL;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  SET p_booking_id = NULL; SET p_pnr = NULL;
  START TRANSACTION;
  CALL sp_create_hold_core(p_instance, p_fare, p_email, p_passengers, p_minutes, p_allow_partial,
                           p_booking_id, v_held, v_failed);
  IF p_debug_sleep > 0 THEN DO SLEEP(p_debug_sleep); END IF;   /* lets you race two sessions */
  COMMIT;
  SELECT pnr INTO p_pnr FROM booking WHERE booking_id = p_booking_id;
  IF v_failed = 0 THEN
    SET p_status = CONCAT('SUCCESS: ', v_held, ' seat(s) held, PNR ', p_pnr);
  ELSE
    SET p_status = CONCAT('PARTIAL: ', v_held, ' held, ', v_failed, ' failed, PNR ', p_pnr);
  END IF;
END$$

CREATE PROCEDURE pkg_booking_engine_confirm_payment(
  IN p_booking INT, IN p_payment_ref VARCHAR(40), IN p_amount DECIMAL(12,2), OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_prev INT DEFAULT NULL;
  DECLARE v_status VARCHAR(12) DEFAULT NULL;
  DECLARE v_exp DATETIME;
  DECLARE v_total DECIMAL(12,2);
  DECLARE v_text VARCHAR(120);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    IF v_errno = 1062 THEN
      SET p_status = 'IDEMPOTENT: duplicate payment callback ignored';
    ELSE
      CALL sp_log_error('CONFIRM_PAYMENT', p_booking, v_errno, v_msg);
      COMMIT;
      SET p_status = CONCAT('FAILED: ', v_msg);
    END IF;
  END;

  START TRANSACTION;
  SELECT booking_id INTO v_prev FROM payment_callback WHERE payment_ref = p_payment_ref;
  IF v_prev IS NOT NULL THEN
    COMMIT;
    SET p_status = 'IDEMPOTENT: payment callback already processed - nothing changed';
  ELSE
    SELECT status, hold_expires_at, total_amount INTO v_status, v_exp, v_total
      FROM booking WHERE booking_id = p_booking FOR UPDATE;
    IF v_status IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Booking not found';
    END IF;
    IF v_status <> 'HELD' THEN
      SET v_text = CONCAT('Booking is not payable (status ', v_status, ')');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
    END IF;
    IF v_exp < NOW() THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Hold has expired';
    END IF;
    IF p_amount <> v_total THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Amount does not match the booking total';
    END IF;

    INSERT INTO payment_callback(payment_ref, booking_id, amount) VALUES (p_payment_ref, p_booking, p_amount);
    UPDATE flight_seat SET status = 'BOOKED', hold_expires_at = NULL WHERE booking_id = p_booking;
    UPDATE booking_pax SET status = 'CONFIRMED' WHERE booking_id = p_booking AND status = 'HELD';
    INSERT INTO ticket(ticket_no, booking_pax_id)
    SELECT CONCAT('176', LPAD(booking_pax_id, 9, '0')), booking_pax_id
      FROM booking_pax WHERE booking_id = p_booking AND status = 'CONFIRMED';
    UPDATE booking SET status = 'CONFIRMED', hold_expires_at = NULL WHERE booking_id = p_booking;
    CALL sp_log_history(p_booking, 'CONFIRMED', 'HELD', 'CONFIRMED', CONCAT('payment ', p_payment_ref));
    CALL sp_emit_event('BOOKING', p_booking, 'BOOKING_CONFIRMED',
                       JSON_OBJECT('booking_id', p_booking, 'payment_ref', p_payment_ref));
    COMMIT;
    SET p_status = 'SUCCESS: booking confirmed and tickets issued';
  END IF;
END$$

CREATE PROCEDURE pkg_booking_engine_cancel_booking(IN p_booking INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_bstat VARCHAR(12) DEFAULT NULL;
  DECLARE v_inst INT; DECLARE v_dep DATETIME; DECLARE v_prom INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('CANCEL_BOOKING', p_booking, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  SELECT status, instance_id INTO v_bstat, v_inst FROM booking WHERE booking_id = p_booking FOR UPDATE;
  IF v_bstat IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Booking not found';
  END IF;
  IF v_bstat = 'CANCELLED' THEN
    COMMIT;
    SET p_status = 'IDEMPOTENT: booking already cancelled - inventory not restored again';
  ELSEIF v_bstat = 'EXPIRED' THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'An expired booking cannot be cancelled';
  ELSE
    SELECT dep_ts INTO v_dep FROM flight_instance WHERE instance_id = v_inst;
    IF v_dep <= NOW() THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Flight has already departed';
    END IF;
    CALL sp_release_booking(p_booking, 'CANCELLED', 'CANCELLED');
    CALL sp_log_history(p_booking, 'CANCELLED', v_bstat, 'CANCELLED', 'Cancelled by customer');
    CALL sp_emit_event('BOOKING', p_booking, 'BOOKING_CANCELLED', JSON_OBJECT('booking_id', p_booking));
    CALL sp_waitlist_promote_core(v_inst, v_prom);
    COMMIT;
    SET p_status = CONCAT('SUCCESS: booking cancelled, ', v_prom, ' waitlist passenger(s) promoted');
  END IF;
END$$

/* ----------------------- JOB_EXPIRE_HOLDS ------------------------- */
CREATE PROCEDURE pkg_booking_engine_expire_holds(OUT p_expired INT)
BEGIN
  DECLARE v_id INT; DECLARE v_prev INT DEFAULT 0;
  DECLARE v_inst INT; DECLARE v_ok INT DEFAULT 0; DECLARE v_prom INT DEFAULT 0;
  DECLARE v_errno INT DEFAULT 0; DECLARE v_msg VARCHAR(500);
  SET p_expired = 0;
  expire_loop: LOOP
    SET v_id = NULL;
    SELECT MIN(booking_id) INTO v_id FROM booking
     WHERE status = 'HELD' AND hold_expires_at < NOW() AND booking_id > v_prev;
    IF v_id IS NULL THEN LEAVE expire_loop; END IF;
    SET v_prev = v_id;
    BEGIN
      DECLARE EXIT HANDLER FOR SQLEXCEPTION
      BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        CALL sp_log_error('EXPIRE_HOLDS', v_id, v_errno, v_msg);
        COMMIT;
      END;
      START TRANSACTION;
      SELECT instance_id INTO v_inst FROM booking WHERE booking_id = v_id FOR UPDATE;
      SELECT COUNT(*) INTO v_ok FROM booking
       WHERE booking_id = v_id AND status = 'HELD' AND hold_expires_at < NOW();
      IF v_ok = 1 THEN
        CALL sp_release_booking(v_id, 'EXPIRED', 'EXPIRED');
        CALL sp_log_history(v_id, 'EXPIRED', 'HELD', 'EXPIRED', 'Unpaid hold expired');
        CALL sp_emit_event('BOOKING', v_id, 'BOOKING_EXPIRED', JSON_OBJECT('booking_id', v_id));
        CALL sp_waitlist_promote_core(v_inst, v_prom);
        SET p_expired = p_expired + 1;
      END IF;
      COMMIT;
    END;
  END LOOP;
END$$

/* --------------------------- PKG_WAITLIST ------------------------- */
/* Deterministic: per fare class, the LOWEST waitlist_id that is WAITING goes first */
CREATE PROCEDURE sp_waitlist_promote_core(IN p_instance INT, OUT p_promoted INT)
BEGIN
  DECLARE v_fare VARCHAR(2); DECLARE v_prev VARCHAR(2) DEFAULT '';
  DECLARE v_wl INT; DECLARE v_avail INT; DECLARE v_pid INT; DECLARE v_email VARCHAR(100);
  DECLARE v_bk INT; DECLARE v_held INT; DECLARE v_failed INT;
  DECLARE v_errno INT DEFAULT 0; DECLARE v_msg VARCHAR(500);
  SET p_promoted = 0;
  fare_loop: LOOP
    SET v_fare = NULL;
    SELECT MIN(fare_code) INTO v_fare FROM inventory WHERE instance_id = p_instance AND fare_code > v_prev;
    IF v_fare IS NULL THEN LEAVE fare_loop; END IF;
    SET v_prev = v_fare;
    seat_loop: LOOP
      SET v_wl = NULL; SET v_avail = 0;
      SELECT seats_available INTO v_avail FROM inventory
       WHERE instance_id = p_instance AND fare_code = v_fare FOR UPDATE;
      IF v_avail <= 0 THEN LEAVE seat_loop; END IF;
      SELECT MIN(waitlist_id) INTO v_wl FROM waitlist
       WHERE instance_id = p_instance AND fare_code = v_fare AND status = 'WAITING';
      IF v_wl IS NULL THEN LEAVE seat_loop; END IF;
      SELECT passenger_id, contact_email INTO v_pid, v_email FROM waitlist WHERE waitlist_id = v_wl FOR UPDATE;
      SAVEPOINT sp_promote;
      BEGIN
        DECLARE EXIT HANDLER FOR SQLEXCEPTION
        BEGIN
          GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
          ROLLBACK TO SAVEPOINT sp_promote;
          UPDATE waitlist SET status = 'FAILED', note = LEFT(v_msg, 200) WHERE waitlist_id = v_wl;
          CALL sp_log_error('WAITLIST_PROMOTE', v_wl, v_errno, v_msg);
        END;
        CALL sp_create_hold_core(p_instance, v_fare, v_email,
                                 JSON_ARRAY(JSON_OBJECT('passenger_id', v_pid)), 30, 0, v_bk, v_held, v_failed);
        UPDATE waitlist SET status = 'PROMOTED', booking_id = v_bk WHERE waitlist_id = v_wl;
        CALL sp_emit_event('WAITLIST', v_wl, 'WAITLIST_PROMOTED',
                           JSON_OBJECT('waitlist_id', v_wl, 'booking_id', v_bk));
        SET p_promoted = p_promoted + 1;
      END;
    END LOOP seat_loop;
  END LOOP fare_loop;
END$$

CREATE PROCEDURE pkg_waitlist_join(IN p_instance INT, IN p_fare VARCHAR(2), IN p_first VARCHAR(40),
    IN p_last VARCHAR(40), IN p_passport VARCHAR(20), IN p_email VARCHAR(100),
    OUT p_waitlist_id INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_avail INT DEFAULT NULL; DECLARE v_pid INT; DECLARE v_dup INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('WAITLIST_JOIN', p_instance, v_errno, v_msg);
    COMMIT;
    SET p_waitlist_id = NULL; SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  SET p_waitlist_id = NULL;
  START TRANSACTION;
  SELECT seats_available INTO v_avail FROM inventory
   WHERE instance_id = p_instance AND fare_code = p_fare FOR UPDATE;
  IF v_avail IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Fare class is not offered on this flight';
  END IF;
  IF v_avail > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seats are available - book directly instead';
  END IF;
  INSERT INTO passenger(first_name, last_name, passport_no) VALUES (p_first, p_last, p_passport)
  ON DUPLICATE KEY UPDATE passenger_id = LAST_INSERT_ID(passenger_id);
  SET v_pid = LAST_INSERT_ID();
  SELECT COUNT(*) INTO v_dup FROM waitlist
   WHERE instance_id = p_instance AND fare_code = p_fare AND passenger_id = v_pid AND status = 'WAITING';
  IF v_dup > 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Passenger is already on this waitlist';
  END IF;
  INSERT INTO waitlist(instance_id, fare_code, passenger_id, contact_email)
  VALUES (p_instance, p_fare, v_pid, p_email);
  SET p_waitlist_id = LAST_INSERT_ID();
  COMMIT;
  SET p_status = 'SUCCESS: added to waitlist';
END$$

CREATE PROCEDURE pkg_waitlist_promote(IN p_instance INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_prom INT DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('WAITLIST_PROMOTE_ALL', p_instance, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  CALL sp_waitlist_promote_core(p_instance, v_prom);
  COMMIT;
  SET p_status = CONCAT('SUCCESS: ', v_prom, ' passenger(s) promoted');
END$$

/* ------------------------ PKG_FLIGHT_SEARCH ----------------------- */
/* result-set procedure (ref cursor equivalent) with ALLOW-LISTED dynamic SQL:
   the sort column is mapped through CASE, every value is a bound parameter */
CREATE PROCEDURE pkg_flight_search_search(IN p_origin CHAR(3), IN p_dest CHAR(3), IN p_date DATE,
    IN p_min_seats INT, IN p_max_fare DECIMAL(12,2), IN p_sort VARCHAR(100), IN p_dir VARCHAR(10))
BEGIN
  DECLARE v_col VARCHAR(20) DEFAULT NULL;
  DECLARE v_dir VARCHAR(4) DEFAULT NULL;
  DECLARE v_msg VARCHAR(500);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
    SELECT CONCAT('FAILED: ', v_msg) AS error_message;
  END;

  SET v_col = CASE LOWER(p_sort) WHEN 'departure' THEN 'dep_ts' WHEN 'fare' THEN 'lowest_fare'
                                 WHEN 'seats' THEN 'seats_left' WHEN 'flight' THEN 'flight_no' ELSE NULL END;
  IF v_col IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Sort column not allowed (use departure, fare, seats or flight)';
  END IF;
  SET v_dir = CASE UPPER(p_dir) WHEN 'ASC' THEN 'ASC' WHEN 'DESC' THEN 'DESC' ELSE NULL END;
  IF v_dir IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Sort direction must be ASC or DESC';
  END IF;

  SET @sql = CONCAT(
    'SELECT x.instance_id, x.flight_no, x.origin, x.dest, x.dep_ts, x.arr_ts, x.seats_left, x.lowest_fare ',
    'FROM (SELECT fi.instance_id, f.flight_no, r.origin, r.dest, fi.dep_ts, fi.arr_ts, ',
    '  (SELECT COALESCE(SUM(i.seats_available),0) FROM inventory i WHERE i.instance_id = fi.instance_id) AS seats_left, ',
    '  (SELECT MIN(fn_dynamic_fare(i.instance_id, i.fare_code)) FROM inventory i ',
    '    WHERE i.instance_id = fi.instance_id AND i.seats_available > 0) AS lowest_fare ',
    ' FROM flight_instance fi JOIN flight f ON f.flight_id = fi.flight_id JOIN route r ON r.route_id = f.route_id ',
    ' WHERE r.origin = ? AND r.dest = ? AND fi.flight_date = ? AND fi.status = ''SCHEDULED'' AND fi.dep_ts > NOW()) x ',
    'WHERE x.seats_left >= ? AND (? IS NULL OR x.lowest_fare <= ?) ',
    'ORDER BY x.', v_col, ' ', v_dir, ', x.flight_no');
  SET @p_o = p_origin; SET @p_d = p_dest; SET @p_dt = p_date;
  SET @p_min = COALESCE(p_min_seats, 1); SET @p_max = p_max_fare;
  PREPARE stmt FROM @sql;
  EXECUTE stmt USING @p_o, @p_d, @p_dt, @p_min, @p_max, @p_max;
  DEALLOCATE PREPARE stmt;
END$$

/* ----------------------- OUTBOX RETRY WORKER ---------------------- */
CREATE PROCEDURE pkg_outbox_process(IN p_batch INT, OUT p_sent INT, OUT p_retry INT, OUT p_dead INT)
BEGIN
  DECLARE v_n INT DEFAULT 0;
  DECLARE v_ev BIGINT; DECLARE v_att INT DEFAULT 0; DECLARE v_up TINYINT DEFAULT 1;
  SET p_sent = 0; SET p_retry = 0; SET p_dead = 0;
  WHILE v_n < p_batch DO
    SET v_n = v_n + 1;
    SET v_ev = NULL;
    START TRANSACTION;
    SELECT event_id, attempts INTO v_ev, v_att FROM event_outbox
     WHERE status = 'PENDING' AND next_attempt_at <= NOW()
     ORDER BY event_id LIMIT 1 FOR UPDATE SKIP LOCKED;       /* queue-style claim */
    IF v_ev IS NULL THEN
      COMMIT;
      SET v_n = p_batch;
    ELSE
      SELECT is_up INTO v_up FROM outbox_endpoint WHERE id = 1;   /* simulated downstream system */
      IF v_up = 1 THEN
        UPDATE event_outbox SET status = 'SENT', sent_at = NOW(), last_error = NULL, attempts = attempts + 1
         WHERE event_id = v_ev;
        SET p_sent = p_sent + 1;
      ELSEIF v_att + 1 >= 5 THEN
        UPDATE event_outbox SET status = 'DEAD', last_error = 'Endpoint down - retries exhausted',
               attempts = attempts + 1 WHERE event_id = v_ev;
        SET p_dead = p_dead + 1;
      ELSE
        UPDATE event_outbox SET next_attempt_at = DATE_ADD(NOW(), INTERVAL POW(2, attempts) MINUTE),
               last_error = 'Endpoint unavailable - will retry', attempts = attempts + 1
         WHERE event_id = v_ev;
        SET p_retry = p_retry + 1;
      END IF;
      COMMIT;
    END IF;
  END WHILE;
END$$

DELIMITER ;

/* ===================== 4. SCHEDULER (JOB_EXPIRE_HOLDS) =============== */
/* To switch the scheduler on (admin right needed): SET GLOBAL event_scheduler = ON; */
CREATE EVENT ev_expire_holds ON SCHEDULE EVERY 1 MINUTE
  DO CALL pkg_booking_engine_expire_holds(@job_expired);
CREATE EVENT ev_outbox_worker ON SCHEDULE EVERY 1 MINUTE
  DO CALL pkg_outbox_process(50, @job_sent, @job_retry, @job_dead);

/* ===================== 5. ANALYTIC VIEWS (load factor) =============== */
CREATE OR REPLACE VIEW v_flight_load_factor AS
SELECT fi.instance_id, f.flight_no, r.origin, r.dest, fi.flight_date,
       SUM(i.seats_total) AS seats_total,
       SUM(i.seats_total - i.seats_available) AS seats_sold,
       ROUND(100 * SUM(i.seats_total - i.seats_available) / NULLIF(SUM(i.seats_total),0), 2) AS load_factor_pct
  FROM flight_instance fi
  JOIN flight f ON f.flight_id = fi.flight_id
  JOIN route r  ON r.route_id  = f.route_id
  JOIN inventory i ON i.instance_id = fi.instance_id
 GROUP BY fi.instance_id, f.flight_no, r.origin, r.dest, fi.flight_date;

CREATE OR REPLACE VIEW v_load_factor_analytics AS
SELECT x.*,
       RANK() OVER (PARTITION BY x.flight_date ORDER BY x.load_factor_pct DESC) AS rank_that_day,
       ROUND(AVG(x.load_factor_pct) OVER (PARTITION BY x.origin, x.dest), 2)    AS route_avg_pct,
       ROUND(x.load_factor_pct - AVG(x.load_factor_pct) OVER (PARTITION BY x.origin, x.dest), 2) AS vs_route_avg
  FROM v_flight_load_factor x;

/* ===================== 6. VERIFICATION SCENARIOS ===================== */
SET @d_far  = DATE_ADD(CURDATE(), INTERVAL 20 DAY);
SET @d_near = DATE_ADD(CURDATE(), INTERVAL 5 DAY);

CALL pkg_seat_inventory_open_flight(1, @d_far,  @i1,  @s);
CALL pkg_seat_inventory_open_flight(2, @d_far,  @i1b, @s);
CALL pkg_seat_inventory_open_flight(3, @d_near, @i2,  @s);
INSERT INTO test_result(scenario,outcome) VALUES ('A0 Open 3 flights for sale', CONCAT('instances ',@i1,', ',@i1b,', ',@i2));

/* ---- A. search (opens result tabs) ---- */
CALL pkg_flight_search_search('MAA','DEL',@d_far,1,NULL,'fare','ASC');
CALL pkg_flight_search_search('MAA','DEL',@d_far,1,NULL,'fare; DROP TABLE booking','ASC');   /* injection attempt -> rejected */

/* ---- B. holds + seat conflict + group booking on flight AR101 ---- */
CALL pkg_booking_engine_create_hold(@i1,'L','arun@mail.com',
  CAST('[{"first_name":"Arun","last_name":"Kumar","dob":"1985-04-12","passport_no":"P1000001"}]' AS JSON),15,0,0,@b1,@pnr1,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('B1 Hold 1 seat, fare L, auto seat', @s);
CALL pkg_booking_engine_create_hold(@i1,'Y','meena@mail.com',
  CAST('[{"first_name":"Meena","last_name":"Iyer","passport_no":"P1000002","seat_no":"3C"}]' AS JSON),15,0,0,@b2,@pnr2,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('B2 Hold specific seat 3C, fare Y', @s);
CALL pkg_booking_engine_create_hold(@i1,'L','ravi@mail.com',
  CAST('[{"first_name":"Ravi","last_name":"S","passport_no":"P1000003","seat_no":"3C"}]' AS JSON),15,0,0,@bx,@px,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('B3 Same seat requested again', @s);

SET @grp = '[{"first_name":"G1","last_name":"Group","passport_no":"G001"},
             {"first_name":"G2","last_name":"Group","passport_no":"G002"},
             {"first_name":"G3","last_name":"Group","passport_no":"G003","seat_no":"3C"}]';
CALL pkg_booking_engine_create_hold(@i1,'L','group@mail.com',CAST(@grp AS JSON),15,0,0,@bg,@pg,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('B4 Group of 3, all-or-nothing, 3rd seat taken', @s);
INSERT INTO test_result(scenario,outcome) VALUES ('B5 Inventory after rollback (L should be 7)',
  (SELECT CONCAT('fare L seats_available = ', seats_available) FROM inventory WHERE instance_id=@i1 AND fare_code='L'));
CALL pkg_booking_engine_create_hold(@i1,'L','group@mail.com',CAST(@grp AS JSON),15,1,0,@bg2,@pg2,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('B6 Same group, partial mode', @s);
INSERT INTO test_result(scenario,outcome) VALUES ('B7 Inventory after partial (L should be 5)',
  (SELECT CONCAT('fare L seats_available = ', seats_available) FROM inventory WHERE instance_id=@i1 AND fare_code='L'));

/* ---- C. payment + duplicate callback ---- */
SET @amt1 = (SELECT total_amount FROM booking WHERE booking_id=@b1);
CALL pkg_booking_engine_confirm_payment(@b1,'PAY-0001',@amt1,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('C1 Confirm payment', @s);
CALL pkg_booking_engine_confirm_payment(@b1,'PAY-0001',@amt1,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('C2 Duplicate payment callback (same ref)', @s);
CALL pkg_booking_engine_confirm_payment(@b2,'PAY-0002',1.00,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('C3 Wrong amount', @s);
INSERT INTO test_result(scenario,outcome) VALUES ('C4 Tickets issued so far (expect 1)', (SELECT COUNT(*) FROM ticket));

/* ---- D. hold expiry ---- */
CALL pkg_booking_engine_create_hold(@i1,'J','divya@mail.com',
  CAST('[{"first_name":"Divya","last_name":"L","passport_no":"P1000004"}]' AS JSON),15,0,0,@b3,@pnr3,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('D1 Hold business seat', @s);
INSERT INTO test_result(scenario,outcome) VALUES ('D2 Business seats before expiry (expect 3)',
  (SELECT seats_available FROM inventory WHERE instance_id=@i1 AND fare_code='J'));
UPDATE booking SET hold_expires_at = DATE_SUB(NOW(), INTERVAL 1 MINUTE) WHERE booking_id = @b3;
CALL pkg_booking_engine_expire_holds(@exp);
INSERT INTO test_result(scenario,outcome) VALUES ('D3 Expiry job result',
  CONCAT(@exp, ' hold(s) expired; business seats now ', (SELECT seats_available FROM inventory WHERE instance_id=@i1 AND fare_code='J')));
CALL pkg_booking_engine_confirm_payment(@b3,'PAY-0003',(SELECT total_amount FROM booking WHERE booking_id=@b3),@s);
INSERT INTO test_result(scenario,outcome) VALUES ('D4 Pay for an expired hold', @s);

/* ---- E. cancellation replay ---- */
INSERT INTO test_result(scenario,outcome) VALUES ('E1 Fare L before cancel (expect 5)',
  (SELECT seats_available FROM inventory WHERE instance_id=@i1 AND fare_code='L'));
CALL pkg_booking_engine_cancel_booking(@b1,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('E2 Cancel confirmed booking', @s);
CALL pkg_booking_engine_cancel_booking(@b1,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('E3 Cancel again (replay)', @s);
INSERT INTO test_result(scenario,outcome) VALUES ('E4 Fare L after both (expect 6, restored once)',
  (SELECT seats_available FROM inventory WHERE instance_id=@i1 AND fare_code='L'));
INSERT INTO test_result(scenario,outcome) VALUES ('E5 Void tickets (expect 1)', (SELECT COUNT(*) FROM ticket WHERE status='VOID'));

/* ---- F. last seat race + waitlist on small aircraft (ATR, 3 economy seats) ---- */
CALL pkg_booking_engine_create_hold(@i2,'L','p10@mail.com',CAST('[{"first_name":"P10","last_name":"X","passport_no":"P10"}]' AS JSON),15,0,0,@ba,@pa,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F1 Saver seat #1', @s);
CALL pkg_booking_engine_create_hold(@i2,'L','p11@mail.com',CAST('[{"first_name":"P11","last_name":"X","passport_no":"P11"}]' AS JSON),15,0,0,@bb,@pb,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F2 Saver seat #2 (last saver seat)', @s);
CALL pkg_booking_engine_create_hold(@i2,'L','p12@mail.com',CAST('[{"first_name":"P12","last_name":"X","passport_no":"P12"}]' AS JSON),15,0,0,@bc,@pc,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F3 Third request for sold-out saver fare', @s);
CALL pkg_booking_engine_create_hold(@i2,'Y','p12@mail.com',CAST('[{"first_name":"P12","last_name":"X","passport_no":"P12","seat_no":"2A"}]' AS JSON),15,0,0,@bc,@pc,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F4 Flex fare, but seat 2A already held', @s);
CALL pkg_booking_engine_create_hold(@i2,'Y','p12@mail.com',CAST('[{"first_name":"P12","last_name":"X","passport_no":"P12","seat_no":"2C"}]' AS JSON),15,0,0,@bd,@pd,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F5 Flex fare, last economy seat 2C', @s);
CALL pkg_booking_engine_create_hold(@i2,'Y','p13@mail.com',CAST('[{"first_name":"P13","last_name":"X","passport_no":"P13"}]' AS JSON),15,0,0,@be,@pe,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F6 Anyone after the last seat', @s);
CALL pkg_booking_engine_confirm_payment(@ba,'PAY-F1',(SELECT total_amount FROM booking WHERE booking_id=@ba),@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F7 Confirm seat #1', @s);

CALL pkg_waitlist_join(@i2,'J','W','Early','W001','w1@mail.com',@w0,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F8 Join waitlist while business seats exist', @s);
CALL pkg_waitlist_join(@i2,'L','Wait','One','W101','w1@mail.com',@w1,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F9 Waitlist #1', @s);
CALL pkg_waitlist_join(@i2,'L','Wait','Two','W102','w2@mail.com',@w2,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F10 Waitlist #2', @s);

CALL pkg_booking_engine_cancel_booking(@ba,@s);
INSERT INTO test_result(scenario,outcome) VALUES ('F11 Cancel booking -> promotion', @s);
INSERT INTO test_result(scenario,outcome) VALUES ('F12 Waitlist states (#1 promoted, #2 waiting)',
  (SELECT GROUP_CONCAT(CONCAT('#',waitlist_id,'=',status) ORDER BY waitlist_id SEPARATOR ', ') FROM waitlist WHERE instance_id=@i2));
UPDATE booking SET hold_expires_at = DATE_SUB(NOW(), INTERVAL 1 MINUTE) WHERE booking_id = @bb;
CALL pkg_booking_engine_expire_holds(@exp);
INSERT INTO test_result(scenario,outcome) VALUES ('F13 Expiry frees a seat -> next in line promoted',
  (SELECT GROUP_CONCAT(CONCAT('#',waitlist_id,'=',status) ORDER BY waitlist_id SEPARATOR ', ') FROM waitlist WHERE instance_id=@i2));

/* ---- G. outbox with retry ---- */
INSERT INTO test_result(scenario,outcome) VALUES ('G1 Pending events before worker', (SELECT COUNT(*) FROM event_outbox WHERE status='PENDING'));
UPDATE outbox_endpoint SET is_up = 0 WHERE id = 1;
CALL pkg_outbox_process(200,@sent,@retry,@dead);
INSERT INTO test_result(scenario,outcome) VALUES ('G2 Worker while downstream is DOWN', CONCAT('sent=',@sent,' retry=',@retry,' dead=',@dead));
UPDATE outbox_endpoint SET is_up = 1 WHERE id = 1;
UPDATE event_outbox SET next_attempt_at = NOW() WHERE status = 'PENDING';
CALL pkg_outbox_process(200,@sent,@retry,@dead);
INSERT INTO test_result(scenario,outcome) VALUES ('G3 Worker after downstream is UP (retry works)', CONCAT('sent=',@sent,' retry=',@retry,' dead=',@dead));

/* ---- H. dynamic fare ---- */
INSERT INTO test_result(scenario,outcome) VALUES ('H1 Fare L, 20 days out, flight AR101',
  CONCAT((SELECT fn_dynamic_fare(@i1,'L')), '  (base 6000 x1.00, load rules may apply)'));
INSERT INTO test_result(scenario,outcome) VALUES ('H2 Fare L, 5 days out, ATR flight (last-minute x1.25 and load surcharge)',
  (SELECT fn_dynamic_fare(@i2,'L')));

/* ===================== 7. RESULTS ===================== */
SELECT test_id, scenario, outcome FROM test_result ORDER BY test_id;
CALL pkg_fare_rules_quote(@i1);
SELECT * FROM v_load_factor_analytics ORDER BY flight_date, rank_that_day;
SELECT * FROM inventory ORDER BY instance_id, fare_code;
SELECT instance_id, seat_no, cabin, status, booking_id FROM flight_seat WHERE instance_id IN (@i2) ORDER BY seat_id;
SELECT booking_id, pnr, status, total_amount, group_size FROM booking ORDER BY booking_id;
SELECT * FROM waitlist ORDER BY waitlist_id;
SELECT event_type, status, COUNT(*) AS events FROM event_outbox GROUP BY event_type, status ORDER BY event_type;
SELECT booking_id, event_name, old_status, new_status, details FROM booking_history ORDER BY history_id LIMIT 30;
SELECT * FROM exception_log ORDER BY exc_id;
