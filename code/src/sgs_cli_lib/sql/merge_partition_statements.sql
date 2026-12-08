-- In the orchestration database: each of its partitions, as a statement that makes it in the
-- schema orchestration of the database of DB_NAME, with the same bounds.
select format('create table if not exists orchestration.%I partition of orchestration.%I %s',
              c.relname, p.relname, pg_get_expr(c.relpartbound, c.oid))
from pg_inherits i
join pg_class c on c.oid = i.inhrelid
join pg_class p on p.oid = i.inhparent
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'orchestration' and c.relispartition and c.relkind in ('r', 'p')
order by p.relname, c.relname
