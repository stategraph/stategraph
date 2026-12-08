-- In the orchestration database: the statements that move every table of the schema
-- orchestration, its history included, to the schema premerge.
select format('alter table orchestration.%I set schema premerge', c.relname)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'orchestration' and c.relkind in ('r', 'p')
order by c.relname
