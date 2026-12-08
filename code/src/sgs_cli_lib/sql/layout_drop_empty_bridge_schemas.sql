-- The statements that drop the foreign schemas of the bridge, terrateam and terrateam_admin, once
-- no object depends on them.
select format('drop schema %I', n.nspname)
from pg_namespace n
where n.nspname in ('terrateam', 'terrateam_admin')
  and not exists (
    select 1 from pg_depend d
    where d.refclassid = 'pg_namespace'::regclass and d.refobjid = n.oid)
