-- A new credential starts without a failed read to wait for.
insert into user_oauth2_credentials (user_id, auth_config_hash, credential)
values ($user_id, $auth_config_hash, $credential)
on conflict (user_id) do update
set auth_config_hash = excluded.auth_config_hash,
    credential = excluded.credential,
    next_attempt_at = null,
    updated_at = now()
