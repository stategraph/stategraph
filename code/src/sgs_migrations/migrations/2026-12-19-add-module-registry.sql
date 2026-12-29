-- [registry_namespaces] are the namespaces of the module registry.  A namespace is unique on the
-- server, and the tenant that claims it holds every module in it: a path of the registry protocol
-- names no tenant, so its namespace decides the tenant.
--
-- [registry_modules] are the modules of the registry.  A module names the repository its releases
-- come from by the VCS installation of its tenant, the numeric id of the repository, and the path
-- of the repository for display and for the address of a download.  The Git host is the one of
-- the VCS configuration of the server.  A module, its namespace and its installation belong to one
-- tenant: the composite foreign keys hold this, so an installation with modules can be neither
-- moved to another tenant nor unlinked, and a namespace with modules cannot be deleted.
--
-- [registry_module_versions] are the releases of a module, one per version tag.  [commit_sha] is
-- the commit of the tag at the first sync that saw it, and it stays.  [tag_moved_at] is set when a
-- later sync sees the tag at another commit, [tag_deleted_at] when a complete listing of the tags
-- no longer has it.
--
-- Backwards compatible: new tables, and a unique constraint on tenant_vcs_installations that its
-- primary key already implies.
alter table tenant_vcs_installations
    add constraint tenant_vcs_installations_tenant_key
    unique (provider, installation_core_id, tenant_id);

create table registry_namespaces (
    namespace text primary key check (namespace = lower(namespace)),
    tenant_id uuid not null references tenants (id) on delete cascade,
    created_at timestamp with time zone not null default now(),
    constraint registry_namespaces_tenant_key unique (namespace, tenant_id)
);

create index registry_namespaces_tenant_id_idx on registry_namespaces (tenant_id);

create table registry_modules (
    id uuid primary key default gen_random_uuid(),
    tenant_id uuid not null references tenants (id) on delete cascade,
    namespace text not null,
    name text not null check (name = lower(name)),
    system text not null check (system = lower(system)),
    vcs_provider text not null check (vcs_provider in ('github', 'gitlab')),
    installation_core_id uuid not null,
    repo_id bigint not null,
    repo_path text not null,
    subdir text not null default '',
    tag_prefix text not null default '',
    git_scheme text not null default 'https' check (git_scheme in ('https', 'ssh')),
    last_synced_at timestamp with time zone,
    last_sync_error text,
    sync_claimed_at timestamp with time zone,
    created_at timestamp with time zone not null default now(),
    constraint registry_modules_address_key unique (namespace, name, system),
    constraint registry_modules_namespace_fkey foreign key (namespace, tenant_id)
        references registry_namespaces (namespace, tenant_id),
    constraint registry_modules_installation_fkey
        foreign key (vcs_provider, installation_core_id, tenant_id)
        references tenant_vcs_installations (provider, installation_core_id, tenant_id)
);

create index registry_modules_tenant_id_idx on registry_modules (tenant_id);

create index registry_modules_installation_idx
    on registry_modules (vcs_provider, installation_core_id, tenant_id);

create table registry_module_versions (
    module_id uuid not null references registry_modules (id) on delete cascade,
    version text not null,
    tag text not null,
    commit_sha text not null,
    first_seen_at timestamp with time zone not null default now(),
    tag_moved_at timestamp with time zone,
    tag_deleted_at timestamp with time zone,
    primary key (module_id, version)
);
