-- The statements that add the foreign keys between the tables $tables, from the catalog of the
-- source: the check of the copy of the merge of the databases (RFD 3223) adds them in the target,
-- then takes them back.  A key whose table or referenced table is not in $tables is not there.
select format('alter table public.%I add constraint %I %s', c.relname, k.conname, pg_get_constraintdef(k.oid))
from pg_constraint k
join pg_class c on c.oid = k.conrelid
join pg_class r on r.oid = k.confrelid
where k.contype = 'f'
  and c.relnamespace = 'public'::regnamespace
  and r.relnamespace = 'public'::regnamespace
  and c.relname::text = any ($tables)
  and r.relname::text = any ($tables)
order by c.relname, k.conname
