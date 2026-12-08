-- The client sessions on the database that are not of this server, whose pools mark theirs with
-- $application_name.
select format('pid %s, user %s, application %L, client %s', a.pid, a.usename, a.application_name, coalesce(host(a.client_addr), 'local'))
from pg_stat_activity a
where a.datname = current_database()
  and a.pid <> pg_backend_pid()
  and a.backend_type = 'client backend'
  and coalesce(a.application_name, '') <> $application_name
order by a.pid
