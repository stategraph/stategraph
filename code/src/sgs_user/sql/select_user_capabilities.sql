-- The capabilities of the active users the caller is asking about.
--
-- $user_id null  : every active human user.  The population the last-admin guards count, and the
--                  one the sign-up bootstrap tests for having no administrator.  'api' and 'system'
--                  rows are left out: what both callers want to know is how many *people* can
--                  administer the installation.
-- $user_id given : that one user, whatever their type -- the endpoints take a user id from the
--                  caller and must answer about exactly it -- or no row at all when no active user
--                  has that id, which they answer with 404.
-- Both without the group grants that lapsed: a group grant that lapsed does not count.
select
    case
        when groups_valid_until < now() then base_capability_trie
        else capability_trie
    end
from users
where state = 'active'
  and ($user_id::uuid is null or id = $user_id::uuid)
  and ($user_id::uuid is not null or type = 'user')
