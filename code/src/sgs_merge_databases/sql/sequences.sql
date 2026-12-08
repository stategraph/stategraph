-- The statements that the switch of the merge of the databases (RFD 3223) runs in the target,
-- to set each identity sequence of the tables $tables to its value in the source. A sequence
-- that never gave a value keeps its start.
select format('select setval(pg_get_serial_sequence(%L, %L), %s)', format('public.%I', c.relname),
                a.attname, pg_sequence_last_value(pg_get_serial_sequence(format('public.%I', c.relname), a.attname)::regclass))
from pg_class c
join pg_attribute a on a.attrelid = c.oid
where c.relnamespace = 'public'::regnamespace and c.relname::text = any ($tables)
  and a.attidentity <> '' and not a.attisdropped
  and pg_sequence_last_value(pg_get_serial_sequence(format('public.%I', c.relname), a.attname)::regclass) is not null
order by c.relname, a.attnum
