/*  SQL Server POC - load test database (for demoing the Grafana dashboard).
    Creates a separate database cabi_loadtest with 1 million fake orders. Touches no other database.
    Run in SSMS on the test instance as sysadmin. Takes about 1 minute. Uses about 400 MB on the data drive.
    Remove afterwards with 03-loadtest-cleanup.sql.
*/
USE master;
GO
IF DB_ID(N'cabi_loadtest') IS NULL
BEGIN
    CREATE DATABASE cabi_loadtest;
    ALTER DATABASE cabi_loadtest SET RECOVERY SIMPLE;      -- no log backups needed for a throwaway database
END
GO
USE cabi_loadtest;
GO
IF OBJECT_ID(N'dbo.Orders') IS NULL
BEGIN
    CREATE TABLE dbo.Orders (
        OrderId    int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Orders PRIMARY KEY,
        CustomerId int          NOT NULL,                  -- deliberately NOT indexed: lookups by customer scan the table
        OrderDate  datetime2(0) NOT NULL,
        Amount     decimal(10,2) NOT NULL,
        Status     tinyint      NOT NULL,
        Notes      char(200)    NOT NULL                   -- padding so scans read a realistic number of pages
    );
    ;WITH n AS (SELECT TOP (1000000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i
                FROM sys.all_objects a CROSS JOIN sys.all_objects b)
    INSERT dbo.Orders WITH (TABLOCK) (CustomerId, OrderDate, Amount, Status, Notes)
    SELECT ABS(CHECKSUM(NEWID())) % 50000,
           DATEADD(minute, -(ABS(CHECKSUM(NEWID())) % 525600), SYSDATETIME()),
           (ABS(CHECKSUM(NEWID())) % 100000) / 100.0,
           ABS(CHECKSUM(NEWID())) % 5,
           'load test row'
    FROM n;
END
GO
-- small separate table for the blocking / deadlock demos, so they never stall the main workload
IF OBJECT_ID(N'dbo.BlockDemo') IS NULL
BEGIN
    CREATE TABLE dbo.BlockDemo (Id int NOT NULL CONSTRAINT PK_BlockDemo PRIMARY KEY, Val int NOT NULL);
    INSERT dbo.BlockDemo (Id, Val) VALUES (1, 0), (2, 0), (3, 0);
END
GO
SELECT (SELECT COUNT(*) FROM dbo.Orders) AS orders,
       (SELECT CAST(SUM(reserved_page_count) * 8 / 1024.0 AS decimal(10,1)) FROM sys.dm_db_partition_stats
         WHERE object_id = OBJECT_ID(N'dbo.Orders')) AS size_mb;
GO
