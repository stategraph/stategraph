-- The client sessions of the database user of this server, on the database of DB_NAME and on the
-- database $source, that are not of this server, whose pools mark theirs with $application_name.
select format('pid %s, database %s, application %L, client %s', a.pid, a.datname, a.application_name, coalesce(host(a.client_addr), 'local'))
from pg_stat_activity a
where a.datname in (current_database(), $source)
  and a.usename = current_user
  and a.pid <> pg_backend_pid()
  and a.backend_type = 'client backend'
  and coalesce(a.application_name, '') <> $application_name
order by a.pid
