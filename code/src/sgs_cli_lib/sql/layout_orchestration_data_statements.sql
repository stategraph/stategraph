-- The statements that tell whether the orchestration tables of the schema orchestration hold
-- data: one per table of github_installations, gitlab_installations and work_manifests that exists.
select format('select exists (select 1 from orchestration.%I)', c.relname)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'orchestration'
  and c.relname in ('github_installations', 'gitlab_installations', 'work_manifests')
  and c.relkind in ('r', 'p')
