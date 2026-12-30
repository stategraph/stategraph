alter table registry_tokens add column work_manifest_id uuid;

create index registry_tokens_work_manifest_id_idx
    on registry_tokens (work_manifest_id)
    where work_manifest_id is not null;
