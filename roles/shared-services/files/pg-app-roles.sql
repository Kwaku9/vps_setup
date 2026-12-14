-- Least-privilege application roles for the shared `enterprise` database.
-- Replaces the practice of every consumer logging in as the `postgres` superuser.
--
-- Apply (as superuser), then set each role's password interactively:
--   cat pg-app-roles.sql | podman exec -i postgres psql -U postgres -d enterprise
--   podman exec -it postgres psql -U postgres -d enterprise
--     \password grafana_ro
--     \password session_ingest
--     \password ops_dashboard
--     \password telegram_gw
-- Then put the SAME passwords in vault.yml (pg_*_password vars). `postgres` stays
-- superuser for deploy-time DDL/migrations only — no running app uses it anymore.
--
-- Idempotent: safe to re-run.

-- 1. Privilege tiers (NOLOGIN group roles)
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_ro') THEN CREATE ROLE app_ro NOLOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'app_rw') THEN CREATE ROLE app_rw NOLOGIN; END IF;
END $$;

GRANT CONNECT ON DATABASE enterprise TO app_ro, app_rw;
GRANT USAGE ON SCHEMA public TO app_ro;
GRANT USAGE, CREATE ON SCHEMA public TO app_rw;   -- writers may create their own tables at runtime
-- Write-tier services run idempotent startup migrations that include
-- `CREATE SCHEMA IF NOT EXISTS ...` (e.g. telegram-gateway's `gateway` schema),
-- which requires database-level CREATE even when the schema already exists.
GRANT CREATE ON DATABASE enterprise TO app_rw;

-- Postgres 14+ predefined roles: cover all current AND future tables, any owner,
-- without per-table grant maintenance. Neither grants superuser or access to
-- pg_authid (role password hashes stay readable only by superuser).
GRANT pg_read_all_data  TO app_ro;
GRANT pg_read_all_data  TO app_rw;
GRANT pg_write_all_data TO app_rw;

-- 2. One LOGIN role per consumer (passwords set separately via \password)
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'grafana_ro')     THEN CREATE ROLE grafana_ro     LOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'session_ingest') THEN CREATE ROLE session_ingest LOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'ops_dashboard')  THEN CREATE ROLE ops_dashboard  LOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'telegram_gw')    THEN CREATE ROLE telegram_gw    LOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'recall_ro')      THEN CREATE ROLE recall_ro      LOGIN; END IF;
END $$;

-- 3. Assign tiers
GRANT app_ro TO recall_ro;                                  -- read-only (session-recall MCP)
GRANT app_rw TO session_ingest, telegram_gw;                -- read-write consumers

-- grafana_ro also feeds Alloy's postgres exporter, whose WAL collector calls
-- pg_ls_waldir(); that and the other pg_stat_* internals need pg_monitor.
GRANT pg_monitor TO grafana_ro;

-- 3b. grafana_ro: exactly the tables Grafana's dashboards query, nothing more.
-- It used to be in app_ro, i.e. pg_read_all_data: every table in every database
-- on this server, including openwebui.auth (password hashes), openwebui.api_key,
-- every user's chats, catalog leads and the commerce_* databases. Any Grafana
-- viewer can send raw SQL to a datasource through /api/ds/query, so the role's
-- reach IS the viewer's reach. Derived 2026-11-07 from the rawSql of every live
-- dashboard on the postgres-trading datasource. A new dashboard table needs a
-- grant here.
REVOKE app_ro FROM grafana_ro;
GRANT USAGE ON SCHEMA gateway, sessions, trading TO grafana_ro;
GRANT SELECT ON gateway.approvals, gateway.commands, gateway.responses             TO grafana_ro;
GRANT SELECT ON sessions.sessions, sessions.projects, sessions.subagents,
                sessions.messages, sessions.tool_calls, sessions.artifacts,
                sessions.git_commits, sessions.git_repos                           TO grafana_ro;
GRANT SELECT ON trading.backtest_results, trading.backtest_trades,
                trading.iv_scan_results, trading.iv_snapshots,
                trading.scan_metadata                                              TO grafana_ro;
GRANT SELECT ON public.larouge_look_sync_runs, public.larouge_look_usage           TO grafana_ro;

