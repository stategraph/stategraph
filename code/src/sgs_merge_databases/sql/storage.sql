-- The statements that the switch of the merge of the databases (RFD 3223) runs in the target, to
-- give the tables $tables the storage parameters and the comments that they have in the source:
-- the copy makes each table from its columns, its constraints and its indexes only. The storage
-- parameters keep their order in the source.
select s.stmt
from (
  select c.relname, 1 as ord, 0 as attnum,
    format('alter table public.%I set (%s)', c.relname,
      (select string_agg(format('%s = %L', o.option_name, o.option_value), ', '
                         order by array_position(c.reloptions, o.option_name || '=' || o.option_value))
       from pg_options_to_table(c.reloptions) o)) as stmt
  from pg_class c
  where c.relnamespace = 'public'::regnamespace and c.relname::text = any ($tables)
    and c.reloptions is not null
  union all
  select c.relname, 2, 0,
    format('alter table public.%I set (%s)', c.relname,
      (select string_agg(format('toast.%s = %L', o.option_name, o.option_value), ', '
                         order by array_position(t.reloptions, o.option_name || '=' || o.option_value))
       from pg_options_to_table(t.reloptions) o))
  from pg_class c
  join pg_class t on t.oid = c.reltoastrelid
  where c.relnamespace = 'public'::regnamespace and c.relname::text = any ($tables)
    and t.reloptions is not null
  union all
  select c.relname, 3, d.objsubid,
    case when d.objsubid = 0 then format('comment on table public.%I is %L', c.relname, d.description)
         else format('comment on column public.%I.%I is %L', c.relname, a.attname, d.description) end
  from pg_class c
  join pg_description d on d.classoid = 'pg_class'::regclass and d.objoid = c.oid
  left join pg_attribute a on a.attrelid = c.oid and a.attnum = d.objsubid and d.objsubid > 0
  where c.relnamespace = 'public'::regnamespace and c.relname::text = any ($tables)
    and (d.objsubid = 0 or not a.attisdropped)
) s
order by s.relname, s.ord, s.attnum
