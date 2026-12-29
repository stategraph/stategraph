-- [registry_tokens] are tokens that read the module registry of one tenant and nothing else.  Only
-- the SHA-256 of a token is stored, so a token is shown once, when it is created.  A token with no
-- [expires_at] is valid until it is deleted.
--
-- Backwards compatible: a new table.
create table registry_tokens (
    id uuid primary key default gen_random_uuid(),
    tenant_id uuid not null references tenants (id) on delete cascade,
    name text not null check (btrim(name) <> ''),
    token_hash bytea not null unique,
    created_by uuid references users (id) on delete set null,
    created_at timestamp with time zone not null default now(),
    expires_at timestamp with time zone
);

create index registry_tokens_tenant_id_idx on registry_tokens (tenant_id);
