/*  Removes the load test database. Run in SSMS as sysadmin when the demo is over. */
USE master;
GO
IF DB_ID(N'cabi_loadtest') IS NOT NULL
BEGIN
    ALTER DATABASE cabi_loadtest SET SINGLE_USER WITH ROLLBACK IMMEDIATE;   -- disconnects any load sessions still running
    DROP DATABASE cabi_loadtest;
END
GO
