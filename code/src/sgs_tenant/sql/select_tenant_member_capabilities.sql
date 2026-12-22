-- The capabilities of $tenant_id's active members, without the group grants that lapsed: a member
-- whose admin grant lapsed does not administer the tenant.
select
    case
        when u.groups_valid_until < now() then u.base_capability_trie
        else u.capability_trie
    end
from tenant_users as tu
inner join users as u
    on u.id = tu.user_id
where tu.tenant_id = $tenant_id
  and u.state = 'active'
