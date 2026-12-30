alter table registry_module_versions
    add column yanked_at timestamptz,
    add column reach_checked_at timestamptz;
