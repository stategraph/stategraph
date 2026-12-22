-- The deleted user's stored OAuth credential goes with them: nothing reads the groups of a deleted
-- user again.
with
deleted as (
    update users
    set state = 'deleted'
    where id = $user_id
      and state = 'active'
    returning id
),
delete_oauth2_credentials as (
    delete from user_oauth2_credentials as c
    using deleted as d
    where c.user_id = d.id
)
select id from deleted
