-- A row that is already there is kept as it is, and no row is locked: the first store of a path of
-- a commit on a day decides its id for that day, whichever producer made it.  An update would lock
-- the rows until the end of the transaction of the store: the runners of one drift run all store
-- the tree of the commit that they checked out, and each one would wait for the whole start of the
-- one before.  A re-store by the same producer brings the same tree: a tree read from the forge
-- depends only on the commit, and a tree builder script must give the same output for one commit.
-- A tree of the other producer is not stored over it either: [store_repo_tree] in
-- terrat_vcs_provider2.ml says when one commit gets a tree of each producer.
insert into repo_trees (sha, path, changed, id, installation, cache_day)
select
        x.sha,
        x.path,
        x.changed,
        x.id,
        gim.core_id,
        current_date
from unnest(
  $installation_ids,
  $shas,
  $paths,
  $changed,
  $id
) as x(installation_id, sha, path, changed, id)
inner join github_installations_map as gim
      on gim.installation_id = x.installation_id
on conflict (installation, sha, cache_day, path)
do nothing
