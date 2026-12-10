/*  CABI SQL Server monitoring (Grafana POC) - read-only monitoring login.
    Run once on each SQL Server instance in the POC, as a sysadmin (SSMS, connected to master).
    Same idea as the Datadog agent's login: it can READ server state and msdb history, it cannot read or change data.

    1. Set the password below (same password on every instance keeps the setup simple; it goes in
       ~/.config/cabi/sql-monitor.env on kubernetes-master-01 only).
    2. The instance must allow SQL Server authentication (Mixed Mode). If a server is Windows-auth only,
       use an AD service account instead (see the AD block at the bottom) - no SQL login needed.
    3. Firewall: TCP 1433 (or the instance's port) from the Kubernetes nodes 10.10.4.0/24.

    Works on SQL Server 2012 and later. Re-running is safe.
*/
USE [master];
GO
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'cabi_monitor')
    CREATE LOGIN [cabi_monitor] WITH PASSWORD = N'CHANGE-ME-long-random-password', CHECK_POLICY = ON, CHECK_EXPIRATION = OFF, DEFAULT_DATABASE = [master];
GO
GRANT VIEW SERVER STATE      TO [cabi_monitor];   -- DMVs: waits, sessions, requests, perf counters, AG state, volumes
GRANT VIEW ANY DEFINITION    TO [cabi_monitor];   -- sys.master_files, sys.databases, AG catalog views
GRANT CONNECT SQL            TO [cabi_monitor];
GO
USE [msdb];
GO
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'cabi_monitor')
    CREATE USER [cabi_monitor] FOR LOGIN [cabi_monitor];
GO
-- backup history and SQL Agent job status only
GRANT SELECT ON dbo.backupset      TO [cabi_monitor];
GRANT SELECT ON dbo.sysjobs        TO [cabi_monitor];
GRANT SELECT ON dbo.sysjobservers  TO [cabi_monitor];
GRANT SELECT ON dbo.sysjobhistory  TO [cabi_monitor];
GRANT SELECT ON dbo.syscategories  TO [cabi_monitor];
GO
-- quick check (should return rows, no errors)
EXECUTE AS LOGIN = N'cabi_monitor';
SELECT TOP 3 wait_type FROM sys.dm_os_wait_stats ORDER BY wait_time_ms DESC;
SELECT TOP 3 database_name, backup_finish_date FROM msdb.dbo.backupset ORDER BY backup_finish_date DESC;
SELECT TOP 3 name FROM msdb.dbo.sysjobs;
REVERT;
GO

/* ---- Alternative: AD service account instead of a SQL login (Windows-auth-only servers)
   Create e.g. CABI\svc-sqlmon in AD (no interactive logon), then:

USE [master];
CREATE LOGIN [CABI\svc-sqlmon] FROM WINDOWS WITH DEFAULT_DATABASE = [master];
GRANT VIEW SERVER STATE TO [CABI\svc-sqlmon];
GRANT VIEW ANY DEFINITION TO [CABI\svc-sqlmon];
USE [msdb];
CREATE USER [CABI\svc-sqlmon] FOR LOGIN [CABI\svc-sqlmon];
GRANT SELECT ON dbo.backupset TO [CABI\svc-sqlmon];
GRANT SELECT ON dbo.sysjobs TO [CABI\svc-sqlmon];
GRANT SELECT ON dbo.sysjobservers TO [CABI\svc-sqlmon];
GRANT SELECT ON dbo.sysjobhistory TO [CABI\svc-sqlmon];
GRANT SELECT ON dbo.syscategories TO [CABI\svc-sqlmon];

   and in sql-monitor.env:  SQLMON_USER='CABI\svc-sqlmon'  (the exporter and Grafana then sign in with NTLM).

   To remove everything after the POC:
   USE msdb; DROP USER [cabi_monitor]; USE master; DROP LOGIN [cabi_monitor];
*/
