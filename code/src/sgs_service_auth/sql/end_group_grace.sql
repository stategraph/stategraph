-- The groups of $user_id can no longer be read: their group grants lapse at the end of their
-- lifetime, without the grace that holds them while the identity provider does not answer.
update users
set groups_valid_until = groups_renew_at
where id = $user_id and groups_valid_until > groups_renew_at
