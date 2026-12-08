-- The orchestration trigger functions are SECURITY INVOKER and name their
-- tables without a schema. On one database (RFD 3223), a Stategraph session
-- runs with search_path = public, and an insert of it into an orchestration
-- table would fire a trigger that does not find its tables. Pinning the path
-- of each trigger function makes it find them whatever the path of the caller.
-- The two functions that the triggers call run with the path of the trigger.
-- insert_gitlab_installations_map() had public, pg_catalog, which leaves out
-- the schema orchestration.
alter function orchestration.insert_gitlab_installations_map() set search_path = orchestration, public, pg_catalog;
alter function orchestration.insert_github_installations_map() set search_path = orchestration, public, pg_catalog;
alter function orchestration.insert_github_pull_requests_map() set search_path = orchestration, public, pg_catalog;
alter function orchestration.insert_github_repositories_map() set search_path = orchestration, public, pg_catalog;
alter function orchestration.insert_gitlab_pull_requests_map() set search_path = orchestration, public, pg_catalog;
alter function orchestration.insert_gitlab_repositories_map() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_compute_node_work_state() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_drift_unlock_abort_wm() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_github_dirspace_locks_pr() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_github_dirspace_locks_unlock() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_github_dirspace_locks_wm() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_gitlab_dirspace_locks_pr() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_gitlab_dirspace_locks_unlock() set search_path = orchestration, public, pg_catalog;
alter function orchestration.trigger_update_gitlab_dirspace_locks_wm() set search_path = orchestration, public, pg_catalog;
