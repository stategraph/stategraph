update tenants
set groups_ttl_minutes = $groups_ttl_minutes,
    groups_grace_hours = $groups_grace_hours
where id = $tenant_id and ended_at is null
returning id
