-- The foreign keys into the tables that tenant retention deletes from, and its deletes, look up
-- these columns.  Each build is concurrent, so it runs outside a transaction and does not block
-- the writes to its table.
--
-- root_id is set on the rows of the root module only (body_source is null), and the foreign key
-- to hcl checks those rows only, so the indexes on root_id leave out the other rows.

create index concurrently if not exists caps_group_rules_created_by_idx
    on public.caps_group_rules (created_by);

create index concurrently if not exists cost_snapshots_tenant_id_idx
    on public.cost_snapshots (tenant_id);

create index concurrently if not exists filepath_refs_state_id_root_id_idx
    on public.filepath_refs (state_id, root_id)
    where root_id is not null;

create index concurrently if not exists hcl_remote_state_id_idx
    on public.hcl (remote_state_id)
    where remote_state_id is not null;

create index concurrently if not exists hcl_tainted_state_id_root_id_idx
    on public.hcl_tainted (state_id, root_id)
    where root_id is not null;

create index concurrently if not exists resource_cloud_ids_state_id_idx
    on public.resource_cloud_ids (state_id);

create index concurrently if not exists resources_state_id_provider_idx
    on public.resources (state_id, provider);

create index concurrently if not exists revision_hashes_tx_id_idx
    on public.revision_hashes (tx_id);

create index concurrently if not exists revision_hashes_user_id_idx
    on public.revision_hashes (user_id);

create index concurrently if not exists revision_tx_hashes_state_id_idx
    on public.revision_tx_hashes (state_id);

create index concurrently if not exists revision_tx_hashes_user_id_idx
    on public.revision_tx_hashes (user_id);

create index concurrently if not exists security_scans_tenant_id_idx
    on public.security_scans (tenant_id);

create index concurrently if not exists states_deleted_by_idx
    on public.states (deleted_by)
    where deleted_by is not null;

create index concurrently if not exists tenant_invitations_accepted_by_idx
    on public.tenant_invitations (accepted_by)
    where accepted_by is not null;

create index concurrently if not exists tenant_invitations_revoked_by_idx
    on public.tenant_invitations (revoked_by)
    where revoked_by is not null;

create index concurrently if not exists tf_module_revision_tx_hashes_state_id_idx
    on public.tf_module_revision_tx_hashes (state_id);

create index concurrently if not exists tf_module_revision_tx_node_hashes_state_id_idx
    on public.tf_module_revision_tx_node_hashes (state_id);

create index concurrently if not exists transaction_logs_state_id_idx
    on public.transaction_logs (state_id);

create index concurrently if not exists transaction_logs_user_id_idx
    on public.transaction_logs (user_id);

create index concurrently if not exists transaction_subgraphs_state_id_idx
    on public.transaction_subgraphs (state_id);

create index concurrently if not exists transactions_apply_task_id_idx
    on public.transactions (apply_task_id)
    where apply_task_id is not null;

create index concurrently if not exists transactions_completed_by_idx
    on public.transactions (completed_by)
    where completed_by is not null;

create index concurrently if not exists transactions_created_by_idx
    on public.transactions (created_by);
