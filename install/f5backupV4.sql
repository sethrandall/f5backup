-- Description: Modifies DB Schema for the F5Backup Version 4.0 Upgrade
-- Author: JeffreyBartosiewicz
-- Date: 2026-12-30

-- Adds USERNAME, PASSWD, and IS_ENABLED columns to DEVICES table
ALTER TABLE DEVICES ADD COLUMN USERNAME VARCHAR(100);
ALTER TABLE DEVICES ADD COLUMN PASSWD VARCHAR(255);
ALTER TABLE DEVICES ADD COLUMN IS_ENABLED BOOLEAN;

-- Drop Backup_User table if it exists
DROP TABLE IF EXISTS Backup_User;

-- Drop CERTS_TEMP table if it exists
DROP TABLE IF EXISTS CERTS_TEMP;

