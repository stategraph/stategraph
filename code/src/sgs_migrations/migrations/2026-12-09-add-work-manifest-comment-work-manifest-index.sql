-- The foreign key to work_manifest_results looks up these columns for each
-- results row that a delete removes.
create index if not exists github_work_manifest_comments_work_manifest_idx
    on orchestration.github_work_manifest_comments (work_manifest, dir, workspace);
