-- The members of a tenant among $user_ids, each with the raw capabilities object so the caller can
-- classify how that user's grants cover this tenant.
--
-- The raw capabilities object is returned rather than a derived boolean.  How an allow-list covers a
-- tenant is a three-way answer -- not covered, covered by naming it exactly, or covered by something
-- wider (an absent list, a glob) -- and the one implementation of those semantics lives in
-- Sg_caps_match.  Deriving it here would be a second copy of the glob-and-negation rules, and a
-- second copy of an authorization rule is a rule that drifts.
select
    u.id,
    u.name,
    u.email,
    u.type,
    u.avatar_url,
    u.capability_trie,
    to_char(tu.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
from tenant_users as tu
inner join users as u
    on u.id = tu.user_id
where tu.tenant_id = $tenant_id and u.id = any($user_ids) and u.state = 'active'
