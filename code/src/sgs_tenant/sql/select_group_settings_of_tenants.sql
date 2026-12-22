-- The open tenants of $tenant_ids, with the groups lifetime (minutes) and grace (hours) stored for
-- each.
select id, name, groups_ttl_minutes, groups_grace_hours
from tenants
where id = any($tenant_ids) and ended_at is null
