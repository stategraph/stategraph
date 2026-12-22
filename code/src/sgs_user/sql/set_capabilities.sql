update users
set capability_trie = $capability_trie,
    groups_renew_at = to_timestamp($groups_renew_at),
    groups_valid_until = to_timestamp($groups_valid_until)
where id = $user_id and state = 'active'
