-- The user's capabilities are read twice. [capability_trie] is what a browser session may do: the
-- group grants until [groups_valid_until] passes, or for good when it is null, since a browser
-- session ends within a day and the next sign-in reads the groups again. The second is what an API
-- token may do: an API token outlives the sign-in, so it gets the group grants only until
-- [groups_valid_until]: one lifetime after the identity provider confirmed them, plus the grace
-- while it does not answer.
--
-- [groups_renewal_due]: one lifetime passed since the last read ([groups_renew_at]), a stored
-- credential can read the groups again, no failed read asks to wait, and some group rule exists to
-- evaluate them against.
select
    users.id,
    users.name,
    users.email,
    users.type,
    users.avatar_url,
    users.auth_origin,
    case
        when users.groups_valid_until < now() then users.base_capability_trie
        else users.capability_trie
    end as capability_trie,
    case
        when users.groups_valid_until >= now() then users.capability_trie
        else users.base_capability_trie
    end as api_token_capability_trie,
    coalesce(users.groups_renew_at < now(), false)
    and exists (
        select 1
        from user_oauth2_credentials as c
        where c.user_id = users.id
          and (c.next_attempt_at is null or c.next_attempt_at <= now())
    )
    and exists (select 1 from caps_group_rules as r where r.deleted_at is null)
    as groups_renewal_due
from users
where users.id = $user_id and users.state = 'active'
