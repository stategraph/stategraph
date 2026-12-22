-- Called when a request observed that an update to the groups is currently being done,
-- and said request found the lock taken and so got Busy. It uses this query to see when the update has finished.
-- Return true when the update hasn't ended.
select
    -- one lifetime passed since the last read: the groups get read when the concurrent update finishes (or is refused)
    coalesce(u.groups_renew_at < now(), false)
    -- A credential is stored, with no failed update waiting out its backoff
    and exists (
        select 1
        from user_oauth2_credentials as c
        where c.user_id = u.id
          and (c.next_attempt_at is null or c.next_attempt_at <= now())
    )
from users as u
where u.id = $user_id