-- 3c. grafana_student: the Students Grafana org's only SQL datasource. It reads
-- the student_view schema and nothing else. Each view drops the columns that
-- carry command text, tool output, file contents, prompts, session titles,
-- local paths and author e-mail (the session corpus holds live credentials).
-- Views run with the owner's rights, so no grant on the sessions.* tables.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'grafana_student') THEN CREATE ROLE grafana_student LOGIN; END IF;
END $$;
CREATE SCHEMA IF NOT EXISTS student_view;
CREATE OR REPLACE VIEW student_view.sessions AS
  SELECT id, session_uuid, project_id, source, cli_version, git_branch, model, status,
         started_at, ended_at, duration_seconds, total_messages, total_turns, total_tool_calls,
         input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens,
         files_created, files_modified, jsonl_size_bytes, imported_at, session_category,
         category_confidence, live_status, needs_input, host, last_event_at, last_event_type,
         active_seconds, pillar_id, pillar_confidence, pillar_model, pillar_version
  FROM sessions.sessions;
CREATE OR REPLACE VIEW student_view.projects AS
  SELECT id, display_name, source, created_at, last_session_at FROM sessions.projects;
CREATE OR REPLACE VIEW student_view.tool_calls AS
  SELECT id, message_id, session_id, tool_use_id, tool_name, status, "timestamp", sequence_num
  FROM sessions.tool_calls;
CREATE OR REPLACE VIEW student_view.subagents AS
  SELECT id, parent_session_id, agent_id, agent_type, total_messages, started_at, ended_at, parent_tool_use_id
  FROM sessions.subagents;
CREATE OR REPLACE VIEW student_view.artifacts AS
  SELECT id, session_id, tool_call_id, file_path, action, language, size_bytes, "timestamp"
  FROM sessions.artifacts;
CREATE OR REPLACE VIEW student_view.git_commits AS
  SELECT id, repo_id, commit_hash, short_hash, author_name, commit_message, committed_at, branch,
         files_changed, insertions, deletions, net_lines, session_id, co_authored, imported_at
  FROM sessions.git_commits;
CREATE OR REPLACE VIEW student_view.git_repos AS
  SELECT id, repo_name, default_branch, project_id, last_ingested_at, created_at FROM sessions.git_repos;
GRANT CONNECT ON DATABASE enterprise TO grafana_student;
REVOKE ALL ON SCHEMA public FROM grafana_student;
GRANT USAGE ON SCHEMA student_view TO grafana_student;
GRANT SELECT ON ALL TABLES IN SCHEMA student_view TO grafana_student;

-- 3d. etl_ro: the laptop Journey Tracker graph ETL
-- (local/etl/sync_sessions_to_neo4j.py, reached over an SSH tunnel). It used to
-- log in as session_ingest (read-write on everything) or postgres. It reads
-- exactly these eight sessions.* tables and writes nothing. Its own password
-- (vault pg_etl_ro_password) so it rotates independently of Grafana and recall;
-- on the laptop it exists only inside the vault, decrypted at run time by
-- local/etl/run-etl.sh. A new table in the ETL's SQL needs a grant here.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'etl_ro') THEN CREATE ROLE etl_ro LOGIN; END IF;
END $$;
GRANT CONNECT ON DATABASE enterprise TO etl_ro;
GRANT USAGE ON SCHEMA sessions TO etl_ro;
GRANT SELECT ON sessions.sessions, sessions.projects, sessions.subagents,
                sessions.messages, sessions.tool_calls, sessions.artifacts,
                sessions.git_commits, sessions.git_repos                           TO etl_ro;
ALTER ROLE etl_ro SET default_transaction_read_only = on;

-- 4. ops_dashboard: exactly what the dashboard's code touches, nothing more.
-- It used to be in app_rw (read + write on every table in every schema),
-- which is far too much for a web app; its audit table relies on a trigger
-- partly because of that. Derived from the SQL in
-- roles/management/files/ops-dashboard/src. When the dashboard needs a new
-- table, grant it here (or in its own migration, like repo_radar_snapshots
-- and ops_audit in roles/management/files/ops-dashboard/migrations).
GRANT USAGE ON SCHEMA sessions, gateway, recall TO ops_dashboard;
GRANT SELECT, INSERT, UPDATE ON sessions.sessions, sessions.projects                TO ops_dashboard;
GRANT SELECT, INSERT         ON sessions.messages, sessions.tool_calls,
                                sessions.session_events                            TO ops_dashboard;
GRANT SELECT                 ON sessions.session_summaries, recall.chunks          TO ops_dashboard;
GRANT SELECT, UPDATE         ON gateway.approvals                                  TO ops_dashboard;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA sessions                                    TO ops_dashboard;
REVOKE app_rw FROM ops_dashboard;

-- Verify with:  \du   and   SELECT rolname FROM pg_roles WHERE rolname LIKE 'app\_%' OR rolname IN ('grafana_ro','session_ingest','ops_dashboard','telegram_gw','recall_ro','etl_ro');
