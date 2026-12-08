-- The generation of a unified summary comment, as the marks of its pull request
-- count them.  A publish names the generation it gathered, and its clear
-- matches on it: a mark that lands while the publish is in flight moves the
-- generation, so the clear affects no row and the publish retries instead of
-- clearing the newer mark.  The column never resets, because a row that
-- predates it carries generation 0, which is the generation a first mark moves
-- to 1; no backfill is needed.
alter table orchestration.github_unified_comments
    add column if not exists version bigint not null default 0;
