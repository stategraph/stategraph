let src = Logs.Src.create "migrations"

module Logs = (val Logs.src_log src : Logs.LOG)

(* A long migration must not be timed out. *)
let no_idle_tx_timeout_sql = Mql_sql.read "set idle_in_transaction_session_timeout = 0"

type run_err =
  [ `Migration_err of [ Pgsql_io.err | Pgsql_pool.err | `Mql_err of Mql.Ast.err ]
  | `Consistency_err of Data_mig.Error.Consistency.t
  ]
[@@deriving show]

type err =
  [ run_err
  | `Config_err of
    (Terrat_config.err
    [@printer fun fmt err -> Format.pp_print_string fmt (Terrat_config.show_err err)])
  ]
[@@deriving show]

module Migrate = struct
  type tx = Pgsql_io.t

  (* The orchestration entries of the one list run with the configuration and the pool of the
     orchestration path. *)
  type orchestration = {
    terrat_config : Terrat_config.t;
    terrat_storage : Terrat_storage.t;
  }

  type 'a t = {
    storage : Pgsql_pool.t;
    orchestration : orchestration;
    within_tx : Pgsql_io.t option;
        (** The transaction of the caller, in which every entry runs: [None], each entry runs in a
            transaction of its own. *)
    tx : 'a;
  }

  type err =
    [ Pgsql_io.err
    | Pgsql_pool.err
    | `Mql_err of Mql.Ast.err
    ]

  let create_migrations_table_sql_text =
    Mql_sql.read
      "create table if not exists public.migrations (date timestamp default now(), name \
       varchar(256) primary key)"

  let create_migrations_table_sql = Pgsql_io.Typed_sql.(sql /^ create_migrations_table_sql_text)

  (* [clock_timestamp()]: the names that one transaction records keep their order, which
     [get_migrations] reads by date.  [now()] would give them one time. *)
  let add_migration_sql_text =
    Mql_sql.read "insert into public.migrations (date, name) values (clock_timestamp(), $name)"

  let add_migration_sql = Pgsql_io.Typed_sql.(sql /^ add_migration_sql_text /% Var.varchar "name")

  let get_migrations_sql_text =
    Mql_sql.read "select name from public.migrations order by date asc for update"

  (* Get all the migrations but also lock the table so that no other migrations
     may happen at the same time. *)
  let get_migrations_sql = Pgsql_io.Typed_sql.(sql // Ret.varchar /^ get_migrations_sql_text)

  let tx { storage; orchestration; within_tx; tx = _ } f =
    let open Abb.Future.Infix_monad in
    match within_tx with
    | Some db -> f { storage; orchestration; within_tx; tx = db }
    | None -> (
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
                f { storage; orchestration; within_tx; tx = db }
                >>= function
                | Ok _ as r -> Abb.Future.return r
                | Error ((`Migration_err #err | `Consistency_err _) as err) ->
                    Abbs_fc.return_err err))
        >>= function
        | Ok _ as r -> Abb.Future.return r
        | Error (#err as err) -> Abbs_fc.return_err (`Migration_err err)
        | Error ((`Migration_err #err | `Consistency_err _) as err) -> Abbs_fc.return_err err)

  let get_migrations { storage = _; orchestration = _; within_tx = _; tx = db } =
    let open Abbs_fc.Infix_result_monad in
    Pgsql_io.Prepared_stmt.execute db create_migrations_table_sql
    >>= fun () -> Pgsql_io.Prepared_stmt.fetch db get_migrations_sql ~f:CCFun.id

  let add_migration { storage = _; orchestration = _; within_tx = _; tx = db } name =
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

(* The statements of one migration.  {!Mql_sql} decides where a statement ends, so a
   semicolon inside a function body or a string literal is not a boundary and the
   file needs no blank line after a statement -- which is what the old
   [CCString.split ~by:";\n\n"] needed, and why [Pgsql_io.split_statements] is
   still written that way.  MQL also discards comments, so [Pgsql_io.clean_string]
   has nothing left to remove.

   What executes is what MQL renders from the AST, not the text of the file: every
   migration makes a round trip through MQL, and one MQL cannot read is an
   error. *)
let read_stmts = Mql_sql.read_multi_result ~variables:false

(* The statements of one migration, on [db]. *)
let exec_stmts db stmts =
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
    stmts

(* [sql] is read here, where [run_sql] is applied to its blob, so the whole
   migration stream is parsed once when [migrations] below is built. *)
