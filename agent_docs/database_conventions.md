# Database Conventions

## Schema

`code/schema.sql` is the current schema of the database: the Stategraph tables in the schema
`public` and the orchestration tables in the schema `orchestration`, with their columns,
constraints, indexes and functions, as `pg_dump` prints a fresh database migrated to HEAD.
Read it to learn the schema instead of replaying the migrations.

When changing the database, check that the change is idiomatic with respect to the existing schema.
Compare it with the existing tables in `code/schema.sql`: naming (of tables, columns, indexes and
constraints), column types (identifiers, timestamps, JSON), how a closed set of values is expressed,
keys and `ON DELETE` behavior. Do what the schema already does rather than introduce a second way of
doing the same thing.

## Queries

Filter and transform data in SQL, not in OCaml code. Use WHERE clauses and SQL functions. See `code/src/sgs/sql/select_reifier_hcl_subgraph_page.sql` for a well-structured query.

Authorization is the exception, and how far the exception goes depends on what the query would have to transfer.

Where the rows are few or their number is fixed, decide capabilities in OCaml and keep them out of SQL entirely: the query selects the rows the question is asked about (a transaction's tenant, the members of a tenant) and OCaml decides.

Where the row count follows (linearly, or worse) the size of a plan or an apply, a number of transactions, etc. that costs a transfer nobody can bound, the judgement must be in a query. Do not move the capability semantics with it. Reshape the capability in OCaml first, into rules the query can evaluate in a simple manner, and pass those: see `Sg_caps_ops.Db_checks.encode` and `code/src/sgs/sql/select_tx_caps_refusals.sql` for inspiration. The query must stay readable by someone auditing what it authorizes, which means no pattern parsing, no LIKE, and no character in a parameter carrying meaning.

Both shapes leave the matching rules in `code/src/sg_capabilities_ops`. Pushing the judgement to a query creates a second expression of one rule, in which case a differential test - asserting that the query agrees with the OCaml matcher - is mandatory.

## SQL Type Casts

Avoid unnecessary type casts when parameters are already typed via `Pgsql_io.Typed_sql`.

## Pagination

Use cursor-based pagination, not offset-based (never use OFFSET). See `code/src/sgs/sql/select_reifier_hcl_subgraph_page.sql` for the cursor pattern: `and ($cursor IS NULL OR ts.id > $cursor)`.

That pattern is for internal cursors (a server-side walk over a table). An HTTP list endpoint does not hand-roll it: it is served through MQL (`Sgs_mql_paged`, see `agent_docs/api_conventions.md`), which pages any `ORDER BY` over identifiers or field selects for free.

## Migrations

Files in `code/src/sgs_migrations/migrations/` and updates to `sgs_migrations.ml`:
- Are their own commit, in the same pull request as the code change that needs them
- Must be backwards compatible
  - A table whose rows the next evaluation reconstructs may be dropped and recreated, provided the
    migration header argues the rebuild cost and bounds the window. A tree cache qualifies: a sha
    evaluated again inside the retention horizon fetches or builds its tree again. See
    `code/src/terrat/migrations/2026-11-07-add-repo-tree-partitions.sql`.
- Prefer CHECK constraints over triggers (see `code/src/sgs_migrations/migrations/2026-01-23-add-password-authentication.sql`)
- No stray semicolons - only use semicolons to terminate statements
- Go in `code/src/sgs_migrations/migrations/`, whatever schema they change, and are registered by hand at the end of `migrations` in `sgs_migrations.ml`, after the frozen lists (RFD 3223, "Where a new migration goes"). A file without a registration never runs; `dune build @check-migrations` (wired into the `@code/terrat` and `@code/stategraph` aliases and into CI) fails on the drift.
  - A migration runs with `search_path = public`. It names an orchestration object with its schema (`alter table orchestration.work_manifests ...`), and may name objects of both schemas.
  - Never add a migration to `terrat_migrations.ml` or `code/src/terrat/migrations/`: that history is frozen at 4.0.0. An entry appended there lands before the migrations added since, in the one list, and every database migrated by 4.0.0 or later then fails at migrate time with `Consistency_err`. `dune build @check-migrations` fails when a name is added to, removed from, or moved in a frozen list (`scripts/check_migrations_frozen.sh`). Never edit a `*_migrations.frozen` file either: CI (`.github/workflows/lint.yml`) fails a PR that changes or deletes one.
- Are appended to the end of the registry list. The consistency check compares the recorded names positionally (`code/src/data_mig/data_mig.ml`), so an entry inserted anywhere but last makes every already-upgraded database fail at migrate time with `Consistency_err` and `exit 1`. The date in a file name is a convention no tooling checks: the registry already carries out-of-order dates, so a date-order check cannot land without whitelisting that history.
- Must parse with MQL. `Sgs_migrations.run_sql` (and `Terrat_migrations.run_sql`)
  read the file with `Mql.Ast.of_string_multi ~features:Mql.Feature.all` and
  execute what MQL renders from the AST, not the text of the file. The parser
  decides where each statement ends, so a semicolon inside a function body or a
  string literal is not a boundary and a statement needs no blank line after it.
  A migration that MQL cannot read fails the migration stream with `` `Mql_err ``.
- Regenerate `code/schema.sql` (for `code/src/sgs_migrations`, see [Schema](#schema)): run
  `make -C code db-schema` and commit the result in the same commit. CI's
  `make -C code check-db-schema` fails when it is stale. Both targets need the PostgreSQL server
  named by `DB_*`; they migrate a scratch database there, never `DB_NAME`.

When the database schema is changed (e.g. a new table is added, or a row's type is changed), consider whether a new migration must be added;
to migrate the database of existing users to match the new schema.
