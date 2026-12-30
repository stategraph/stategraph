-- A concurrent pass for the same (installation, repo, branch, sha) holds this lock until its
-- transaction commits. The other passes skip the history write instead of waiting on the
-- repo_configs row lock. The history write is best-effort, so skipping loses nothing.
select pg_try_advisory_xact_lock(hashtext('repo_config_history'), hashtext($key))
