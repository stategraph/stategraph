-- [users.groups_renew_at] is the time the groups of a user are read again: the start of the last
-- read of their groups at the identity provider, plus the groups lifetime. The first request after
-- that time reads them. [users.groups_valid_until] is the time their group grants lapse: that time
-- plus the groups grace, during which the grants hold while the provider does not answer. An answer
-- of the provider sets both again. Both are null when the groups cannot be read again without the
-- user (an OIDC sign-in without a refresh token), or the user never signed in through OAuth. A
-- browser session gets the group grants until [groups_valid_until], or for its whole life when it
-- is null; an API token gets them only until that time.
--
-- [user_oauth2_credentials] holds, sealed, what reads the groups of a user again without them: the
-- GitHub access token, the OIDC refresh token, or the Google email of their last sign-in.
-- [auth_config_hash] is the hash of the OAuth configuration of that sign-in: a credential of another
-- configuration is not used. [next_attempt_at] is set after a read that failed: no read is
-- attempted again before it.
--
-- [tenants.groups_ttl_minutes] and [tenants.groups_grace_hours] are the groups lifetime and grace
-- that a tenant sets for the group grants of its rules, null for the installation default. The
-- lifetime of a user's group grants is the shortest among the tenants whose rules grant them
-- something, and so is their grace.
--
-- The users that hold group grants now get one day to sign in again, so that the upgrade does not
-- take the group grants from their API tokens at once.
--
-- Backwards compatible: nullable columns that no older reader selects, and a new table.
alter table users add column groups_renew_at timestamp with time zone;

alter table users add column groups_valid_until timestamp with time zone;

alter table tenants add column groups_ttl_minutes integer
    check (groups_ttl_minutes >= 5 and groups_ttl_minutes <= 10080);

alter table tenants add column groups_grace_hours integer
    check (groups_grace_hours >= 0 and groups_grace_hours <= 168);

create table user_oauth2_credentials (
    user_id uuid primary key references users (id),
    auth_config_hash text not null,
    credential text not null,
    next_attempt_at timestamp with time zone,
    updated_at timestamp with time zone not null default now()
);

update users
set groups_renew_at = now() + interval '1 day',
    groups_valid_until = now() + interval '1 day'
where auth_origin is not null and capability_trie <> base_capability_trie;
