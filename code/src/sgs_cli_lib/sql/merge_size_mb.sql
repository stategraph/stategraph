-- The size, in megabytes, of the orchestration tables of the schema $schema, with their indexes
-- and TOAST: the bytes that the copy of the merge moves.
select (coalesce(sum(pg_total_relation_size(c.oid)), 0) / 1048576)::int
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = $schema and c.relkind in ('r', 'p', 'm')
