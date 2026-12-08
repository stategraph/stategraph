let update_gitlab_token_sql =
  Mql_sql.read "update gitlab_installations set access_token = $access_token_from_terrat_config"

let insert_encryption_key_sql =
  Mql_sql.read "insert into encryption_keys (rank, data) values(0, decode($data, 'base64'))"

(* A long migration must not be timed out. *)
let no_idle_tx_timeout_sql = Mql_sql.read "set idle_in_transaction_session_timeout = 0"

module Migrate = struct
  type tx = Pgsql_io.t

  type 'a t = {
    config : Terrat_config.t;
    storage : Terrat_storage.t;
    tx : 'a;
  }

  type err =
    [ Pgsql_io.err
    | Pgsql_pool.err
    | `Mql_err of Mql.Ast.err
    ]

  (* Alone, this history runs on the old orchestration database of a self-hosted ST (RFD 3223),
     whose tables are in the schema [orchestration]: it records its names there. *)
  let create_migrations_table_sql_text =
    Mql_sql.read
      "create table if not exists orchestration.migrations (date timestamp default now(), name \
       varchar(256) primary key)"

  let create_migrations_table_sql = Pgsql_io.Typed_sql.(sql /^ create_migrations_table_sql_text)

  let add_migration_sql_text =
    Mql_sql.read "insert into orchestration.migrations (name) values($name)"

  let add_migration_sql = Pgsql_io.Typed_sql.(sql /^ add_migration_sql_text /% Var.varchar "name")

  let get_migrations_sql_text =
    Mql_sql.read "select name from orchestration.migrations order by date asc for update"

  (* Get all the migrations but also lock the table so that no other migrations
     may happen at the same time. *)
  let get_migrations_sql = Pgsql_io.Typed_sql.(sql // Ret.varchar /^ get_migrations_sql_text)

  let tx { config; storage; tx = _ } f =
    let open Abb.Future.Infix_monad in
    Pgsql_pool.with_conn storage ~f:(fun db ->
        let open Abbs_fc.Infix_result_monad in
        (* Ensure we do not get timed out on a long operation *)
        let idle_tx_sql = Pgsql_io.Typed_sql.(sql /^ no_idle_tx_timeout_sql) in
        Pgsql_io.Prepared_stmt.execute db idle_tx_sql
        >>= fun () ->
        let open Abb.Future.Infix_monad in
        Pgsql_io.tx db ~f:(fun () ->
            (* Handling errors here as well is to make the type checker happy
               because it gets confused as to what [f] can return and what [tx]
               can return *)
            f { config; storage; tx = db }
            >>= function
            | Ok _ as r -> Abb.Future.return r
            | Error ((`Migration_err #err | `Consistency_err _) as err) -> Abbs_fc.return_err err))
    >>= function
    | Ok _ as r -> Abb.Future.return r
    | Error (#err as err) -> Abbs_fc.return_err (`Migration_err err)
    | Error ((`Migration_err #err | `Consistency_err _) as err) -> Abbs_fc.return_err err

  let get_migrations { config = _; storage = _; tx = db } =
    let open Abbs_fc.Infix_result_monad in
    Pgsql_io.Prepared_stmt.execute db create_migrations_table_sql
    >>= fun () -> Pgsql_io.Prepared_stmt.fetch db get_migrations_sql ~f:CCFun.id

  let add_migration { config = _; storage = _; tx = db } name =
    Pgsql_io.Prepared_stmt.execute db add_migration_sql name

  let start_migration _ name =
    Logs.info (fun m -> m "Performing migration for %s" name);
    Abb.Future.return ()

  let complete_migration _ name =
    Logs.info (fun m -> m "Completed migration for %s" name);
    Abb.Future.return ()

  let list_migrations _ ms =
    Logs.info (fun m -> m "Migrations to perform");
    CCList.iter (fun name -> Logs.info (fun m -> m "%s" name)) ms;
    Abb.Future.return ()
end

module Mig = Data_mig.Make (Migrate)

(* [Terrat_migrations_ex_*] each name a closed error row, which does not hold
   [`Mql_err].  Widen one into [Migrate.err] here, at the three places that call
   into that library. *)
let widen_ex_err f =
  let open Abb.Future.Infix_monad in
  f >>| CCResult.map_err (fun err -> (err :> Migrate.err))

(* The statements of one migration.  {!Mql_sql} decides where a statement ends, so a
   semicolon inside a function body or a string literal is not a boundary and the
   file needs no blank line after a statement -- which is what the old
   [CCString.split ~by:";\n\n"] needed, and why [Pgsql_io.split_statements] is
   still written that way.  MQL also discards comments, so [Pgsql_io.clean_string]
   has nothing left to remove.

   What executes is what MQL renders from the AST, not the text of the file: every
   migration makes a round trip through MQL, and one MQL cannot read is an
   error.

   The history is frozen at R (RFD 3223): it runs when a database converts to R,
   or is created.  Each entry runs in its transaction, and MQL writes the
   statements without [CONCURRENTLY]: a start that stops in an entry rolls it
   back, and the next start runs it again.  An index build then blocks the
   writes to its table until the entry commits; on a database of a release
   before R, the servers stop for the upgrade. *)
let read_stmts = Mql_sql.read_multi_result ~variables:false ~concurrently:`Dropped

(* [sql_contents] is read here, where [run_sql] is applied to its blob, so the
   whole migration stream is parsed once when [migrations] below is built.
   [mode] is how the history declared the entry before R: every entry now runs
   in its transaction (see [read_stmts]). *)
let run_sql ?(mode = `Tx) sql_contents =
  let stmts = read_stmts sql_contents in
  fun { Migrate.config = _; storage = _; tx = db } ->
    let conn ~f =
      let open Abbs_fc.Infix_result_monad in
      match mode with
      | `Tx | `Notx | `Async -> f db >>| fun () -> `Sync
    in
    match stmts with
    | Ok stmts ->
        conn ~f:(fun db ->
            Abbs_fc.List_result.iter
              ~f:(fun stmt ->
                let open Abbs_fc.Infix_result_monad in
                let open Pgsql_io in
                Logs.info (fun m -> m "Performing SQL operation: %s" stmt);
                (* Ensure we do not get timed out on a long operation *)
                let idle_tx_sql = Typed_sql.(sql /^ no_idle_tx_timeout_sql) in
                Prepared_stmt.execute db idle_tx_sql
                >>= fun () ->
                let stmt_sql = Typed_sql.(sql /^ stmt) in
                Prepared_stmt.execute db stmt_sql)
              stmts)
    | Error err -> Abbs_fc.return_err (`Mql_err err)

let add_encryption_key { Migrate.config = _; storage = _; tx = db } =
  let open Abbs_fc.Infix_result_monad in
  let key = Mirage_crypto_rng.generate 64 in
  let insert_encryption_key =
    Pgsql_io.Typed_sql.(
      sql /^ insert_encryption_key_sql /% Var.(ud (text "data") Base64.encode_exn))
  in
  Pgsql_io.Prepared_stmt.execute db insert_encryption_key key >>| fun () -> `Sync

let add_gitlab_token_from_config { Migrate.config; storage = _; tx = db } =
  let open Abbs_fc.Infix_result_monad in
  let module Gc = Terrat_config.Gitlab in
  let add_gitlab_token_from_config () =
    Pgsql_io.Typed_sql.(
      sql /^ update_gitlab_token_sql /% Var.text "access_token_from_terrat_config")
  in
  match Terrat_config.gitlab config with
  | Some gc ->
      let access_token = Gc.access_token gc in
      Pgsql_io.Prepared_stmt.execute db (add_gitlab_token_from_config ()) access_token
      >>| fun () -> `Sync
  | None -> Abbs_fc.return_ok `Sync

(* The repo tree tables become daily range partitions on [cache_day].  This migration is
   [run_sql] for its static schema -- drop the two views, drop and recreate the two parents and
   their default partitions, recreate the views -- and an OCaml body around it, because the two
   day partitions it seeds are named by a rule it shares with the daily retention task
   ([Terrat_repo_tree_retention_partitions]): the migration body issues the transaction guards first --
   [set local timezone = 'UTC'], under which the day bounds render, and [set local lock_timeout],
   the operator's [DB_LOCK_TIMEOUT] ([Terrat_config.db_lock_timeout]) and the cap the DDL waits on
   a conflicting holder -- then runs the schema above, whose statements must not re-set them
   ([set local] is transaction-scoped and last-writer-wins), then seeds the current day and the
   next for both parents with
   [if not exists], so a re-run over a database that already carries them is a no-op.  The body
   runs inside the transaction [Migrate.tx] opened: [now()] is transaction-stable, so the bounds
   and the DDL agree. *)
let add_repo_tree_partitions mig =
  let open Abbs_fc.Infix_result_monad in
  Terrat_repo_tree_retention_partitions.set_transaction_guards
    mig.Migrate.tx
    ~lock_timeout:(Terrat_config.db_lock_timeout mig.Migrate.config)
  >>= fun () ->
  run_sql [%blob "migrations/2026-11-07-add-repo-tree-partitions.sql"] mig
  >>= fun (`Sync | `Async _) ->
  Terrat_repo_tree_retention_partitions.ensure_horizon_partitions
    mig.Migrate.tx
    ~parent:"repo_trees"
  >>= fun _ ->
  Terrat_repo_tree_retention_partitions.ensure_horizon_partitions
    mig.Migrate.tx
    ~parent:"repo_tree_builds"
  >>| fun _ -> `Sync

let rename_public_schema_to_orchestration_sql =
  Mql_sql.read [%blob "migrations/2026-12-03-rename-public-schema-to-orchestration.sql"]

(* The catalog gives the statements, and quotes each name in them with [format('%I')]: the objects
   to move are those that the database holds. *)
let rename_public_schema_to_orchestration { Migrate.config = _; storage = _; tx = db } =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch
    db
    Pgsql_io.Typed_sql.(sql // Ret.text /^ rename_public_schema_to_orchestration_sql)
    ~f:CCFun.id
  >>= fun stmts ->
  Abbs_fc.List_result.iter
    ~f:(fun stmt ->
      Logs.info (fun m -> m "Performing SQL operation: %s" stmt);
      Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ Pgsql_io.clean_string stmt))
    stmts
  >>| fun () -> `Sync

let migrations =
  [
    ("initial-tables", run_sql [%blob "migrations/2021-12-03-initial-tables.sql"]);
    ("add-github-installation", run_sql [%blob "migrations/2021-12-29-add-github-installation.sql"]);
    ("add-github-unlock", run_sql [%blob "migrations/2022-04-19-add-github-unlock.sql"]);
    ("add-github-merged-sha", run_sql [%blob "migrations/2022-04-26-add-merged-sha.sql"]);
    ("add-github-merged_at", run_sql [%blob "migrations/2022-04-26-add-merged_at.sql"]);
    ("drop-plan-text", run_sql [%blob "migrations/2022-05-01-remove-plan-text.sql"]);
    ("add-unsafe-apply", run_sql [%blob "migrations/2022-09-01-add-unsafe-apply.sql"]);
    ("add-access-denied", run_sql [%blob "migrations/2022-10-29-add-access-denied.sql"]);
    ("add-drift", run_sql [%blob "migrations/2023-01-30-add-drift-tables.sql"]);
    ("add-drift-unlock", run_sql [%blob "migrations/2023-02-14-add-drift-unlock.sql"]);
    ("add-encryption-keys-table", run_sql [%blob "migrations/2023-02-22-add-encryption-keys.sql"]);
    ("add-encryption-key", add_encryption_key);
    ( "add-github-account-status",
      run_sql [%blob "migrations/2023-05-15-add-github-account-status.sql"] );
    ("add-lock-policy", run_sql [%blob "migrations/2023-05-17-add-lock-policy.sql"]);
    ("add-lock-policy-none", run_sql [%blob "migrations/2023-05-20-add-lock-policy-none.sql"]);
    ( "remove-github-repo-constraint",
      run_sql [%blob "migrations/2023-08-02-remove-github-repo-constraint.sql"] );
    ( "add-base-sha-to-github-dirspaces-pkey",
      run_sql [%blob "migrations/2023-11-09-add-base-sha-to-github-dirspaces-pkey.sql"] );
    ("refactor-users", run_sql [%blob "migrations/2023-09-25-refactor-users.sql"]);
    ("refactor-user-sessions", run_sql [%blob "migrations/2023-09-25-refactor-user-sessions.sql"]);
    ( "refactor-user-sessions-user-agent",
      run_sql [%blob "migrations/2023-09-25-refactor-user-sessions-user-agent.sql"] );
    ("remove-github-users-id", run_sql [%blob "migrations/2023-09-25-remove-github-users-id.sql"]);
    ( "make-user-session-token-autogen",
      run_sql [%blob "migrations/2023-09-26-make-user-session-token-autogen.sql"] );
    ("add-pull-request-title", run_sql [%blob "migrations/2023-10-10-add-pull-request-title.sql"]);
    ( "add-user-track-on-work-manifest",
      run_sql [%blob "migrations/2023-11-15-add-user-track-on-work-manifest.sql"] );
    ( "add-user-track-on-pull-request",
      run_sql [%blob "migrations/2023-11-15-add-user-track-on-pull-request.sql"] );
    ( "add-user-installations-table",
      run_sql [%blob "migrations/2023-11-18-add-user-installations-table.sql"] );
    ("add-tasks-table", run_sql [%blob "migrations/2023-12-18-add-tasks-table.sql"]);
    ( "add-json-dirspaces-to-work-manifests",
      run_sql [%blob "migrations/2024-01-02-add-json-dirspaces-to-work-manifests.sql"] );
    ( "add-work-manifest-run-kind",
      run_sql [%blob "migrations/2024-02-02-add-work-manifest-run-kind.sql"] );
    ("add-github-code-index-table", run_sql [%blob "migrations/2024-02-05-add-code-index-table.sql"]);
    ( "add-index-work-manifests",
      run_sql [%blob "migrations/2024-02-07-add-index-work-manifest-table.sql"] );
    ( "add-code-index-created_at",
      run_sql [%blob "migrations/2024-02-14-add-code-index-created_at.sql"] );
    ( "add-drift-schedule-updated_at",
      run_sql [%blob "migrations/2024-03-02-add-drift-schedule-updated_at.sql"] );
    ("add-drift-tag-query", run_sql [%blob "migrations/2024-03-06-add-drift-tag-query.sql"]);
    ("add-repo-setup-flag", run_sql [%blob "migrations/2024-03-28-add-repo-setup-flag.sql"]);
    ( "add-work-manifest-environment",
      run_sql [%blob "migrations/2024-04-22-add-work-manifest-environment.sql"] );
    ("add-work-manifest-steps", run_sql [%blob "migrations/2024-08-02-add-work-manifest-steps.sql"]);
    ("add-flow-states", run_sql [%blob "migrations/2024-08-11-add-flow-states.sql"]);
    ("add-config-builder", run_sql [%blob "migrations/2024-09-15-add-config-builder-tables.sql"]);
    ("add-step-output-table", run_sql [%blob "migrations/2024-10-11-add-step-output-table.sql"]);
    ( "remake-step-output-table",
      run_sql [%blob "migrations/2024-11-22-remake-step-output-table.sql"] );
    ( "add-has_changes-to-plans",
      run_sql [%blob "migrations/2024-12-07-add-has_changes-to-plans.sql"] );
    ("add-trial-columns", run_sql [%blob "migrations/2025-01-14-add-trial-columns.sql"]);
    ( "add-multiple-drift-schedules",
      run_sql [%blob "migrations/2025-02-15-add-multiple-drift-schedules.sql"] );
    ("add-gatekeeping", run_sql [%blob "migrations/2025-03-30-add-gatekeeping.sql"]);
    ("add-tiers", run_sql [%blob "migrations/2025-04-05-add-tiers.sql"]);
    ("add-users2-tables", run_sql [%blob "migrations/2025-04-07-refactor-user-tables.sql"]);
    ("add-tree-builder", run_sql [%blob "migrations/2025-04-11-add-tree-builder.sql"]);
    ( "refactor-rename-core-tables",
      run_sql [%blob "migrations/2025-04-21-refactor-rename-core-tables.sql"] );
    ( "refactor-remove-core-table-views",
      run_sql [%blob "migrations/2025-04-21-refactor-delete-core-table-views.sql"] );
    ( "add-work-manifest-runs-on",
      run_sql [%blob "migrations/2025-04-29-add-work-manifest-runs-on.sql"] );
    ( "refactor-prep-github-vcs-mapping",
      run_sql [%blob "migrations/2025-04-28-refactor-prep-for-github-vcs-mapping.sql"] );
    ( "refactor-fill-in-missing-github-maps",
      run_sql [%blob "migrations/2025-05-01-refactor-fill-in-missing-github-maps.sql"] );
    ("add-repo-tree-id-column", run_sql [%blob "migrations/2025-05-13-add-repo-tree-id-column.sql"]);
    ( "refactor-fill-in-missing-core-ids",
      fun { Migrate.config; storage; tx = _ } ->
        Abbs_fc.return_ok
          (`Async (fun _ -> widen_ex_err (Terrat_migrations_ex_150.fill_in_all (config, storage))))
    );
    ( "refactor-remove-null-constraints-on-core-tables",
      run_sql [%blob "migrations/2025-05-19-refactor-remove-null-constraints.sql"] );
    ( "refactor-add-pkey-indexes",
      run_sql ~mode:`Async [%blob "migrations/2025-05-19-refactor-add-pkey-indexes.sql"] );
    ( "refactor-add-core-table-constraints",
      run_sql [%blob "migrations/2025-05-21-refactor-add-core-table-constraints.sql"] );
    ( "refactor-swap-primary-keys",
      run_sql [%blob "migrations/2025-05-01-refactor-swap-primary-keys.sql"] );
    ( "refactor-drop-legacy-github-columns",
      run_sql [%blob "migrations/2025-05-02-refactor-remove-old-columns.sql"] );
    ("fix-slow-applied-dirspace-query", run_sql [%blob "migrations/2025-05-25-fix-slow-queries.sql"]);
    ("add-gitlab-user-tables", run_sql [%blob "migrations/2025-06-09-add-gitlab-user-tables.sql"]);
    ( "add-gitlab-installations",
      run_sql [%blob "migrations/2025-06-16-add-gitlab-installations.sql"] );
    ( "add-pull-request-complete-column",
      run_sql [%blob "migrations/2025-06-30-add-pull-request-complete-column.sql"] );
    ( "add-pull-request-query-indices",
      run_sql ~mode:`Async [%blob "migrations/2025-07-01-add-pull-request-query-indices.sql"] );
    ( "refactor-github-dirspace-locking-phase-1",
      run_sql [%blob "migrations/2025-07-07-refactor-github-dirspace-locking-phase-1.sql"] );
    ( "refactor-github-dirspace-locking-phase-2",
      run_sql [%blob "migrations/2025-07-07-refactor-github-dirspace-locking-phase-2.sql"] );
    ( "refactor-github-dirspace-locking-phase-3.1",
      fun { Migrate.config; storage; tx = _ } ->
        Abbs_fc.return_ok
          (`Async (fun _ -> widen_ex_err (Terrat_migrations_ex_568.run_github (config, storage))))
    );
    ( "refactor-gihtub-dirspace-locking-phase-3.2",
      run_sql [%blob "migrations/2025-07-09-refactor-github-dirspace-locking-phase-3.sql"] );
    ( "refactor-gitlab-dirspace-locking-phase-1",
      run_sql [%blob "migrations/2025-07-14-refactor-gitlab-dirspace-locking-phase-1.sql"] );
    ( "refactor-gitlab-dirspace-locking-phase-2",
      fun { Migrate.config; storage; tx = _ } ->
        Abbs_fc.return_ok
          (`Async (fun _ -> widen_ex_err (Terrat_migrations_ex_568.run_gitlab (config, storage))))
    );
    ( "refactor-gitlab-dirspace-locking-phase-3",
      run_sql [%blob "migrations/2025-07-14-refactor-gitlab-dirspace-locking-phase-3.sql"] );
    ( "fix-make-gitlab-tables-closer-to-github",
      run_sql [%blob "migrations/2025-07-15-fix-make-gitlab-tables-match-github-closer.sql"] );
    ( "refactor-manage-github-maps-via-triggers",
      run_sql [%blob "migrations/2025-07-22-refactor-manage-github-maps-via-triggers.sql"] );
    ( "fix-gitlab-installation-state",
      run_sql [%blob "migrations/2025-07-21-fix-gitlab-installation-state.sql"] );
    ("add-github-emails-table", run_sql [%blob "migrations/2025-08-19-add-emails-table.sql"]);
    ("add-comment-tracking", run_sql [%blob "migrations/2025-08-20-add-comment-tracking.sql"]);
    ( "fix-missing-repository-mappings",
      run_sql [%blob "migrations/2025-08-21-fix-missing-repository-mappings.sql"] );
    ( "refactor-gates-primary-key",
      run_sql [%blob "migrations/2025-09-04-refactor-gates-primary-key.sql"] );
    ("add-primary-email-field", run_sql [%blob "migrations/2025-09-09-add-primary-email-field.sql"]);
    ("fix-drift-unlock-abort-wm", run_sql [%blob "migrations/2025-09-09-fix-drift-unlock.sql"]);
    ("fix-unlocked-prs", run_sql [%blob "migrations/2025-09-23-fix-unlocked-prs.sql"]);
    ( "add-repo-created_at-index",
      run_sql ~mode:`Async [%blob "migrations/2025-09-23-add-repo-created_at-index.sql"] );
    ("add-kv-store", run_sql [%blob "migrations/2025-09-17-add-kv-store.sql"]);
    ("add-access-token-table", run_sql [%blob "migrations/2025-09-24-add-access-token-table.sql"]);
    ( "refactor-gitlab-access-tokens",
      run_sql [%blob "migrations/2025-10-06-refactor-gitlab-tokens.sql"] );
    ("add-gitlab-token-from-config", add_gitlab_token_from_config);
    ("add-stacks", run_sql [%blob "migrations/2025-10-22-add-stacks.sql"]);
    ("add-plans-cleanup-idx", run_sql [%blob "migrations/2025-11-04-add-plans-cleanup-idx.sql"]);
    ("add-kv-store-caps", run_sql [%blob "migrations/2025-11-05-add-kv-store-caps.sql"]);
    ("refactor-work-manifests", run_sql [%blob "migrations/2025-07-24-refactor-work-manifests.sql"]);
    ("add-builder-tables", run_sql [%blob "migrations/2025-07-24-add-builder-tables.sql"]);
    ("add-drift-branch", run_sql [%blob "migrations/2026-01-08-add-drift-branch.sql"]);
    ( "delete-existing-repo-tree-cache",
      run_sql [%blob "migrations/2026-03-19-delete-repo-tree-cache.sql"] );
    ( "extend-repo-configs-with-history",
      run_sql [%blob "migrations/2026-07-05-extend-repo-configs-with-history.sql"] );
    ("add-tasks-user-id", run_sql [%blob "migrations/2026-07-23-add-tasks-user-id.sql"]);
    ("add-repo-tree-builds", run_sql [%blob "migrations/2026-07-21-add-repo-tree-builds.sql"]);
    ( "add-pull-request-sha-indices",
      run_sql ~mode:`Async [%blob "migrations/2026-08-21-add-pull-request-sha-indices.sql"] );
    ( "add-work-manifests-pending-index",
      run_sql ~mode:`Async [%blob "migrations/2026-09-03-add-work-manifests-pending-index.sql"] );
    ( "add-unified-comment-tracking",
      run_sql [%blob "migrations/2026-07-21-add-unified-comment-tracking.sql"] );
    ( "add-unified-comment-workflow-step-output-index",
      run_sql
        ~mode:`Async
        [%blob "migrations/2026-07-22-add-unified-comment-workflow-step-output-index.sql"] );
    ( "add-unified-comment-output-details",
      run_sql [%blob "migrations/2026-07-23-add-unified-comment-output-details.sql"] );
    ( "pin-gitlab-installations-map-trigger-search-path",
      run_sql [%blob "migrations/2026-09-09-pin-gitlab-installations-map-trigger-search-path.sql"]
    );
    ( "add-compute-node-queued-state",
      run_sql [%blob "migrations/2026-09-01-add-compute-node-queued-state.sql"] );
    ( "add-compute-node-id-default",
      run_sql [%blob "migrations/2026-09-02-add-compute-node-id-default.sql"] );
    ( "add-work-manifest-start-sha",
      run_sql [%blob "migrations/2026-09-21-add-work-manifest-start-sha.sql"] );
    ("add-job-restart-of", run_sql [%blob "migrations/2026-09-21-add-job-restart-of.sql"]);
    ( "add-job-restart-of-index",
      run_sql ~mode:`Async [%blob "migrations/2026-09-21-add-job-restart-of-index.sql"] );
    ( "add-repo-tree-build-producer",
      run_sql [%blob "migrations/2026-09-22-add-repo-tree-build-producer.sql"] );
    ( "add-work-manifest-run-refs",
      run_sql [%blob "migrations/2026-09-22-add-work-manifest-run-refs.sql"] );
    ( "add-github-pull-request-dirspace-summaries",
      run_sql [%blob "migrations/2026-09-23-add-github-pull-request-dirspace-summaries.sql"] );
    ( "add-github-pull-request-dirspace-summaries-work-manifest",
      run_sql
        [%blob "migrations/2026-09-24-add-github-pull-request-dirspace-summaries-work-manifest.sql"]
    );
    ("add-pruned-dirspaces", run_sql [%blob "migrations/2026-09-22-add-pruned-dirspaces.sql"]);
    ("add-github-app", run_sql [%blob "migrations/2026-09-28-add-github-app.sql"]);
    ( "add-work-manifest-dispatched-at",
      run_sql [%blob "migrations/2026-10-22-add-work-manifest-dispatched-at.sql"] );
    ( "add-job-work-manifest-work-manifest-index",
      run_sql [%blob "migrations/2026-10-23-add-job-work-manifest-work-manifest-index.sql"] );
    ( "add-compute-node-work-created-index",
      run_sql [%blob "migrations/2026-10-23-add-compute-node-work-created-index.sql"] );
    ( "drop-compute-node-work-wm-state-index",
      run_sql [%blob "migrations/2026-10-23-drop-compute-node-work-wm-state-index.sql"] );
    ("add-job-continuation-of", run_sql [%blob "migrations/2026-11-04-add-job-continuation-of.sql"]);
    ( "add-drift-schedule-restart-on-change",
      run_sql [%blob "migrations/2026-11-06-add-drift-schedule-restart-on-change.sql"] );
    ("add-repo-tree-partitions", add_repo_tree_partitions);
    ("add-broadcasts", run_sql [%blob "migrations/2026-11-17-add-broadcasts.sql"]);
    ( "add-installation-deletions",
      run_sql [%blob "migrations/2026-11-19-add-installation-deletions.sql"] );
    ( "add-gitlab-installation-uninstalled",
      run_sql [%blob "migrations/2026-11-23-add-gitlab-installation-uninstalled.sql"] );
    ("rename-public-schema-to-orchestration", rename_public_schema_to_orchestration);
  ]

let run config storage = Mig.run { Migrate.config; storage; tx = () } migrations
