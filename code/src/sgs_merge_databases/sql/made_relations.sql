-- The relations that the copy makes in public of the target for the tables copied ahead
-- ($ahead): the tables, their indexes, and the sequences that their columns own.
select c.relname::text, 'table'
from pg_class c
where c.relnamespace = 'public'::regnamespace and c.relname::text = any ($ahead)
union all
select ic.relname::text, 'index'
from pg_index i
join pg_class ic on ic.oid = i.indexrelid
join pg_class c on c.oid = i.indrelid
where c.relnamespace = 'public'::regnamespace and c.relname::text = any ($ahead)
union all
select s.relname::text, case d.deptype when 'i' then 'identity' else 'serial' end
from pg_depend d
join pg_class s on s.oid = d.objid
join pg_class c on c.oid = d.refobjid
where d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
  and d.deptype in ('a', 'i') and s.relkind = 'S'
  and c.relnamespace = 'public'::regnamespace and c.relname::text = any ($ahead)
