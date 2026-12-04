-- The statements that rename the schema public of the orchestration database to orchestration
-- (RFD 3223, "Two schemas"). Each row is one statement, and the migration runs them in order, in
-- its transaction.
--
-- The statements move each object of public to the schema orchestration: the tables and their
-- partitions, with their indexes, constraints, triggers and owned sequences, then the views, the
-- materialized views and the routines. The members of an extension stay in public, where the
-- functions of pgcrypto and btree_gin stay on every search_path. [alter schema public rename to
-- orchestration] would move the extensions too, and it needs the ownership of public, which
-- PostgreSQL 15 gives to pg_database_owner. [alter ... set schema] changes the catalog only: each
-- object keeps its OID, its privileges and its dependents.
--
-- The schema orchestration gets the privileges of public, thus a role that reads the tables keeps
-- its usage of their schema.
--
-- insert_gitlab_installations_map() pins its search_path to public, pg_catalog: it then pins
-- orchestration, public, pg_catalog.
--
-- The database gets search_path = orchestration, public when the role owns it. A session that sets
-- no path and opens after this migration, as one of a server of an earlier release, then finds the
-- tables in orchestration; a session that was open before keeps its path. The migrate of such a
-- server then reads this migration in orchestration.migrations and stops, and does not make the
-- tables again in public.
--
-- The query answers no statement when public holds the Stategraph tables: that database has the
-- orchestration tables in orchestration already, and public is not theirs to move.
select s.stmt
from (
  select 0 as ord, '' as name, 'create schema if not exists orchestration' as stmt
  union all
  select 1 as ord, a.privilege_type as name, format('grant %s on schema orchestration to %s', a.privilege_type, case when a.grantee = 0 then 'public' else quote_ident(r.rolname) end) as stmt
  from pg_namespace n
  cross join lateral aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
  left join pg_roles r on r.oid = a.grantee
  where n.nspname = 'public'
  union all
  select 2 as ord, c.relname as name, format('alter table public.%I set schema orchestration', c.relname) as stmt
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind in ('r', 'p')
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
  union all
  select 3 as ord, c.relname as name, format('alter view public.%I set schema orchestration', c.relname) as stmt
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind = 'v'
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
  union all
  select 4 as ord, c.relname as name, format('alter materialized view public.%I set schema orchestration', c.relname) as stmt
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind = 'm'
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
  union all
  select 5 as ord, p.proname as name, format('alter routine public.%I(%s) set schema orchestration', p.proname, pg_get_function_identity_arguments(p.oid)) as stmt
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and p.prokind in ('f', 'p')
    and not exists (
      select 1 from pg_depend d
      where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
  union all
  select 6 as ord, '' as name, 'alter function orchestration.insert_gitlab_installations_map() set search_path = orchestration, public, pg_catalog' as stmt
  union all
  select 7 as ord, '' as name, format('alter database %I set search_path = orchestration, public', d.datname) as stmt
  from pg_database d
  where d.datname = current_database()
    and pg_has_role(d.datdba, 'USAGE')
) s
where to_regclass('public.tenants') is null
order by s.ord, s.name
