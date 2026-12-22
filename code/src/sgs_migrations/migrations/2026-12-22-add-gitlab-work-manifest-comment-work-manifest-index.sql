-- The foreign key to work_manifest_results looks up these columns for each
-- results row that a delete removes, as it does for github_work_manifest_comments.
create index if not exists gitlab_work_manifest_comments_work_manifest_idx
    on orchestration.gitlab_work_manifest_comments (work_manifest, dir, workspace);
