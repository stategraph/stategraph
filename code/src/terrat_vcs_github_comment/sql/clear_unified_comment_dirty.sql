-- Clear the owed mark of the unified comment row, provided no mark landed after
-- the one this publish gathered.  The version names that generation: a mark
-- moves it, so this clear affects no row and the caller retries.  The dirty
-- counter goes back to 0, which is the owed flag only and names no generation.
update github_unified_comments
set dirty = 0
where repository = $repository and pull_number = $pull_number and version = $version
returning repository
