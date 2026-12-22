-- The name of an open tenant, and the groups lifetime (minutes) and grace (hours) stored for it:
-- null for none, no row for a tenant that is absent or closed.
select name, groups_ttl_minutes, groups_grace_hours
from tenants
where id = $tenant_id and ended_at is null
