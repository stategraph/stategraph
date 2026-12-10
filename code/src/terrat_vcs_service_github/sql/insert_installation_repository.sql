-- Every webhook runs this statement first, and an evaluation of the same
-- repository can hold the row of the repository until its transaction ends
-- (select_repository_for_update.sql).  The statement takes no lock on a row
-- that already holds these values: the update selects the row only when a
-- value differs, and [on conflict do nothing] does not lock the row it finds.
-- Only a new repository or a changed one waits for the holder.
with
updated as (
    update github_installation_repositories as r
    set (installation_id, name, owner) = ($installation_id, $name, $owner)
    where r.id = $id
          and (r.installation_id, r.name, r.owner) is distinct from ($installation_id, $name, $owner)
    returning r.id
)
insert into github_installation_repositories (
       id,
       installation_id,
       name,
       owner
)
select $id, $installation_id, $name, $owner
where not exists (select 1 from updated)
on conflict (id) do nothing
