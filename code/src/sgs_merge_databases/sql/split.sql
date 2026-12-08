-- The tables of public of the source that the copy of the merge of the databases (RFD 3223)
-- takes, and when: a table without a primary key waits for the switch, since the copy deletes a row
-- by its key; the others are copied ahead.
select c.relname::text,
  case
    when not exists (select 1 from pg_index i where i.indrelid = c.oid and i.indisprimary)
    then 'switch' else 'ahead' end,
  c.relkind::text
from pg_class c
where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'p') and not c.relispartition
  and not exists (
    select 1 from pg_depend d
    where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
order by c.relname
