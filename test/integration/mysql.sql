-- A single case can run without the database creation test.
CREATE DATABASE IF NOT EXISTS test;

-- Test 1 drops the test database, so keep the procedure in a separate schema.
CREATE DATABASE silly_mysql_ci;
USE silly_mysql_ci;
DELIMITER //
CREATE PROCEDURE result_sets()
BEGIN
    SELECT 7 AS item_id;
    SELECT 'two' AS item_name, 2 AS quantity;
END//

CREATE PROCEDURE fail_after_result()
BEGIN
    SELECT 1 AS partial_row;
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'failed after first result';
END//
DELIMITER ;
