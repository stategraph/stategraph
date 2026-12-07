-- A page of a tenant's active members, oldest membership first, optionally narrowed by $search.
--
-- The raw capabilities object is returned rather than a derived boolean.  How an allow-list covers a
-- tenant is a three-way answer -- not covered, covered by naming it exactly, or covered by something
-- wider (an absent list, a glob) -- and the one implementation of those semantics lives in
-- Sg_caps_match.  Deriving it here would be a second copy of the glob-and-negation rules, and a
-- second copy of an authorization rule is a rule that drifts.  The projection is per-row and
-- unfiltered, so nothing is pulled into OCaml that SQL should have discarded.
--
-- $search keeps the members whose name or email contains it, ignoring case.  strpos is a plain
-- substring test: every character of $search stands for itself, so `%` or `_` match only a `%` or
-- a `_`, where ILIKE would read them as wildcards.
--
-- matching holds every filter except the cursor, and both the page and its total_count read it:
-- the count is the same on every page, and it counts exactly the rows that the pages go through.
--
-- $cursor and $cursor_id are the created_at and user id of the last row of the previous page.  Both
-- are needed: members added together share a created_at (it defaults to now() per insert), so a
-- created_at-only cursor would skip or repeat whichever of them straddles a page boundary.  The pair
-- matches the (created_at, id) sort exactly.
with
  matching as (
    select
        u.id,
        u.name,
        u.email,
        u.type,
        u.avatar_url,
        u.capability_trie,
        tu.created_at as joined_at
    from tenant_users as tu
    inner join users as u
        on u.id = tu.user_id
    where tu.tenant_id = $tenant_id
      and u.state = 'active'
      and ($search is null
           or strpos(lower(u.name), lower($search)) > 0
           or strpos(lower(u.email), lower($search)) > 0)
  )
select
    m.id,
    m.name,
    m.email,
    m.type,
    m.avatar_url,
    m.capability_trie,
    to_char(m.joined_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    (select count(*) from matching) as total_count
from matching as m
where ($cursor::timestamptz is null
       or (m.joined_at, m.id) > ($cursor::timestamptz, $cursor_id::uuid))
order by m.joined_at asc, m.id asc
limit $limit
