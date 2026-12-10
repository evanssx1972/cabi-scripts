-- IT Operations work plan - PostgreSQL schema for the Grafana dashboard.
-- Applied by workplan-loader.py at the start of every load (safe to re-run: IF NOT EXISTS / OR REPLACE).
-- Owner: workplan_loader. Grafana connects as grafana_reader (SELECT only).

CREATE SCHEMA IF NOT EXISTS workplan;

CREATE TABLE IF NOT EXISTS workplan.tasks (
    id           text PRIMARY KEY,          -- W003
    workstream   text,
    task         text,
    owner        text,
    support      text,
    start_date   date,
    due_date     date,
    due_quarter  text,                      -- 2026 Q4
    effort_days  numeric,
    priority     text,
    status       text,                      -- Not started, In progress, Blocked, Deferred, Done
    health       text,                      -- Overdue, Blocked, Late start, Planner date missed, Later than Planner, Due soon, On track, Done ...
    goal         text,                      -- Goal 1 .. Goal 5
    source       text
);

CREATE TABLE IF NOT EXISTS workplan.trend (
    month              date PRIMARY KEY,    -- first day of the month
    opened             numeric,
    closed             numeric,
    open_at_month_end  numeric
);

CREATE TABLE IF NOT EXISTS workplan.capacity (
    person          text,
    quarter         text,                   -- 2026 Q4
    planned_days    numeric,
    available_days  numeric,
    utilisation     numeric,                -- ratio, 1.0 = fully booked
    PRIMARY KEY (person, quarter)
);

CREATE TABLE IF NOT EXISTS workplan.compliance (
    date         date,
    obligation   text,
    type         text,
    owner        text,
    linked_task  text,
    status       text
);

-- Live Planner state from planner-latest.csv (written by the 7pm runbook)
CREATE TABLE IF NOT EXISTS workplan.planner_tasks (
    task_id         text,
    w_id            text,                   -- W number taken from the title, if any
    title           text,
    bucket          text,
    status          text,                   -- Not started, In progress, Completed
    priority        text,
    assigned_to     text,
    start_date      date,
    due_date        date,
    completed_date  date,
    labels          text,
    created_date    date
);

-- One row per task per day - history for the trend-over-time panels
CREATE TABLE IF NOT EXISTS workplan.task_snapshots (
    snapshot_date  date,
    id             text,
    workstream     text,
    owner          text,
    status         text,
    health         text,
    due_date       date,
    goal           text,
    PRIMARY KEY (snapshot_date, id)
);

CREATE TABLE IF NOT EXISTS workplan.refresh_log (
    id                 bigserial PRIMARY KEY,
    loaded_at          timestamptz NOT NULL DEFAULT now(),
    status             text NOT NULL,       -- ok / failed
    source             text,
    workbook_modified  timestamptz,
    workbook_etag      text,
    planner_modified   timestamptz,
    planner_etag       text,
    tasks              int,
    trend              int,
    capacity           int,
    compliance         int,
    planner            int,
    note               text
);

CREATE TABLE IF NOT EXISTS workplan.goals (
    goal  text PRIMARY KEY,
    name  text
);
INSERT INTO workplan.goals (goal, name) VALUES
    ('Goal 1', 'Availability and resilience'),
    ('Goal 2', 'Cyber security and compliance'),
    ('Goal 3', 'Modernise platforms'),
    ('Goal 4', 'Service management and efficiency'),
    ('Goal 5', 'Team capability and planning')
ON CONFLICT (goal) DO UPDATE SET name = EXCLUDED.name;

-- ---------------------------------------------------------------- views used by the dashboard
-- Same definitions as the original dashboard:
--   Active          = status Not started, In progress or Blocked
--   Needs attention = health Overdue, Blocked, Late start or Planner date missed
CREATE OR REPLACE VIEW workplan.v_tasks AS
SELECT t.*,
       t.status IN ('Not started', 'In progress', 'Blocked')                      AS is_active,
       t.health IN ('Overdue', 'Blocked', 'Late start', 'Planner date missed')     AS needs_attention,
       CASE t.health WHEN 'Overdue' THEN 1 WHEN 'Blocked' THEN 2 WHEN 'Late start' THEN 3
                     WHEN 'Planner date missed' THEN 4 WHEN 'Later than Planner' THEN 5
                     WHEN 'Due soon' THEN 6 WHEN 'On track' THEN 7 WHEN 'Done' THEN 8 ELSE 9 END AS health_order,
       coalesce(g.goal || ': ' || g.name, t.goal)                                 AS goal_name
FROM workplan.tasks t
LEFT JOIN workplan.goals g ON g.goal = t.goal;

CREATE OR REPLACE VIEW workplan.v_last_refresh AS
SELECT
    (SELECT loaded_at         FROM workplan.refresh_log WHERE status = 'ok' ORDER BY id DESC LIMIT 1) AS last_ok,
    (SELECT workbook_modified FROM workplan.refresh_log WHERE status = 'ok' ORDER BY id DESC LIMIT 1) AS workbook_modified,
    (SELECT planner_modified  FROM workplan.refresh_log WHERE status = 'ok' ORDER BY id DESC LIMIT 1) AS planner_modified,
    (SELECT status            FROM workplan.refresh_log ORDER BY id DESC LIMIT 1)                     AS last_status,
    (SELECT note              FROM workplan.refresh_log ORDER BY id DESC LIMIT 1)                     AS last_note;

-- ---------------------------------------------------------------- read access for Grafana
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'grafana_reader') THEN
        GRANT USAGE ON SCHEMA workplan TO grafana_reader;
        GRANT SELECT ON ALL TABLES IN SCHEMA workplan TO grafana_reader;
        ALTER DEFAULT PRIVILEGES IN SCHEMA workplan GRANT SELECT ON TABLES TO grafana_reader;
    END IF;
END $$;
