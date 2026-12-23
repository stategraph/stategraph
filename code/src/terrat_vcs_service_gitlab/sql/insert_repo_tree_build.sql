-- The build row is kept as it is when it is already there, for the reason insert_repo_tree.sql
-- gives: the first store of a commit on a day decides its producer, and an update would lock it.
insert into repo_tree_builds (sha, installation, cache_day, built_by_script)
select
        $sha,
        gim.core_id,
        current_date,
        $built_by_script
from gitlab_installations_map as gim
where gim.installation_id = $installation_id
on conflict (installation, sha, cache_day)
do nothing
