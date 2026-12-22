-- If $user_id is due for a renewal of its groups, return a single row with the data to do so.
-- If the user is not due, return nothing.
select
    u.external_id,
    u.auth_origin,
    c.credential,
    c.auth_config_hash,
    u.groups_valid_until::text,
    extract(epoch from now())::double precision
from users as u
inner join user_oauth2_credentials as c
    on c.user_id = u.id
where u.id = $user_id
  and u.state = 'active'
  and u.external_id is not null -- User signed in through oauth in the past
  and u.auth_origin is not null -- User signed in through oauth in the past
  and u.groups_renew_at < now() -- One lifetime passed since the last read
  and (c.next_attempt_at is null or c.next_attempt_at <= now()) -- No failed read, or it's time to retry
