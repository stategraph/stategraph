-- Lock the user to renew, unless a sign-in changed their groups_valid_until since $seen: that
-- sign-in read the groups after the renewal started, so its result stands.
select u.id
from users as u
where u.id = $user_id
  and u.state = 'active'
  and u.groups_valid_until is not distinct from $seen
for update
