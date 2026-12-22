-- After a failed read, no read before $backoff_seconds.
update user_oauth2_credentials
set next_attempt_at = now() + $backoff_seconds * interval '1 second'
where user_id = $user_id
