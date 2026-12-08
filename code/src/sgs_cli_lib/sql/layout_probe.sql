-- What a database holds: whether it has the Stategraph tables (public.tenants), and whether it has
-- the orchestration tables (github_installations) in the schema public, in the schema
-- orchestration, or in both.
select
  coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('public.tenants')), false),
  coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('public.github_installations')), false),
  coalesce((select c.relkind = 'r' from pg_class c where c.oid = to_regclass('orchestration.github_installations')), false)
