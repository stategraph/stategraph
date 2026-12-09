-- The statements that move the orchestration objects of public to the schema orchestration: the
-- tables but those of $exclude, with their indexes, constraints, triggers and owned sequences,
-- then the views, the materialized views and the routines. The members of an extension stay.
select s.stmt
from (
  select 1 as ord, c.relname as name, format('alter table public.%I set schema orchestration', c.relname) as stmt
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind in ('r', 'p')
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
    and c.relname::text <> all ($exclude)
  union all
  select 2 as ord, c.relname as name, format('alter view public.%I set schema orchestration', c.relname) as stmt
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind = 'v'
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
  union all
  select 3 as ord, c.relname as name, format('alter materialized view public.%I set schema orchestration', c.relname) as stmt
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind = 'm'
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
  union all
  select 4 as ord, p.proname as name, format('alter routine public.%I(%s) set schema orchestration', p.proname, pg_get_function_identity_arguments(p.oid)) as stmt
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and p.prokind in ('f', 'p')
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
) s
order by s.ord, s.name