let run_sql ?(mode = `Tx) sql =
  let stmts = read_stmts sql in
  fun { Migrate.storage; orchestration = _; within_tx = _; tx = db } ->
    let conn ~f =
      let open Abbs_fc.Infix_result_monad in
      match mode with
      | `Tx -> f db >>| fun () -> `Sync
      | `Notx -> Pgsql_pool.with_conn storage ~f >>| fun () -> `Sync
      | `Async -> Abbs_fc.return_ok (`Async (fun _ -> Pgsql_pool.with_conn storage ~f))
    in
    match stmts with
    | Ok stmts -> conn ~f:(fun db -> exec_stmts db stmts)
    | Error err -> Abbs_fc.return_err (`Mql_err err)

(* An entry of the frozen lists (RFD 3223).  They run when a database converts to R, or is
   created.  Each entry runs in its transaction, and MQL writes the statements without
   [CONCURRENTLY]: a start that stops in an entry rolls it back, and the next start runs it again.
   An index build then blocks the writes to its table until the entry commits; on a database of a
   release before R, the servers stop for the upgrade.  [mode] is how the history declared the
   entry before R. *)
let frozen_sql ?(mode = `Tx) sql =
  let stmts = Mql_sql.read_multi_result ~variables:false ~concurrently:`Dropped sql in
  fun { Migrate.storage = _; orchestration = _; within_tx = _; tx = db } ->
    match (mode, stmts) with
    | (`Tx | `Notx | `Async), Ok stmts ->
        let open Abbs_fc.Infix_result_monad in
        exec_stmts db stmts >>| fun () -> `Sync
    | (`Tx | `Notx | `Async), Error err -> Abbs_fc.return_err (`Mql_err err)

let restore_masked_sensitive_values_sql =
  [%blob "./migrations/2026-11-13-restore-masked-sensitive-values.sql"]

let restore_masked_sensitive_values = run_sql restore_masked_sensitive_values_sql

(* The schema [orchestration] and the extension [btree_gin] in [public], before the first entry of
   the orchestration history (RFD 3223, "Two schemas").  That history creates [btree_gin] without a
   schema, which would put it in [orchestration], the first schema of its path: this entry creates it
   in [public] first.  MQL reads no [create schema], thus that statement runs as text. *)
let create_schema_orchestration_sql = "create schema if not exists orchestration"
let set_local_search_path_public_sql = Mql_sql.set ~local:true ~name:"search_path" "public"
let create_btree_gin_sql = Mql_sql.read "create extension if not exists btree_gin"

let create_schema_orchestration { Migrate.storage = _; orchestration = _; within_tx = _; tx = db } =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.execute
    db
    Pgsql_io.Typed_sql.(sql /^ Pgsql_io.clean_string create_schema_orchestration_sql)
  >>= fun () ->
  Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ set_local_search_path_public_sql)
  >>= fun () ->
  Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ create_btree_gin_sql)
  >>| fun () -> `Sync

(* The Stategraph history, frozen at R (RFD 3223, "The one list").  Its entries run as
   {!frozen_sql}. *)
let stategraph_migrations =
  let run_sql = frozen_sql in
  [
    ("initial-tables", run_sql [%blob "./migrations/2025-10-25-add-initial-tables.sql"]);
    ("add-user-tables", run_sql [%blob "./migrations/2025-12-08-add-user-tables.sql"]);
    ("add-transactions", run_sql [%blob "./migrations/2025-12-09-add-transactions.sql"]);
    ("add-raw-state", run_sql [%blob "./migrations/2025-12-12-add-raw-state-table.sql"]);
    ("add-oauth2-sessions", run_sql [%blob "./migrations/2026-01-17-add-oauth2-sessions-table.sql"]);
    ( "add-users2-auth-columns",
      run_sql [%blob "./migrations/2026-01-17-add-users2-auth-columns.sql"] );
    ("add-users-avatar-url", run_sql [%blob "./migrations/2026-01-18-add-users-avatar-url.sql"]);
    ( "drop-resources-provider-not-null",
      run_sql [%blob "./migrations/2026-01-20-drop-resources-provider-not-null.sql"] );
    ("add-system-settings", run_sql [%blob "./migrations/2026-01-21-add-system-settings.sql"]);
    ( "add-password-authentication",
      run_sql [%blob "./migrations/2026-01-23-add-password-authentication.sql"] );
    ("add-user-admin-column", run_sql [%blob "./migrations/2026-01-24-add-user-admin-column.sql"]);
    ("add-user-deleted-state", run_sql [%blob "./migrations/2026-01-24-add-user-deleted-state.sql"]);
    ( "add-mode-to-resources-primary-key",
      run_sql [%blob "./migrations/2026-01-27-add-mode-to-primary-key-resources.sql"] );
    ( "add-transaction-log-idx",
      run_sql [%blob "./migrations/2026-01-27-add-transaction-log-idx.sql"] );
    ( "add-states-deleted-columns",
      run_sql [%blob "./migrations/2026-02-06-add-states-deleted-columns.sql"] );
    ("add-gap-analysis-jobs", run_sql [%blob "./migrations/2026-02-09-add-gap-analysis-jobs.sql"]);
    ("add-hcl", run_sql [%blob "./migrations/2026-02-04-add-hcl.sql"]);
    ("add-revisions", run_sql [%blob "./migrations/2026-02-08-add-revisions.sql"]);
    ("add-tasks", run_sql [%blob "./migrations/2026-02-14-add-tasks.sql"]);
    ("add-task-results", run_sql [%blob "./migrations/2026-02-15-add-tasks-results.sql"]);
    ( "add-transaction-previews",
      run_sql [%blob "./migrations/2026-02-15-add-transaction-previews.sql"] );
    ("add-remote-state-ref", run_sql [%blob "./migrations/2026-02-17-add-ref-state-to-hcl-refs.sql"]);
    ( "drop-sync-hcl-refs-trigger",
      run_sql [%blob "./migrations/2026-02-18-drop-sync-hcl-refs-trigger.sql"] );
    ( "add-hcl-remote-state-id",
      run_sql [%blob "./migrations/2026-02-18-add-hcl-remote-state-id.sql"] );
    ( "add-transaction-log-unique-indices",
      run_sql [%blob "./migrations/2026-02-20-add-transaction-log-unique-indices.sql"] );
    ( "add-upsert-tx-logs-function",
      run_sql [%blob "./migrations/2026-02-20-add-upsert-tx-logs-function.sql"] );
    ( "add-reifier-performance-indexes",
      run_sql [%blob "./migrations/2026-02-20-add-reifier-performance-indexes.sql"] );
    ( "add-transaction-subgraphs",
      run_sql [%blob "./migrations/2026-02-22-add-transaction-subgraphs.sql"] );
    ( "add-hcl-refs-cone-index",
      run_sql [%blob "./migrations/2026-02-22-add-hcl-refs-cone-index.sql"] );
    ( "add-hcl-subgraph-function",
      run_sql [%blob "./migrations/2026-02-22-add-hcl-subgraph-function.sql"] );
    ( "drop-hcl-subgraph-function",
      run_sql [%blob "./migrations/2026-02-22-drop-hcl-subgraph-function.sql"] );
    ( "add-previewing-committing-states",
      run_sql [%blob "./migrations/2026-02-23-add-previewing-committing-states.sql"] );
    ("add-outputs-address", run_sql [%blob "./migrations/2026-02-23-add-outputs-address.sql"]);
    ("drop-raw-states-table", run_sql [%blob "./migrations/2026-02-24-drop-raw-states-table.sql"]);
    ( "alter-instances-index-key-to-jsonb",
      run_sql [%blob "./migrations/2026-02-24-alter-instances-index-key-to-jsonb.sql"] );
    ( "add-hcl-module-input-refs",
      run_sql [%blob "./migrations/2026-03-03-add-hcl-module-input-refs.sql"] );
    ( "fix-data-source-addresses",
      run_sql [%blob "./migrations/2026-03-10-fix-data-source-addresses.sql"] );
    ("add-tfvar", run_sql [%blob "./migrations/2026-03-13-add-tfvar.sql"]);
    ( "add-tfvar-tx-log-upsert",
      run_sql [%blob "./migrations/2026-03-16-add-tfvar-tx-log-upsert.sql"] );
    ( "drop-upsert-tx-logs-function",
      run_sql [%blob "./migrations/2026-03-23-drop-upsert-tx-logs-function.sql"] );
    ("add-fq-address", run_sql [%blob "./migrations/2026-03-28-add-fq-address.sql"]);
    ("rename-module-path", run_sql [%blob "./migrations/2026-03-28-rename-module-path.sql"]);
    ("rename-hcl-address", run_sql [%blob "./migrations/2026-03-28-rename-hcl-address.sql"]);
    ("add-hcl-module-inputs", run_sql [%blob "./migrations/2026-03-30-add-hcl-module-inputs.sql"]);
    ("tfvar-node-type", run_sql [%blob "./migrations/2026-04-01-tfvar-node-type.sql"]);
    ("add-task-results-idx", run_sql [%blob "./migrations/2026-04-02-add-task-results-idx.sql"]);
    ("add-hcl-module-source", run_sql [%blob "./migrations/2026-04-03-add-hcl-module-source.sql"]);
    ("add-files", run_sql [%blob "./migrations/2026-04-02-add-files.sql"]);
    ( "add-files-module-address",
      run_sql [%blob "./migrations/2026-04-16-add-files-module-address.sql"] );
    ( "backfill-files-module-address",
      run_sql [%blob "./migrations/2026-04-16-backfill-files-module-address.sql"] );
    (* Refactor ids *)
    ("add-files-id", run_sql [%blob "./migrations/2026-04-20-add-files-id.sql"]);
    (* Raw refs for local-module-output bridging *)
    ("add-hcl-refs-raw-refs", run_sql [%blob "./migrations/2026-04-20-add-hcl-refs-raw-refs.sql"]);
    (* CREATE INDEX CONCURRENTLY must run outside the migration transaction. *)
    ( "add-instances-fq-resource-address-idx",
      run_sql
        ~mode:`Async
        [%blob "./migrations/2026-04-23-add-instances-fq-resource-address-idx.sql"] );
    (* Move [files] PK from (state_id, filepath) to (state_id, id) so that two
       module instances sharing a filepath don't collapse. *)
    ("files-pk-on-id", run_sql [%blob "./migrations/2026-04-24-files-pk-on-id.sql"]);
    (* Drop the transaction_logs filepath-based unique index for file rows;
       node_id is now the uniqueness key. *)
    ( "drop-tx-logs-file-filepath-idx",
      run_sql [%blob "./migrations/2026-04-24-drop-tx-logs-file-filepath-idx.sql"] );
    (* Partial index that powers the per-file module_source lookup in
       select_reifier_subgraph_page.sql. CREATE INDEX CONCURRENTLY must run
       outside the migration transaction. *)
    ( "add-hcl-state-id-module-address-idx",
      run_sql ~mode:`Async [%blob "./migrations/2026-04-28-add-hcl-state-id-module-address-idx.sql"]
    );
    (* Expression index on resources for the index-stripped fq_address used by
       insert_reifier_state_subgraph.sql to match HCL template addresses
       (which lack the [key] index suffix) without a per-row regexp_replace.
       NOTE: superseded by 2026-04-29 migration below, which drops this index
       and replaces it with a plain (state_id, fq_address) index on a new
       HCL-shaped fq_address column. The blob is kept to preserve migration
       history for systems that already applied it. *)
    ( "add-resources-state-id-module-address-idx",
      run_sql
        ~mode:`Async
        [%blob "./migrations/2026-04-28-add-resources-state-id-module-address-idx.sql"] );
    (* Re-shape resources/instances address columns so the HCL-template form
       lives on its own fq_address column and can be joined to hcl.fq_address
       with plain equality. Promotes the existing fq_address (full, with
       module-path indices) to be the primary [address], drops legacy short
       columns, and backfills the new fq_address by stripping '[...]' from
       the existing addresses. *)
    ( "restructure-state-address-columns",
      run_sql [%blob "./migrations/2026-04-29-restructure-state-address-columns.sql"] );
    (* Concurrent btree index on (state_id, fq_address) for both resources
       and instances; powers the index-free state<->HCL equality join. *)
    ( "add-state-fq-address-idx",
      run_sql ~mode:`Async [%blob "./migrations/2026-04-29-add-state-fq-address-idx.sql"] );
    (* Add a generic JSONB params column on transactions for per-transaction
       execution parameters (e.g. skip_refresh -> -refresh=false on terraform
       plan).  Default '{}' keeps existing rows compatible. *)
    ("add-transaction-params", run_sql [%blob "./migrations/2026-04-30-add-transaction-params.sql"]);
    (* module_address: nullable -> NOT NULL with '' as the root-module
       sentinel.  Lets joins use plain = (mergeable / hashable) instead of
       IS NOT DISTINCT FROM, which fell out of the join key as a post-join
       filter and caused a 21s row blow-up in the cone iteration. *)
    ( "module-address-not-null",
      run_sql [%blob "./migrations/2026-04-30-module-address-not-null.sql"] );
    (* Partial concurrent index on hcl_refs(state_id, id) WHERE ref_state_id
       IS NULL — supports same_committed_hcl_refs in the cone CTE, which
       previously seq-scanned + disk-sorted the entire table. *)
    ( "add-hcl-refs-same-state-idx",
      run_sql ~mode:`Async [%blob "./migrations/2026-04-30-add-hcl-refs-same-state-idx.sql"] );
    (* Capture the addresses named by every node's depends_on attribute as a
       separate column on hcl.  These are intentionally not part of [refs]
       (so cone/blast does not pull depends_on targets into the subgraph),
       but the reifier needs them at reify time to rewrite each node's
       depends_on to retain only entries whose target ended up in the
       subgraph by other means. *)
    ( "add-hcl-depends-on-addresses",
      run_sql [%blob "./migrations/2026-04-30-add-hcl-depends-on-addresses.sql"] );
    (* [transaction_subgraphs.boundary_inline]: per-row JSON map carrying the
       slice of boundary state the row needs to inline as literals into its
       HCL.  Null when no substitution applies.  The mark and sweep makes no depth
       cut, so it has no boundary to substitute and [sql/subgraph2/write.sql] never
       fills this column; the per-row rewriter reads null and no-ops. *)
    ( "add-transaction-subgraphs-boundary-inline",
      run_sql [%blob "./migrations/2026-04-30-add-transaction-subgraphs-boundary-inline.sql"] );
    (* Single-migration create+populate+swap that lands hcl_refs in the
       structured-edges shape (new PK, structured columns, no raw_refs).
       Backfill re-parses each hcl row's AST through the same
       [edges_of_references] helper apply_tx uses live, so migrated rows
       match what new code would have written.  See {!Sgs_migrations_ex_685}. *)
    ( "hcl-refs-structured-edges",
      fun { Migrate.storage = _; orchestration = _; within_tx = _; tx = db } ->
        Sgs_migrations_ex_685.run db );
    (* Sgs_migrations_ex_685's create+populate+swap rebuilds hcl_refs via
       [drop table ... cascade] + rename, which re-installs only the PK, the
       FK, and hcl_refs_state_ref_idx.  Three partial ref_state_id indexes
       were dropped with the old table; this restores them as a new
       migration.  CREATE INDEX CONCURRENTLY must run outside the migration
       transaction. *)
    ( "restore-hcl-refs-indexes",
      run_sql ~mode:`Async [%blob "./migrations/2026-05-19-restore-hcl-refs-indexes.sql"] );
    (* Append-only cost snapshots: every cost computation writes a new
       [cost_snapshots] row plus one [cost_snapshot_resources] row per
       resource.  Columns [kind]/[tx_id]/[source] are populated only by
       [kind='current']/[source='estimate'] in Phase 1; [kind='planned'] +
       [tx_id] become live with the preview-time cost delta in Phase 3, and
       additional [source] values reserve room for v2 reconciliation against
       real cloud bills.  [tenant_id]/[tags]/[cloud_resource_id] are
       denormalized at write time so the Phase 2 tenant rollups and tag
       groupings need no backfill. *)
    ("add-cost-snapshots", run_sql [%blob "./migrations/2026-05-19-add-cost-snapshots.sql"]);
    (* Distributed scheduler: schedules table read by Sgs_service_scheduler / Dist_scheduler. *)
    ("add-schedules", run_sql [%blob "./migrations/2026-05-29-add-schedules.sql"]);
    (* Actual cloud spend in FOCUS format (FinOps Open Cost & Usage Spec),
       landed by the out-of-band DuckDB ETL in [code/src/focus_etl]; the OCaml
       app only ever reads this table.  tenant_id / provider are denormalized
       onto every row so providers/tenants coexist and rollups group by them
       without a join; the ETL's idempotent trailing-window DELETE+INSERT is
       keyed on source_id (added just below by [add-focus-billing-source-id]) so
       one source's reload never disturbs another's.  Promoted FOCUS columns
       (periods, the four cost measures, service/resource/region/account
       dimensions, [tags]) are what downstream actual-vs-estimated features
       filter/group/SUM on; [focus_raw] keeps the whole original row so a new
       FOCUS column needs no migration. *)
    ("add-focus-billing", run_sql [%blob "./migrations/2026-06-06-add-focus-billing.sql"]);
    (* Per-tenant FOCUS billing sources (DB-driven config replacing the env-var
       path) and source_id on focus_billing, which becomes the per-source reload
       key so a tenant can run many sources (incl. several of one provider)
       without their windows clobbering each other.  Sources table first --
       focus_billing.source_id references it. *)
    ( "add-focus-billing-sources",
      run_sql [%blob "./migrations/2026-06-06-add-focus-billing-sources.sql"] );
    ( "add-focus-billing-source-id",
      run_sql [%blob "./migrations/2026-06-06-add-focus-billing-source-id.sql"] );
    (* Singleton schedule that drives the scheduler-based FOCUS sync (kind
       handled by Sgs_focus_sync_dispatch); seeded once here. *)
    ( "add-focus-sync-schedule",
      run_sql [%blob "./migrations/2026-06-06-add-focus-sync-schedule.sql"] );
    (* Cost attribution (#868): two derived tables rebuilt by
       Sgs_focus_attribution after every FOCUS sync.  [resource_cloud_ids] is
       the managed-resource -> cloud-identifier index (independent of the
       pricing pipeline, which only records ids for resources it priced);
       [focus_billing_attribution] classifies every focus_billing line as
       attributed / unmanaged / unallocated, its ON DELETE CASCADE riding the
       ETL's trailing-window reload.  matcher_version on both makes better
       matching a recompute, never a migration. *)
    ( "add-focus-billing-attribution",
      run_sql [%blob "./migrations/2026-06-11-add-focus-billing-attribution.sql"] );
    (* Phase 1 security schema: [security_scans] scan envelope +
       [security_scan_findings] per-finding rows, plus source-location
       columns on [resources] for L1 line translation.  Driven by
       [Sgs_security_job] / [Sgs_security_pipeline] / [Sgs_security_store]. *)
    ("add-security-schema", run_sql [%blob "./migrations/2026-06-09-add-security-schema.sql"]);
    (* Durable workflow engine tables backing a future Postgres Dwork.S store. *)
    ("add-dwork-tables", run_sql [%blob "./migrations/2026-06-05-add-dwork-tables.sql"]);
    (* System-wide default capabilities granted to users, stored in
       system_settings under the key 'default_user_caps'.  Users span multiple
       tenants, so this is a global setting rather than a per-tenant column.
       JSONB object keyed by capability name; default enables
       access-token-create, access-token-refresh, commit, and preview. *)
    ( "add-default-user-caps-setting",
      run_sql [%blob "./migrations/2026-06-11-add-default-user-caps-setting.sql"] );
    (* Per-user capabilities (JSONB object keyed by capability name).  Backfills
       the 'admin' capability onto every is_admin user, and likewise onto the
       access tokens of admin users. *)
    ("add-users-capabilities", run_sql [%blob "./migrations/2026-06-11-add-users-capabilities.sql"]);
    (* Drop the now-redundant users.is_admin column.  Admin privileges live in
       the per-user [capabilities] JSONB ('admin' capability), backfilled by
       add-users-capabilities above. *)
    ("drop-user-admin-column", run_sql [%blob "./migrations/2026-06-16-drop-user-admin-column.sql"]);
    ( "add-transaction-subgraph-gc-schedule",
      run_sql
        ~mode:`Async
        [%blob "./migrations/2026-06-16-add-transaction-subgraph-gc-schedule.sql"] );
    (* Full (tenant_id, created_at desc) index for the tenant transaction
       listing (select_tx_page.sql).  The existing tenant/created_at index is
       partial (open transactions only), so the all-states listing seq-scanned +
       sorted.  transaction_logs needs no new index: tx_id lookups already ride
       the leading column of transaction_logs_tx_id_action_object_type_idx.
       CREATE INDEX CONCURRENTLY must run outside the migration transaction. *)
    ( "add-transactions-tenant-created-at-idx",
      run_sql
        ~mode:`Async
        [%blob "./migrations/2026-06-28-add-transactions-tenant-created-at-idx.sql"] );
    (* Serves the per-state actuals read (#830) without scanning the tenant's
       whole bill; partial because only attributed rows carry a state_id.
       CREATE INDEX CONCURRENTLY must run outside the migration transaction. *)
    ( "add-focus-attribution-state-idx",
      run_sql ~mode:`Async [%blob "./migrations/2026-06-12-add-focus-attribution-state-idx.sql"] );
    (* Revert the transaction_subgraph GC: keep every transaction's
       transaction_subgraphs rows indefinitely (they back the run screen and
       security).  Removes the seeded 'transaction_subgraph_gc' schedule and the
       partial open-transactions index that only served the GC's conflict probe.
       DROP INDEX CONCURRENTLY must run outside the migration transaction. *)
    ( "remove-transaction-subgraph-gc",
      run_sql ~mode:`Async [%blob "./migrations/2026-06-30-remove-transaction-subgraph-gc.sql"] );
    (* Add the 'previewed' transaction state, sitting between 'previewing' and
       'committing' in the lifecycle open -> previewing -> previewed ->
       committing -> committed.  Like the other non-terminal states its rows keep
       completed_at NULL. *)
    ("add-previewed-state", run_sql [%blob "./migrations/2026-07-05-add-previewed-state.sql"]);
    (* Terminal state for an apply (commit) that ran and failed, distinct from the generic
       'failed' produced by a preview/plan failure. Reached only from 'committing'. *)
    ( "add-failed-committed-state",
      run_sql [%blob "./migrations/2026-07-05-add-failed-committed-state.sql"] );
    (* Schema for the per-tx (plan-time) security impact: the lifecycle-FK indexes
       (first_seen_scan_id, resolved_scan_id) on security_scan_findings the
       planned-scan abort/GC cleanup probes. *)
    ( "add-security-tx-impact-schema",
      run_sql ~mode:`Async [%blob "./migrations/2026-06-22-add-security-tx-impact-schema.sql"] );
    (* Tracks HCL entries tainted by a failed-committed apply: they must plan as changed until a
       successful commit clears them. *)
    ("add-hcl-tainted", run_sql [%blob "./migrations/2026-07-05-add-hcl-tainted.sql"]);
    (* Add a generated [module_] column to outputs (mirroring resources.module_)
       so the remote-module state-subgraph join can equi-join outputs by module
       path instead of an O(remote_modules x outputs) prefix-LIKE cartesian. *)
    ("add-outputs-module", run_sql [%blob "./migrations/2026-07-04-add-outputs-module.sql"]);
    (* Per-HCL-row [${path.*}]-anchored attribute metadata (attr/kind/suffix), detected at
       tx-log time and consumed by reification to rewrite persisted path values. *)
    ("add-hcl-path-attrs", run_sql [%blob "./migrations/2026-07-09-add-hcl-path-attrs.sql"]);
    (* Per-tx read cache for the reified subgraph page reader: materializes the
       select_reifier_subgraph_page.sql enrichment once at generation so bundle
       downloads become a (tx_id, cursor_id) range scan instead of re-running 7
       CTEs over the whole tx's transaction_logs on every page. Populated by
       Sgs_bundler.generate_subgraph; GC'd on tx terminal states and hard-delete. *)
    ( "add-transaction-subgraph-nodes",
      run_sql [%blob "./migrations/2026-07-14-add-transaction-subgraph-nodes.sql"] );
    (* The reified canon placement (md5-dir + basename) of an escaping file read, on the files table
       so reification from committed state (the post-apply re-plan) can locate the staged bytes. *)
    ("add-files-placement", run_sql [%blob "./migrations/2026-07-17-add-files-placement.sql"]);
    (* A preview's plan has no inherent size bound, so storing it as one jsonb value hits
       PostgreSQL's 1GB per-value ceiling on a large enough config. Mirrors the (task_id, idx) shape
       already used by task_results so a preview can be split across rows. *)
    ( "add-transaction-previews-idx",
      run_sql [%blob "./migrations/2026-07-18-add-transaction-previews-idx.sql"] );
    (* A preview's plan arrives from the actuator already base64-encoded, so the stored JSON used to
       encode it a second time. Dropping that layer changes the stored shape, and base64-of-base64
       is itself valid base64, so a stale row cannot be told from a current one by inspection --
       left in place it would decode to base64 text where the CLI expects plan bytes and hand a
       corrupt plan to tofu. Previews are re-derivable, so discard them and let the read miss:
       [Sg_tx_preview_db.fetch] returns Not_found and the user re-runs the plan. *)
    ( "clear-stale-transaction-previews",
      run_sql [%blob "./migrations/2026-07-19-clear-stale-transaction-previews.sql"] );
    ("add-hcl-hints", run_sql [%blob "./migrations/2026-07-22-add-hcl-hints.sql"]);
    (* The placement columns named a staging bucket the reified read located by having tofu recompute
       [md5(canon)] at plan time. The reifier emits the bundle path as a literal now, and
       [Sg_bundle_paths.classify] derives it on both the staging and the read side, so there is
       nothing left to store. *)
    ("drop-files-placement", run_sql [%blob "./migrations/2026-07-29-drop-files-placement.sql"]);
    (* The 'admin' capability became a tenant-scoped object, so the stored booleans are rewritten
       into the new shape; existing admins keep the access they had. *)
    ("scope-admin-capability", run_sql [%blob "./migrations/2026-07-29-scope-admin-capability.sql"]);
    (* The state hash id is per-(tx, state), not per-state, so it cannot be joined at read time. The
       page reader was rebuilding the whole-tx mangler on every page to answer it per row; carry it
       on the row instead. *)
    ( "add-subgraph-node-state-hash-id",
      run_sql [%blob "./migrations/2026-07-29-add-subgraph-node-state-hash-id.sql"] );
    (* A file's bundle destination can depend on the canonical path expression carried by the HCL row
       that reads it, which the page reader could only see when the two shared a page. Resolve it
       once at generation and store it on the file row. *)
    ( "add-subgraph-file-targets",
      run_sql [%blob "./migrations/2026-07-29-add-subgraph-file-targets.sql"] );
    (* Stategraph's own schema version for a state's HCL-derived data. Representation changes that
       are computed from the original config (hcl.file_refs, path_attrs, hints) cannot be back-filled
       by SQL, so the migration for them is a re-import; this records which representation a state's
       data is at so a client can tell it is behind. Defaults to 0 against a
       [Sg_state_schema_version.version] of 1, so every existing state reads as behind. *)
    ( "add-states-schema-version",
      run_sql [%blob "./migrations/2026-07-30-add-states-schema-version.sql"] );
    (* The client's state schema version, recorded on the transaction that carried its entries, so an
       import-shaped apply can stamp it onto the states it rewrites. *)
    ( "add-transactions-schema-version",
      run_sql [%blob "./migrations/2026-07-30-add-transactions-schema-version.sql"] );
    (* RFD 1377: the transaction-log action for a tfvar that must never be committed, never seed the
       subgraph, and be masked in MQL. *)
    ("add-tfvar-ephemeral", run_sql [%blob "./migrations/2026-08-10-add-tfvar-ephemeral.sql"]);
    (* The #1409 tenant-administration schema, as one migration: the tenant_users join timestamp the
       cursor-paginated members list orders by, the tenants.name floor the rename endpoint needs, the
       emailed-invitation tables (state owned here so accepting is one transaction with the membership
       insert), and the access_tokens.kind that makes browser sign-ins revocable login sessions. *)
    ( "add-tenant-administration",
      run_sql [%blob "./migrations/2026-07-30-add-tenant-administration.sql"] );
    (* A [for_each] instance key was rendered into the stored address without the quotes tofu writes
       it with, so an instance sat at [foo[a]] rather than [foo["a"]] -- an address Terraform cannot
       parse, and one that will not match the [previous_address] a move is reported under. The
       renderer is fixed alongside this; the migration rewrites the rows it already wrote. *)
    ( "quote-foreach-index-keys",
      run_sql [%blob "./migrations/2026-08-11-quote-foreach-index-keys.sql"] );
    (* Terrateam VCS installation -> tenant mapping: the anchor for tenant-scoping MQL reads of
       the orchestration tables. *)
    ( "add-tenant-vcs-installations",
      run_sql [%blob "./migrations/2026-08-09-add-tenant-vcs-installations.sql"] );
    (* A collected file's on-disk permission bits. [archive_file] hashes each zip member's mode along
       with its bytes, so staging every file at one mode moves the archive's hash off what tofu
       computes over the same tree. Defaults to 0o600 -- what the actuator stages today -- so an
       existing row keeps its current behavior until the schema-version re-import supplies the real
       mode. *)
    ("add-files-mode", run_sql [%blob "./migrations/2026-08-11-add-files-mode.sql"]);
    (* hcl_refs' key did not include [ref_state_id], so a consumer reading two remote states that
       export the same output name in one expression wrote two rows that differed only in that
       column and [insert_remote_refs]' [on conflict do nothing] dropped the second.  Replaces the
       primary key with a NULLS NOT DISTINCT unique index over the same columns plus
       [ref_state_id].  CREATE INDEX CONCURRENTLY must run outside the migration transaction. *)
    ( "hcl-refs-unique-with-ref-state",
      run_sql ~mode:`Async [%blob "./migrations/2026-08-14-hcl-refs-unique-with-ref-state.sql"] );
    (* base_capabilities seeds itself from the current capabilities column, so it must run AFTER
       scope-admin-capability has rewritten the admin booleans into their tenant-scoped object shape
       -- otherwise base would capture a boolean admin that no longer deserializes into
       Sgs_session_caps_admin.t option. Keep these two entries adjacent and in this order, after
       scope-admin-capability. *)
    ( "add-users-base-capabilities",
      run_sql [%blob "./migrations/2026-07-01-add-users-base-capabilities.sql"] );
    ("add-caps-group-rules", run_sql [%blob "./migrations/2026-07-01-add-caps-group-rules.sql"]);
    (* Alters the table [add-caps-group-rules] created, so it must run after it. *)
    ( "tenant-scope-caps-group-rules",
      run_sql [%blob "./migrations/2026-08-26-tenant-scope-caps-group-rules.sql"] );
    (* Run-detail (tx detail) storage: per-resource plan operations persisted at preview-finalize
       (the run-detail plan tree and the tx list/detail plan summaries), and the tx -> apply-task
       link the Apply tab resolves the captured apply stdout through. *)
    ("add-tx-detail", run_sql [%blob "./migrations/2026-08-10-add-tx-detail.sql"]);
    (* Tells the session JWT signing key apart from the pre-RS256 HMAC secrets that
       share the table. The RSA row is written by the server on first boot, not
       here: postgres cannot generate an RSA key. *)
    ( "add-encryption-key-type",
      run_sql [%blob "./migrations/2026-09-04-add-encryption-key-type.sql"] );
    (* RFD 584: the [refresh] action and object_type ids for the log entry a plan appends when the
       configuration has not changed, so a data source whose result moved still opens a
       transaction. *)
    ("add-refresh-tx-log", run_sql [%blob "./migrations/2026-08-15-add-refresh-tx-log.sql"]);
    (* RFD 2172: whether the walk must seed a block whatever the change is -- a [terraform_data]
       whose [triggers_replace] is [timestamp()] and its kin.  The rule was the client's; the
       column is where the engine's answer lands, and the walk filters on it. *)
    ( "add-hcl-unconditional-seed",
      run_sql [%blob "./migrations/2026-09-11-add-hcl-unconditional-seed.sql"] );
    (* The capability columns in the decision-tree shape, the backfill that fills them from the
       columns they replace, and the constraint that says every row has one. Keep the three adjacent
       and in this order: each needs what the one before it did, and the backfill reads
       [base_capabilities], so they must also run after [add-users-base-capabilities]. *)
    ("add-capability-trie", run_sql [%blob "./migrations/2026-09-17-add-capability-trie.sql"]);
    ( "backfill-capability-trie",
      fun { Migrate.storage = _; orchestration = _; within_tx = _; tx = db } ->
        Sgs_migrations_ex_capability_trie.run db );
    ( "capability-trie-not-null",
      run_sql [%blob "./migrations/2026-09-17-capability-trie-not-null.sql"] );
    (* [misses] on [schedules]: how many times a task has triggered with nobody registered to run
       it. The dispatcher records a miss on every trigger, re-runs the task on its next schedule,
       and deletes the row at three. *)
    ("schedule-misses", run_sql [%blob "./migrations/2026-10-04-schedule-misses.sql"]);
    (* RFD 1008 Phase 0: [hcl_hints] and [transaction_hints].  A hint becomes node-local and
       body-relative and the server expands it, and that expansion writes rows for nodes outside the
       transaction.  [hcl.hints] cannot hold them without breaking the property that no runtime code
       writes an [hcl] row outside [tx_rows]. *)
    ("add-hcl-hints-tables", run_sql [%blob "./migrations/2026-09-18-add-hcl-hints-tables.sql"]);
    (* RFD 1008 Phase 1: [tf_modules], [tf_module_hcl] and [tf_module_hcl_refs].  The place where a
       module body lives once, whatever calls it.  Nothing writes them until Phase 2. *)
    ("add-tf-module-tables", run_sql [%blob "./migrations/2026-09-23-add-tf-module-tables.sql"]);
    (* RFD 1008 Phase 2: a module body is stored one time, and a call names the module it reaches.
       The log gets the object types of a body block, a module and the file reads of a call; an edge
       names the child call it enters; [filepath_refs] names a reader by its call path and its id. *)
    ("add-module-bodies", run_sql [%blob "./migrations/2026-09-24-add-module-bodies.sql"]);
    (* RFD 1008 Phase 2: a taint is per call site, thus [hcl_tainted] names a block by its call path
       and its body id, with the foreign keys of [filepath_refs]. *)
    ("hcl-tainted-call-path", run_sql [%blob "./migrations/2026-09-24-hcl-tainted-call-path.sql"]);
    (* RFD 1008 Phase 2: the committed blocks of a body that name an address, which the instances
       whose stored hints a delete can change are found from. *)
    ( "tf-module-hcl-refs-ref-idx",
      run_sql [%blob "./migrations/2026-09-25-tf-module-hcl-refs-ref-idx.sql"] );
    (* RFD 1008 Phase 2: the rows of [transaction_hints] that a walk wrote for the instances of a
       body block, so that the apply knows whether it has to make them itself. *)
    ( "transaction-hints-instance",
      run_sql [%blob "./migrations/2026-09-25-transaction-hints-instance.sql"] );
    (* RFD 1008 Phase 3: a module is a scope of the revision, with its scope hash and the hashes of
       its nodes, beside the root scope of [revision_hashes]. *)
    ( "add-tf-module-revision-tables",
      run_sql [%blob "./migrations/2026-09-30-add-tf-module-revision-tables.sql"] );
    (* RFD 1008 Phase 3: the fileset hint, on each read of a member of a folder and in the
       [filesets] channel of the [hcl_hints] row of the instance. *)
    ("add-fileset-hints", run_sql [%blob "./migrations/2026-09-30-add-fileset-hints.sql"]);
    (* RFD 2716: the map of remote state address to outputs refs on a body row of [tf_module_hcl].
       The body row carries the map and never a resolved state id; see the comment in the file. *)
    ( "add-tf-module-hcl-remote-tf-state-refs",
      run_sql [%blob "./migrations/2026-10-14-add-tf-module-hcl-remote-tf-state-refs.sql"] );
    ("drop-oauth2-sessions", run_sql [%blob "./migrations/2026-11-03-drop-oauth2-sessions.sql"]);
    (* The 'commit-reserved' transaction state, the orchestration's commit lock on a transaction its
       apply is about to commit; see the comment in the file. *)
    ( "add-tx-commit-reserved-state",
      run_sql [%blob "./migrations/2026-10-30-add-tx-commit-reserved-state.sql"] );
    (* The metadata of a transaction: the pull request of its orchestrated apply, and the hold of
       its commit while that pull request is open; see the comment in the file. *)
    ("add-tx-metadata", run_sql [%blob "./migrations/2026-11-06-add-tx-metadata.sql"]);
    ("restore-masked-sensitive-values", restore_masked_sensitive_values);
    (* The kind of a synthesized scaffolding node, as a column: the read of the
       lifted [import] [id] chains matched the node id as text, which RFD 1008
       forbids SQL to do.  See the migration for the one writer and the NULL rule. *)
    ( "add-subgraph-node-synthesized-kind",
      run_sql [%blob "./migrations/2026-11-18-add-subgraph-node-synthesized-kind.sql"] );
    ("add-tenant-retention", run_sql [%blob "./migrations/2026-11-19-add-tenant-retention.sql"]);
    (* The last entry of the Stategraph history: the orchestration history runs next. *)
    ("create-schema-orchestration", create_schema_orchestration);
  ]

(* Each value that [restore-masked-sensitive-values] cannot restore: its state and its address. *)
let select_sensitive_placeholders_sql =
  Mql_sql.read
    {|
select s.id::text, s.name, s.workspace, x.address
from (
    select h.state_id, h.fq_address as address
    from hcl h
    where h.data -> 0 ->> 'type' = 'variable'
      and h.data -> 0 -> 'attrs' @> '[{"sensitive": true}]'
      and h.data -> 0 -> 'attrs' @> '[{"default": "__SENSITIVE__"}]'
    union all
    select b.state_id, b.source || ' ' || b.fq_address as address
    from tf_module_hcl b
    where b.data -> 0 ->> 'type' = 'variable'
      and b.data -> 0 -> 'attrs' @> '[{"sensitive": true}]'
      and b.data -> 0 -> 'attrs' @> '[{"default": "__SENSITIVE__"}]'
    union all
    select tv.state_id, tv.var_address as address
    from tfvars tv
    where tv.data = '"__SENSITIVE__"'::jsonb
) x
join states s on s.id = x.state_id
where s.deleted_at is null
order by s.id, x.address
|}

let select_sensitive_placeholders () =
  Pgsql_io.Typed_sql.(
    sql
    //
    (* state_id *)
    Ret.text
    //
    (* name *)
    Ret.text
    //
    (* workspace *)
    Ret.text
    //
    (* address *)
    Ret.text
    /^ select_sensitive_placeholders_sql)

(* Log each stored sensitive value that is still the MQL mask.  The report does not stop the boot:
   a failed read is logged and the server starts. *)
let warn_sensitive_placeholders storage =
  let open Abb.Future.Infix_monad in
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Pgsql_io.Prepared_stmt.fetch
        db
        (select_sensitive_placeholders ())
        ~f:(fun state_id name workspace address -> (state_id, name, workspace, address)))
  >>| function
  | Ok rows ->
      CCList.iter
        (fun (state_id, name, workspace, address) ->
          Logs.warn (fun m ->
              m
                "SENSITIVE_PLACEHOLDER : state_id=%s : name=%s : workspace=%s : address=%s : the \
                 stored value is \"__SENSITIVE__\" and no committed transaction holds the real \
                 value. Run 'stategraph import tf --hcl --overwrite' from a checkout of the \
                 applied configuration of this state."
                state_id
                name
                workspace
                address))
        rows
  | Error (#Pgsql_io.err as err) ->
      Logs.err (fun m -> m "SENSITIVE_PLACEHOLDER_REPORT_ERR : %a" Pgsql_io.pp_err err)
  | Error (#Pgsql_pool.err as err) ->
      Logs.err (fun m -> m "SENSITIVE_PLACEHOLDER_REPORT_ERR : %a" Pgsql_pool.pp_err err)

(* The orchestration path of one entry of the orchestration history: [orchestration] first, for
   the transaction only. *)
let set_local_orchestration_path_sql =
  Mql_sql.read "select set_config('search_path', 'orchestration, public', true)"

let set_local_orchestration_path () =
  Pgsql_io.Typed_sql.(sql // Ret.text /^ set_local_orchestration_path_sql)

(* An entry of the orchestration history, as an entry of the one list.  It runs with the
   orchestration path, and [Data_mig] records it in [public.migrations], which the runner names
   with its schema. *)
let in_orchestration (name, migration) =
  ( "terrateam/" ^ name,
    fun {
          Migrate.storage = _;
          orchestration = { Migrate.terrat_config; terrat_storage };
          within_tx;
          tx = db;
        }
      ->
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch db (set_local_orchestration_path ()) ~f:CCFun.id
      >>= fun _ ->
      migration
        { Terrat_migrations.Migrate.config = terrat_config; storage = terrat_storage; tx = db }
      >>| function
      | `Sync -> `Sync
      (* In the transaction of the caller, the conversion of an ST or an S: the rows that the
         background part fills come from the orchestration database, which ran it, or there are
         none. *)
      | `Async _ when CCOption.is_some within_tx -> `Sync
      | `Async async ->
          `Async
            (fun _ ->
              async
                {
                  Terrat_migrations.Migrate.config = terrat_config;
                  storage = terrat_storage;
                  tx = ();
                }) )

let orchestration_migrations = CCList.map in_orchestration Terrat_migrations.migrations

(* The one list up to its last frozen orchestration entry. *)
let frozen_migrations = stategraph_migrations @ orchestration_migrations

(* The one list: the Stategraph history, the orchestration history, then every new migration. *)
let migrations =
  frozen_migrations
  @ [
      (* The first migration of the one list.  It names the orchestration objects with their
         schema; see the comment in the file. *)
      ( "pin-orchestration-trigger-search-path",
        run_sql [%blob "./migrations/2026-11-16-pin-orchestration-trigger-search-path.sql"] );
      ("drop-terrateam-admin", run_sql [%blob "./migrations/2026-11-16-drop-terrateam-admin.sql"]);
      ( "add-unified-comment-version",
        run_sql [%blob "./migrations/2026-12-04-add-unified-comment-version.sql"] );
      ( "add-work-manifest-comment-work-manifest-index",
        run_sql [%blob "./migrations/2026-12-09-add-work-manifest-comment-work-manifest-index.sql"]
      );
      ( "add-gitlab-comment-tracking",
        run_sql [%blob "./migrations/2026-07-21-add-gitlab-comment-tracking.sql"] );
      ( "add-oauth2-group-renewal",
        run_sql [%blob "./migrations/2026-12-09-add-oauth2-group-renewal.sql"] );
      ( "add-tenant-retention-indexes",
        run_sql ~mode:`Async [%blob "./migrations/2026-12-09-add-tenant-retention-indexes.sql"] );
      ( "add-gitlab-work-manifest-comment-work-manifest-index",
        run_sql
          [%blob "./migrations/2026-12-22-add-gitlab-work-manifest-comment-work-manifest-index.sql"]
      );
      ("add-state-freezes", run_sql [%blob "./migrations/2026-12-18-add-state-freezes.sql"]);
      ("add-module-registry", run_sql [%blob "./migrations/2026-12-19-add-module-registry.sql"]);
      ("add-registry-tokens", run_sql [%blob "./migrations/2026-12-22-add-registry-tokens.sql"]);
      ( "add-registry-run-tokens",
        run_sql [%blob "./migrations/2026-12-22-add-registry-run-tokens.sql"] );
      ( "add-registry-yanked-releases",
        run_sql [%blob "./migrations/2026-12-22-add-registry-yanked-releases.sql"] );
    ]

let names = CCList.map fst migrations

(* The first migration of the one list after the frozen lists. *)
let first_new = CCList.nth_opt names (CCList.length frozen_migrations)
let history_sql = Mql_sql.read "select to_regclass('public.migrations') is not null"
let history () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ history_sql)
let applied_sql = Mql_sql.read "select exists (select 1 from public.migrations where name = $name)"
let applied () = Pgsql_io.Typed_sql.(sql // Ret.boolean /^ applied_sql /% Var.varchar "name")

module Sql = struct
  (* MQL reads none of these statements, thus they run as text. *)

  let orchestration_history_sql =
    Mql_sql.read "select to_regclass('orchestration.migrations') is not null"

  let orchestration_history () =
    Pgsql_io.Typed_sql.(sql // Ret.boolean /^ orchestration_history_sql)

  let orchestration_names () =
    Pgsql_io.Typed_sql.(
      sql // Ret.varchar /^ "select name from orchestration.migrations order by date asc for update")

  (* The rows come after every row of the Stategraph history, in the order of the orchestration
     history, and before the transaction of the adoption: every later migration then sorts after
     them.  [now()] is the time of that transaction, thus the rows share the time between the last
     Stategraph row and it. *)
  let adopt_names () =
    Pgsql_io.Typed_sql.(
      sql
      /^ "insert into public.migrations (date, name) select m.last + (now()::timestamp - m.last) * \
          (s.n::float8 / (s.total + 1)), 'terrateam/' || s.name from (select name, row_number() \
          over (order by date) as n, count(*) over () as total from orchestration.migrations) s, \
          (select max(date) as last from public.migrations) m")

  let drop_orchestration_history = "drop table orchestration.migrations"

  let execute db stmt =
    Pgsql_io.Prepared_stmt.execute db Pgsql_io.Typed_sql.(sql /^ Pgsql_io.clean_string stmt)
end

let first = function
  | true :: _ -> true
  | false :: _ | [] -> false

(* [public.migrations] is read only when it exists: a query that names a missing table fails. *)
let past_frozen db =
  let open Abbs_fc.Infix_result_monad in
  match first_new with
  | None -> Abbs_fc.return_ok false
  | Some name -> (
      Pgsql_io.Prepared_stmt.fetch db (history ()) ~f:CCFun.id
      >>= function
      | true :: _ -> Pgsql_io.Prepared_stmt.fetch db (applied ()) ~f:CCFun.id name >>| first
      | false :: _ | [] -> Abbs_fc.return_ok false)

(* The prefix check of [Data_mig], for the names of [orchestration.migrations]. *)
let rec verify_orchestration_names ~idx ~last_common names list =
  match (names, list) with
  | [], _ -> Ok ()
  | name :: names, (expected, _) :: list when CCString.equal name expected ->
      verify_orchestration_names ~idx:(idx + 1) ~last_common:(Some name) names list
  | name :: _, list ->
      Error
        (`Consistency_err
           {
             Data_mig.Error.Consistency.idx;
             last_common;
             applied = Some name;
             expected = CCOption.map fst (CCList.head_opt list);
           })

(* The adoption step (RFD 3223, "The one list"): a database that ran the orchestration list holds
   its names in [orchestration.migrations], where [Data_mig] does not read them.  The step runs the
   Stategraph history to its end, then writes the names, with the prefix, into [public.migrations],
   and drops [orchestration.migrations], in the transaction that writes the names: of two starts
   that adopt at once, one commits, and the other fails and changes nothing.  A Terrateam server
   of a release before R that starts again after the adoption runs its migrate on its default path:
   [Data_mig] refuses the one list of [public.migrations] before any write.  From R on, the
   Terrateam server runs the one list too. *)
let adopt ctx storage =
  let open Abbs_fc.Infix_result_monad in
  Abbs_fc.Result.map_err
    ~f:(fun err -> `Migration_err err)
    (Pgsql_pool.with_conn storage ~f:(fun db ->
         Pgsql_io.Prepared_stmt.fetch db (Sql.orchestration_history ()) ~f:CCFun.id))
  >>= fun history ->
  match first history with
  | false -> Abbs_fc.return_ok ()
  | true ->
      Abbs_fc.Result.map_err
        ~f:(fun err -> `Migration_err err)
        (Pgsql_pool.with_conn storage ~f:(fun db ->
             Pgsql_io.Prepared_stmt.fetch db (Sql.orchestration_names ()) ~f:CCFun.id))
      >>= fun names ->
      Abb.Future.return
        (verify_orchestration_names ~idx:0 ~last_common:None names Terrat_migrations.migrations)
      >>= fun () ->
      Mig.run ctx stategraph_migrations
      >>= fun () ->
      Abbs_fc.Result.map_err
        ~f:(fun err -> `Migration_err err)
        (Pgsql_pool.with_conn storage ~f:(fun db ->
             Pgsql_io.tx db ~f:(fun () ->
                 Pgsql_io.Prepared_stmt.execute db (Sql.adopt_names ())
                 >>= fun () -> Sql.execute db Sql.drop_orchestration_history)))
      >>| fun () ->
      Logs.info (fun m -> m "Adopted %d orchestration migrations" (CCList.length names))

(* The orchestration configuration of the Stategraph database of [config]. *)
let terrat_config config =
  Abb.Future.return
    (CCResult.map_err
       (fun err -> `Config_err err)
       (Sgs_terrat_config.create
          ~database:(`One_database (Sgs_terrat_config.stategraph_db config))
          ()))

let with_context ?within_tx terrat_config storage ~f =
  let open Abbs_fc.Infix_result_monad in
  Abbs_fc.Result.map_err
    ~f:(fun err -> `Migration_err err)
    (Terrat_storage.try_create terrat_config)
  >>= fun terrat_storage ->
  Abbs_fc.with_finally
    (fun () ->
      f
        {
          Migrate.storage;
          orchestration = { Migrate.terrat_config; terrat_storage };
          within_tx;
          tx = ();
        })
    ~finally:(fun () -> Pgsql_pool.destroy terrat_storage)

let run_frozen config storage db =
  let open Abbs_fc.Infix_result_monad in
  terrat_config config
  >>= fun terrat_config ->
  with_context ~within_tx:db terrat_config storage ~f:(fun ctx ->
      adopt ctx storage >>= fun () -> Mig.run ctx frozen_migrations)

let run_terrat terrat_config storage =
  let open Abbs_fc.Infix_result_monad in
  with_context terrat_config storage ~f:(fun ctx ->
      adopt ctx storage >>= fun () -> Mig.run ctx migrations)

let run config storage =
  let open Abbs_fc.Infix_result_monad in
  terrat_config config
  >>= fun terrat_config ->
  run_terrat terrat_config storage
  >>= fun () ->
  let open Abb.Future.Infix_monad in
  warn_sensitive_placeholders storage >>| fun () -> Ok ()

module Tests = struct
  (* The migration runs in [`Tx] mode, on the connection of its transaction only. *)
  let restore_masked_sensitive_values db =
    match read_stmts restore_masked_sensitive_values_sql with
    | Ok stmts -> exec_stmts db stmts
    | Error err -> Abbs_fc.return_err (`Mql_err err)
end
