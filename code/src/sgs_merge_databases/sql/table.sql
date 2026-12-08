-- One table of the source, as the copy reads it: its columns but the generated ones, as names,
-- and its primary key, as names, and as the schema and the name of the type of each of them.
select
  (select coalesce(json_agg(a.attname order by a.attnum), '[]')::text
   from pg_attribute a
   where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped and a.attgenerated = ''),
  (select coalesce(json_agg(a.attname order by array_position(i.indkey, a.attnum)), '[]')::text
   from pg_index i
   join pg_attribute a on a.attrelid = c.oid and a.attnum = any (i.indkey)
   where i.indrelid = c.oid and i.indisprimary),
  (select coalesce(json_agg(json_build_array(n.nspname, t.typname)
                            order by array_position(i.indkey, a.attnum)), '[]')::text
   from pg_index i
   join pg_attribute a on a.attrelid = c.oid and a.attnum = any (i.indkey)
   join pg_type t on t.oid = a.atttypid
   join pg_namespace n on n.oid = t.typnamespace
   where i.indrelid = c.oid and i.indisprimary)
from pg_class c
where c.oid = to_regclass(format('public.%I', $relname::text))
