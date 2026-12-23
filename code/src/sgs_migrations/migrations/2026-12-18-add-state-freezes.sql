-- A freeze on the states of a group in one tenant: while it stands, a transaction that changes one of
-- them is refused at preview and at commit.  [workspace] names the one workspace the freeze covers;
-- null covers every workspace of the group in the tenant, including one created after the freeze.
--
-- Removing a freeze sets [unfrozen_at] and [unfrozen_by] and keeps the row, so the table is the record
-- of who froze and unfroze what.  At most one freeze stands on a tenant, group and workspace at a
-- time.
--
-- Backwards compatible: a new table that no older reader selects.
create table state_freezes (
    id uuid primary key default gen_random_uuid(),
    tenant_id uuid not null references tenants (id),
    group_id uuid not null,
    workspace text,
    reason text,
    created_by uuid not null references users (id),
    created_at timestamp with time zone not null default now(),
    unfrozen_by uuid references users (id),
    unfrozen_at timestamp with time zone,
    check ((unfrozen_at is null) = (unfrozen_by is null))
);

create unique index state_freezes_tenant_id_group_id_workspace_idx
    on state_freezes (tenant_id, group_id, coalesce(workspace, ''))
    where unfrozen_at is null;

create index state_freezes_tenant_id_group_id_idx on state_freezes (tenant_id, group_id);
