let default_limit = 20
let max_limit = 1000

module Sql = struct
  (* The terrateam CTE block only exists when orchestration is enabled: only then are the
     tables of the catalog in the MQL schema, and a query reaches them only through these
     CTEs, scoped to the tenants of the caller. *)
  let terrateam_ctes = ",\n" ^ [%blob "./sql/select_mql_page_terrateam_ctes.sql"]

  (* The page query per variant, exactly as sent modulo the body of its [q] CTE. *)
  let select_page_sql ~orchestration =
    CCString.replace
      ~sub:"{{terrateam_ctes}}"
      ~by:(if orchestration then terrateam_ctes else "")
      [%blob "./sql/select_mql_page.sql"]

  (* The file writes a placeholder query in its [q] CTE, thus MQL reads the whole wrapper when the
     module loads.  Each variant is read once here, because the variant a request takes is fixed by
     the configuration.  The query of the user is a tree already, and it takes the place of the
     placeholder.  A CTE body is a query and not an expression, thus a [$name] variable cannot hold
     its place. *)
  let select_mql_page = Mql_sql.read_ast (select_page_sql ~orchestration:false)
  let select_mql_page_orchestration = Mql_sql.read_ast (select_page_sql ~orchestration:true)

  let select_page_query ~orchestration q =
    let open CCResult.Infix in
    Mql_sql.subst_cte
      ~name:"q"
      q
      (if orchestration then select_mql_page_orchestration else select_mql_page)
    >>= Mql.Ast.to_string

  let select_page q =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* row *)
      Ret.jsonb
      /^ q
      /% Var.(ud (uuid "user_id") Sgs_user.id)
      /% Var.(str_array (uuid "managed_tenant_ids"))
      /% Var.(str_array (text "texts"))
      /% Var.(str_array (json "json"))
      /% Var.(array (smallint "smallints"))
      /% Var.(array (integer "integers"))
      /% Var.(array (bigint "bigints"))
      /% Var.(array (double "floats"))
      /% Var.(array (timestamptz "timestamptzs"))
      /% Var.(str_array (text "grant_tenants"))
      /% Var.(array (boolean "grant_tenant_prefixes"))
      /% Var.(str_array (text "grant_states"))
      /% Var.(array (boolean "grant_state_prefixes"))
      /% Var.(array (boolean "grant_reads")))

  let set_timeout timeout =
    Pgsql_io.Typed_sql.(sql /^ Mql_sql.set ~local:true ~name:"statement_timeout" timeout)

  let set_timezone_sql = Mql_sql.read "set local timezone = $tz"
  let set_timezone () = Pgsql_io.Typed_sql.(sql /^ set_timezone_sql /% Var.text "tz")
  let disable_nestloop_sql = Mql_sql.read "set local enable_nestloop = off"

  (* #2469: Before R, the orchestration tables were foreign tables of the bridge, whose row
     estimates were bad, and the planner selected nested loops that sent one remote query for
     each outer row. Since R the tables are local: this stays until a measure shows that it
     can go. *)
  let disable_nestloop () = Pgsql_io.Typed_sql.(sql /^ disable_nestloop_sql)
end

(* The MQL table allow-list.

   SECURITY -- two coupled lists: every table named here MUST also have a
   matching tenant-scoped CTE in [sql/select_mql_page.sql]. A query may only
   name tables that appear here; inside [select_mql_page.sql] each such name
   resolves to a CTE that is filtered to the caller's tenants. If a table is
   added here without a corresponding CTE, the name resolves to the REAL,
   UNSCOPED table -> cross-tenant data exposure. The test in
   [code/tests/sgs_mql] asserts this list stays a subset of the CTE names
   defined in [select_mql_page.sql] -- keep it green.

   SECURITY (secret masking) -- [instances.attributes], [instances.private],
   [outputs.value] and [transaction_logs.data] carry raw Terraform state, which
   can contain secrets. Before these columns leave the database the wrapper in
   [select_mql_page.sql] masks every value the state marks sensitive (replacing
   it with the sentinel ["__SENSITIVE__"]), using the [pg_temp.*] helpers
   installed by [Sgs_mql_mask_fns.install]. [instances.sensitive_attributes] is
   left intact: it is metadata naming which paths were masked, not a secret.

   [hcl.data] and [tf_module_hcl.data] are served as stored: a value in the
   configuration text is a value the user reads in the code, so the mask hides
   nothing. [tfvars.data] keeps its mask: a var file can hold a value that never
   enters the repository. *)
let stategraph_tables =
  Mql_to_pgsql.Schema.
    [
      Table.make
        ~name:"tenants"
        Column.
          [
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"name" ~type_:Type_.Text ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
          ];
      Table.make
        ~name:"users"
        Column.
          [
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"name" ~type_:Type_.Text ();
            make ~name:"type" ~type_:Type_.Text ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
          ];
      (* SECURITY (per-role gate): the member directory of a tenant, emails included, is read
         under the grant that manages those members, not under membership alone. The CTE in
         [select_mql_page.sql] shows the members of the tenants that [managed_tenants] binds.
         There is no capability column: what a member holds over other tenants is not the
         manager's to read. *)
      Table.make
        ~name:"tenant_members"
        Column.
          [
            make ~name:"tenant_id" ~type_:Type_.Uuid ();
            make ~name:"user_id" ~type_:Type_.Uuid ();
            make ~name:"name" ~type_:Type_.Text ();
            make ~name:"email" ~type_:Type_.Text ();
            make ~name:"type" ~type_:Type_.Text ();
            make ~name:"avatar_url" ~type_:Type_.Text ();
            make ~name:"joined_at" ~type_:Type_.Timestamptz ();
          ];
      Table.make
        ~name:"states"
        Column.
          [
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"group_id" ~type_:Type_.Uuid ();
            make ~name:"workspace" ~type_:Type_.Text ();
            make ~name:"name" ~type_:Type_.Text ();
            make ~name:"tenant_id" ~type_:Type_.Uuid ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"updated_at" ~type_:Type_.Timestamptz ();
            make ~name:"deleted_at" ~type_:Type_.Timestamptz ();
            make ~name:"deleted_by" ~type_:Type_.Uuid ();
            make ~name:"schema_version" ~type_:Type_.Integer ();
          ];
      Table.make
        ~name:"providers"
        Column.
          [ make ~name:"name" ~type_:Type_.Text (); make ~name:"state_id" ~type_:Type_.Uuid () ];
      Table.make
        ~name:"resources"
        Column.
          [
            make ~name:"address" ~type_:Type_.Text ();
            make ~name:"fq_address" ~type_:Type_.Text ();
            make ~name:"mode" ~type_:Type_.Text ();
            make ~name:"module" ~type_:Type_.Text ();
            make ~name:"name" ~type_:Type_.Text ();
            make ~name:"provider" ~type_:Type_.Text ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"type" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"instances"
        Column.
          [
            make ~name:"address" ~type_:Type_.Text ();
            make ~name:"attributes" ~type_:Type_.Jsonb ();
            make ~name:"create_before_destroy" ~type_:Type_.Bool ();
            make ~name:"dependencies" ~type_:(Type_.Complex "text[]") ();
            make ~name:"deposed" ~type_:Type_.Text ();
            make ~name:"fq_address" ~type_:Type_.Text ();
            make ~name:"identity" ~type_:Type_.Jsonb ();
            make ~name:"identity_schema_version" ~type_:Type_.Integer ();
            make ~name:"index_key" ~type_:Type_.Jsonb ();
            make ~name:"private" ~type_:Type_.Text ();
            make ~name:"resource_address" ~type_:Type_.Text ();
            make ~name:"schema_version" ~type_:Type_.Integer ();
            make ~name:"sensitive_attributes" ~type_:Type_.Jsonb ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"status" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"outputs"
        Column.
          [
            make ~name:"address" ~type_:Type_.Text ();
            make ~name:"name" ~type_:Type_.Text ();
            make ~name:"sensitive" ~type_:Type_.Bool ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"type" ~type_:Type_.Jsonb ();
            make ~name:"value" ~type_:Type_.Jsonb ();
          ];
      Table.make
        ~name:"check_results"
        Column.
          [
            make ~name:"config_addr" ~type_:Type_.Text ();
            make ~name:"object_kind" ~type_:Type_.Text ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"status" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"check_entries"
        Column.
          [
            make ~name:"config_addr" ~type_:Type_.Text ();
            make ~name:"failure_messages" ~type_:(Type_.Complex "text[]") ();
            make ~name:"object_addr" ~type_:Type_.Text ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"status" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"transactions"
        Column.
          [
            make ~name:"completed_at" ~type_:Type_.Timestamptz ();
            make ~name:"completed_by" ~type_:Type_.Uuid ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"created_by" ~type_:Type_.Uuid ();
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"metadata" ~type_:Type_.Jsonb ();
            make ~name:"state" ~type_:Type_.Text ();
            make ~name:"tags" ~type_:Type_.Jsonb ();
            make ~name:"params" ~type_:Type_.Jsonb ();
            make ~name:"tenant_id" ~type_:Type_.Uuid ();
          ];
      Table.make
        ~name:"transaction_logs"
        Column.
          [
            make ~name:"action" ~type_:Type_.Text ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"data" ~type_:Type_.Jsonb ();
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"object_type" ~type_:Type_.Text ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"user_id" ~type_:Type_.Uuid ();
          ];
      Table.make
        ~name:"hcl"
        Column.
          [
            make ~name:"fq_address" ~type_:Type_.Text ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"data" ~type_:Type_.Jsonb ();
            make ~name:"file_refs" ~type_:Type_.Jsonb ();
            make ~name:"hints" ~type_:Type_.Jsonb ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"module_address" ~type_:Type_.Text ();
            make ~name:"module_source" ~type_:Type_.Text ();
            make ~name:"path_attrs" ~type_:Type_.Jsonb ();
            make ~name:"refs" ~type_:(Type_.Complex "text[]") ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"updated_at" ~type_:Type_.Timestamptz ();
            make ~name:"child_source" ~type_:Type_.Text ();
            make ~name:"child_version" ~type_:Type_.Text ();
            make ~name:"module_input_edges" ~type_:Type_.Jsonb ();
          ];
      Table.make
        ~name:"hcl_refs"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"ref" ~type_:Type_.Text ();
            make ~name:"attr_path" ~type_:(Type_.Complex "text[]") ();
            make ~name:"index_kind" ~type_:Type_.Text ();
            make ~name:"index_val" ~type_:Type_.Jsonb ();
            make ~name:"is_bare" ~type_:Type_.Bool ();
            make ~name:"resolvable" ~type_:Type_.Bool ();
            make ~name:"from_depends_on" ~type_:Type_.Bool ();
            make ~name:"to_call" ~type_:Type_.Text ();
            make ~name:"ref_state_id" ~type_:Type_.Uuid ();
          ];
      Table.make
        ~name:"tf_modules"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"source" ~type_:Type_.Text ();
            make ~name:"version" ~type_:Type_.Text ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
          ];
      Table.make
        ~name:"tf_module_hcl"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"source" ~type_:Type_.Text ();
            make ~name:"version" ~type_:Type_.Text ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"fq_address" ~type_:Type_.Text ();
            make ~name:"data" ~type_:Type_.Jsonb ();
            make ~name:"refs" ~type_:(Type_.Complex "text[]") ();
            make ~name:"path_attrs" ~type_:Type_.Jsonb ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"updated_at" ~type_:Type_.Timestamptz ();
            make ~name:"child_source" ~type_:Type_.Text ();
            make ~name:"child_version" ~type_:Type_.Text ();
            make ~name:"module_input_edges" ~type_:Type_.Jsonb ();
          ];
      Table.make
        ~name:"tf_module_hcl_refs"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"source" ~type_:Type_.Text ();
            make ~name:"version" ~type_:Type_.Text ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"ref" ~type_:Type_.Text ();
            make ~name:"attr_path" ~type_:(Type_.Complex "text[]") ();
            make ~name:"index_kind" ~type_:Type_.Text ();
            make ~name:"index_val" ~type_:Type_.Jsonb ();
            make ~name:"is_bare" ~type_:Type_.Bool ();
            make ~name:"resolvable" ~type_:Type_.Bool ();
            make ~name:"from_depends_on" ~type_:Type_.Bool ();
            make ~name:"to_call" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"tf_module_calls"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"call_path" ~type_:(Type_.Complex "text[]") ();
            make ~name:"module_address" ~type_:Type_.Text ();
            make ~name:"source" ~type_:Type_.Text ();
            make ~name:"version" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"tf_module_revision_hashes"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"source" ~type_:Type_.Text ();
            make ~name:"version" ~type_:Type_.Text ();
            make ~name:"kind" ~type_:Type_.Text ();
            make ~name:"hash" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"tf_module_revision_node_hashes"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"source" ~type_:Type_.Text ();
            make ~name:"version" ~type_:Type_.Text ();
            make ~name:"key" ~type_:Type_.Text ();
            make ~name:"hash" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"files"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"filepath" ~type_:Type_.Text ();
            make ~name:"content_hash" ~type_:Type_.Text ();
            make ~name:"content" ~type_:Type_.Text ();
            make ~name:"mode" ~type_:Type_.Integer ();
            make ~name:"template_vars" ~type_:(Type_.Complex "text[]") ();
            make ~name:"module_address" ~type_:Type_.Text ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"present" ~type_:Type_.Bool ();
          ];
      Table.make
        ~name:"filepath_refs"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"call_path" ~type_:(Type_.Complex "text[]") ();
            make ~name:"body_source" ~type_:Type_.Text ();
            make ~name:"body_version" ~type_:Type_.Text ();
            make ~name:"ref" ~type_:Type_.Text ();
            make ~name:"filepath" ~type_:Type_.Text ();
            make ~name:"template_var" ~type_:Type_.Text ();
            make ~name:"file_id" ~type_:Type_.Text ();
            make ~name:"call_key" ~type_:Type_.Text ();
            make ~name:"file_function" ~type_:Type_.Text ();
            make ~name:"refs" ~type_:Type_.Jsonb ();
            make ~name:"template_vars" ~type_:Type_.Jsonb ();
            make ~name:"fileset_rel" ~type_:Type_.Text ();
            make ~name:"inlined_file_expr" ~type_:Type_.Text ();
            make ~name:"fileset_dir" ~type_:Type_.Text ();
            make ~name:"fileset_pattern" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"hcl_hints"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"expanded" ~type_:Type_.Jsonb ();
            make ~name:"filesets" ~type_:Type_.Jsonb ();
          ];
      Table.make
        ~name:"tfvars"
        Column.
          [
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"id" ~type_:Type_.Text ();
            make ~name:"var_address" ~type_:Type_.Text ();
            make ~name:"file" ~type_:Type_.Text ();
            make ~name:"data" ~type_:Type_.Jsonb ();
          ];
      Table.make
        ~name:"transaction_subgraphs"
        Column.
          [
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"node_type" ~type_:Type_.Text ();
            make ~name:"direction" ~type_:Type_.Text ();
            make ~name:"depth" ~type_:Type_.Integer ();
            make ~name:"item" ~type_:Type_.Jsonb ();
          ];
      (* The stored chunk rows of a transaction's apply output. *)
      Table.make
        ~name:"transaction_output_chunks"
        Column.
          [
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"idx" ~type_:Type_.Integer ();
            make ~name:"data" ~type_:Type_.Jsonb ();
            make ~name:"payload" ~type_:Type_.Text ();
          ];
      (* Per-resource plan operations of a transaction. *)
      Table.make
        ~name:"transaction_plan_operations"
        Column.
          [
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"address" ~type_:Type_.Text ();
            make ~name:"operation" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"revision_hashes"
        Column.
          [
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"hash" ~type_:Type_.Text ();
            make ~name:"key" ~type_:Type_.Text ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"user_id" ~type_:Type_.Uuid ();
          ];
      Table.make
        ~name:"revision_tx_hashes"
        Column.
          [
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"hash" ~type_:Type_.Text ();
            make ~name:"key" ~type_:Type_.Text ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"user_id" ~type_:Type_.Uuid ();
          ];
      Table.make
        ~name:"cost_snapshots"
        Column.
          [
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"tenant_id" ~type_:Type_.Uuid ();
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"calculated_at" ~type_:Type_.Timestamptz ();
            make ~name:"kind" ~type_:Type_.Text ();
            make ~name:"source" ~type_:Type_.Text ();
            make ~name:"triggered_by" ~type_:Type_.Text ();
            make ~name:"currency" ~type_:Type_.Text ();
            (* Money columns are projected as text so precision survives the
                 JSON wire (numeric -> JSON number loses precision in clients
                 that coerce to float). Matches the cost read API. *)
            make ~name:"monthly_cost" ~type_:Type_.Text ();
            make ~name:"hourly_cost" ~type_:Type_.Text ();
            make ~name:"resource_count" ~type_:Type_.Integer ();
            make ~name:"supported_count" ~type_:Type_.Integer ();
            make ~name:"priced_count" ~type_:Type_.Integer ();
            make ~name:"pricing_service_version" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"cost_snapshot_resources"
        Column.
          [
            make ~name:"snapshot_id" ~type_:Type_.Uuid ();
            make ~name:"address" ~type_:Type_.Text ();
            make ~name:"type" ~type_:Type_.Text ();
            make ~name:"provider" ~type_:Type_.Text ();
            make ~name:"region" ~type_:Type_.Text ();
            make ~name:"supported" ~type_:Type_.Bool ();
            make ~name:"no_price" ~type_:Type_.Bool ();
            make ~name:"monthly_cost" ~type_:Type_.Text ();
            make ~name:"hourly_cost" ~type_:Type_.Text ();
            make ~name:"components" ~type_:Type_.Jsonb ();
            make ~name:"tags" ~type_:Type_.Jsonb ();
            make ~name:"cloud_resource_id" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"security_scans"
        Column.
          [
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"tenant_id" ~type_:Type_.Uuid ();
            make ~name:"tx_id" ~type_:Type_.Uuid ();
            make ~name:"scanned_at" ~type_:Type_.Timestamptz ();
            make ~name:"kind" ~type_:Type_.Text ();
            make ~name:"triggered_by" ~type_:Type_.Text ();
            make ~name:"scanner" ~type_:Type_.Text ();
            make ~name:"scanner_version" ~type_:Type_.Text ();
            make ~name:"status" ~type_:Type_.Text ();
            make ~name:"finding_count" ~type_:Type_.Integer ();
            make ~name:"severity_breakdown" ~type_:Type_.Jsonb ();
            make ~name:"error_message" ~type_:Type_.Text ();
          ];
      Table.make
        ~name:"security_scan_findings"
        Column.
          [
            make ~name:"scan_id" ~type_:Type_.Uuid ();
            make ~name:"fingerprint" ~type_:Type_.Text ();
            make ~name:"check_id" ~type_:Type_.Text ();
            make ~name:"resource_fq_address" ~type_:Type_.Text ();
            make ~name:"state_id" ~type_:Type_.Uuid ();
            make ~name:"source_file" ~type_:Type_.Text ();
            make ~name:"source_start_line" ~type_:Type_.Integer ();
            make ~name:"source_end_line" ~type_:Type_.Integer ();
            make ~name:"severity_base" ~type_:Type_.Text ();
            make ~name:"severity_effective" ~type_:Type_.Text ();
            make ~name:"severity_reason" ~type_:Type_.Text ();
            make ~name:"blast_radius_resource_count" ~type_:Type_.Integer ();
            make ~name:"blast_radius_modules" ~type_:(Type_.Complex "text[]") ();
            make ~name:"is_internet_reachable" ~type_:Type_.Bool ();
            make ~name:"internet_reachability_evidence" ~type_:Type_.Jsonb ();
            make ~name:"cross_state_refs" ~type_:(Type_.Complex "uuid[]") ();
            make ~name:"workspace" ~type_:Type_.Text ();
            make ~name:"first_seen_scan_id" ~type_:Type_.Uuid ();
            make ~name:"resolved_scan_id" ~type_:Type_.Uuid ();
          ];
      (* Per-tenant FOCUS billing sources (config rows). No secret/credential
           columns exist on this table — credentials resolve ambiently via
           DuckDB's credential_chain — so every column is exposed as stored. The
           matching tenant-scoped CTE lives in select_mql_page.sql. *)
      Table.make
        ~name:"focus_billing_sources"
        Column.
          [
            make ~name:"id" ~type_:Type_.Uuid ();
            make ~name:"tenant_id" ~type_:Type_.Uuid ();
            make ~name:"provider" ~type_:Type_.Text ();
            make ~name:"source_uri" ~type_:Type_.Text ();
            make ~name:"region" ~type_:Type_.Text ();
            make ~name:"window_months" ~type_:Type_.Integer ();
            make ~name:"enabled" ~type_:Type_.Bool ();
            make ~name:"last_status" ~type_:Type_.Text ();
            make ~name:"last_error" ~type_:Type_.Text ();
            make ~name:"last_synced_at" ~type_:Type_.Timestamptz ();
            make ~name:"last_row_count" ~type_:Type_.Integer ();
            make ~name:"created_at" ~type_:Type_.Timestamptz ();
            make ~name:"updated_at" ~type_:Type_.Timestamptz ();
          ];
    ]

let schema = Mql_to_pgsql.Schema.make stategraph_tables

let schema_orchestration =
  Mql_to_pgsql.Schema.make (stategraph_tables @ Sgs_terrateam_catalog.tables)

let schema_for config =
  if Sgs_config.orchestration_enabled config then schema_orchestration else schema

let terrateam_table_names = CCList.map Mql_to_pgsql.Schema.Table.name Sgs_terrateam_catalog.tables

(* #2469: A query reads an orchestration table only through a terrateam CTE. Only such a
   query gets [Sql.disable_nestloop]. The name and the workaround come from the foreign tables
   of the bridge, before R; since R the tables are local. *)
let reads_foreign_tables config query =
  Sgs_config.orchestration_enabled config
  && CCList.exists
       (fun t -> CCList.mem ~eq:CCString.equal t terrateam_table_names)
       (Mql_to_pgsql.tables query)

(* SECURITY (per-role gate, #3991): the tenants whose members [tenant_members] shows to [user] --
   those of its tenants whose members [caps] manage, by the very predicate the members endpoint is
   gated on.  The rule is decided here, by the one implementation of the capability semantics,
   rather than by a copy of it in SQL.  [caps] are the session's, so a narrowed access token reads
   no more than it may manage.  A query that does not name the table binds none, and a tenant that
   is not bound shows no member. *)
let managed_tenants ~caps user query db =
  if Sln_list.String.mem "tenant_members" (Mql_to_pgsql.tables query) then
    let open Abbs_fc.Infix_result_monad in
    Sgs_tenant.list_by_user user db
    >>| fun tenants ->
    CCList.map Sgs_tenant.id tenants
    |> CCList.filter (fun tenant_id ->
        Sgs_user_session.Caps.(
          is_allowed (manages_tenant_members (Uuidm.to_string tenant_id) caps user)))
  else Abbs_fc.return_ok []

let mk_pagination_headers ~prev ~next ctx = Sgs_eplib.pagination_links ~param:"page" ~next ~prev ctx

(* Apply the requested page (if any) to an MQL AST and compile to pgsql.
   Returns the compiled query plus the effective row limit.

   One row more than [limit] is fetched so the extra ("sentinel") row reveals a
   further page. With a cursor the keyset predicate re-selects the cursor row
   itself (its last ORDER BY column is inclusive, see [Mql_to_pgsql.lex_keyset])
   for [trim_rows] to drop, so one more row again is fetched to keep room for the
   sentinel. *)
let build_query_ast config ast page =
  let open Abbs_fc.Infix_result_monad in
  Abb.Future.return
  @@ CCOption.map_or ~default:(Ok ast) (fun page -> Mql_to_pgsql.apply_page page ast) page
  >>= fun ast ->
  (* A query that names no LIMIT of its own falls back to [default_limit]; record
     that so callers can tell a server-default cap from the caller's own LIMIT. *)
  let limit_defaulted = CCOption.is_none (Mql.Ast.limit ast) in
  let limit = CCInt.min max_limit @@ CCOption.get_or ~default:default_limit @@ Mql.Ast.limit ast in
  let fetch_limit = limit + 1 + if CCOption.is_some page then 1 else 0 in
  Abb.Future.return
  @@ Mql_to_pgsql.of_mql
       ~max_limit:fetch_limit
       ~func_allow_list:Mql_to_pgsql.default_func_allow_list
       ~cast_allow_list:Mql_to_pgsql.default_cast_allow_list
       ~schema:(schema_for config)
  @@ Mql.Ast.set_limit fetch_limit ast
  >>| fun query -> (query, limit, limit_defaulted)

(* Execute the compiled query inside a transaction, applying the configured
   statement timeout and, when provided, the caller's timezone. Returns the
   raw rows fetched from the database. *)
(* The guard's rules as the five bindables of the page statement, in the order the statement
   declares them: the columns of one table, transposed from the rule list at the binding site. *)
let columns_of_guard guard =
  let module G = Sg_caps_ops.Read_sensitive_guard in
  ( CCList.map (fun r -> r.G.tenant) guard,
    CCList.map (fun r -> r.G.tenant_prefix) guard,
    CCList.map (fun r -> r.G.state) guard,
    CCList.map (fun r -> r.G.state_prefix) guard,
    CCList.map (fun r -> r.G.reads) guard )

let execute_query ~caps config storage user ~guard tz query =
  let open Abbs_fc.Infix_result_monad in
  (* The five bindables of the guard, splatted once: [fetch] takes one argument per placeholder, so
     the columns cannot stay a tuple. *)
  let tenants, tenant_prefixes, states, state_prefixes, reads = columns_of_guard guard in
  Abb.Future.return
    (Sql.select_page_query
       ~orchestration:(Sgs_config.orchestration_enabled config)
       (Mql_to_pgsql.query query))
  >>= fun query_str ->
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Pgsql_io.tx db ~f:(fun () ->
          Pgsql_io.Prepared_stmt.execute db (Sql.set_timeout (Sgs_config.statement_timeout config))
          >>= fun () ->
          Abbs_fc.List_result.iter
            ~f:(fun tz -> Pgsql_io.Prepared_stmt.execute db (Sql.set_timezone ()) tz)
            (CCOption.to_list tz)
          >>= fun () ->
          (if reads_foreign_tables config query then
             Pgsql_io.Prepared_stmt.execute db (Sql.disable_nestloop ())
           else Abbs_fc.return_ok ())
          >>= fun () ->
          (* The scoped CTEs in [select_mql_page.sql] call [pg_temp.*] helpers to
             mask sensitive values; install them on this connection first. *)
          Sgs_mql_mask_fns.install db
          >>= fun () ->
          managed_tenants ~caps user query db
          >>= fun managed_tenant_ids ->
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.select_page query_str)
            ~f:CCFun.id
            user
            managed_tenant_ids
            (CCVector.to_list @@ Mql_to_pgsql.texts query)
            (CCList.map Yojson.Safe.from_string (CCVector.to_list @@ Mql_to_pgsql.json query))
            (CCVector.to_list @@ Mql_to_pgsql.smallints query)
            (CCVector.to_list @@ Mql_to_pgsql.integers query)
            (CCVector.to_list @@ Mql_to_pgsql.bigints query)
            (CCVector.to_list @@ Mql_to_pgsql.floats query)
            (CCVector.to_list @@ Mql_to_pgsql.timestamptzs query)
            tenants
            tenant_prefixes
            states
            state_prefixes
            reads))

(* The rows come back with the cursor row first when a page was applied (the
   keyset re-selects it) and, when a further page exists, the sentinel row last
   (see [build_query_ast]). Drop the cursor row, decide on what is left whether
   there is a further page in the direction of travel ([excessive_rows]), drop
   the sentinel, and restore natural order when paging backwards. *)
let trim_rows ~limit ~page rows =
  let rows = if CCOption.is_some page then CCList.drop 1 rows else rows in
  let excessive_rows = CCList.length rows > limit in
  let rows = CCList.take limit rows in
  let rows =
    match page with
    | Some { Mql_to_pgsql.Page.dir = Mql_to_pgsql.Page.Negate; cursor = _ } -> CCList.rev rows
    | Some { Mql_to_pgsql.Page.dir = Mql_to_pgsql.Page.Affirm; cursor = _ } | None -> rows
  in
  (rows, excessive_rows)

(* Work out which pagination links, if any, accompany the trimmed [rows].
   [excessive_rows] means the query saw the sentinel extra row, i.e. there is a
   further page in the direction of travel. *)
let decide_pagination ~excessive_rows ~page rows query =
  let module Ps = Mql_to_pgsql.Pages in
  let module P = Mql_to_pgsql.Page in
  let cursor p = Some (Yojson.Safe.to_string @@ P.to_yojson p) in
  match Mql_to_pgsql.pages rows query with
  | Ok (Some { Ps.prev; next }) -> (
      match (excessive_rows, page) with
      | true, Some { P.dir = P.Affirm; _ } | true, Some { P.dir = P.Negate; _ } ->
          (* Extra rows: regardless of direction, both links exist. *)
          `Paginate (cursor prev, cursor next)
      | true, None ->
          (* Extra rows but no page given: we are at the beginning, so only the
             next link exists. *)
          `Paginate (None, cursor next)
      | false, None ->
          (* No extra rows and no page: all rows fit in a single page. *)
          `No_paginate
      | false, Some { P.dir = P.Affirm; _ } ->
          (* No extra rows going forward: we are on the last page. *)
          `Paginate (cursor prev, None)
      | false, Some { P.dir = P.Negate; _ } ->
          (* No extra rows going backward: we are on the first page. *)
          `Paginate (None, cursor next))
  | Ok None -> if excessive_rows then `Missing_order_by else `No_paginate
  | Error err -> (
      if not excessive_rows then
        (* The query cannot be paginated, but it all fits in one page anyway. *)
        `No_paginate
      else
        match err with
        | `Column_not_in_row_err col -> `Paginate_err ("COLUMN_NOT_IN_ROW " ^ col)
        (* Ordering by a jsonb/bool/array column: there is no scalar to build a
           cursor from. The rows are still correct, so the page is returned with
           a pagination-error header rather than the whole request failing. *)
        | `Cursor_value_not_scalar_err (col, _) -> `Paginate_err ("CURSOR_VALUE_NOT_SCALAR " ^ col)
        | `Order_by_col_not_identifier_err e ->
            (* Diagnostic only, so fall back to the AST when the expression has
               no rendering rather than failing the whole response. *)
            `Paginate_err
              ("ORDER_BY_COL_NOT_IDENTIFIER "
              ^ CCResult.get_or ~default:(Mql_ast.show_expr e) (Mql.Ast.expr_to_string e)))

type pagination_decision =
  [ `Paginate of string option * string option
  | `Paginate_err of string
  | `Missing_order_by
  | `No_paginate
  ]
[@@deriving show]

type page = {
  pagination : pagination_decision;
  rows : Yojson.Safe.t list;
  limit : int;
  default_limit_applied : bool;
}
[@@deriving show]

type query_err =
  [ Mql_to_pgsql.apply_page_err
  | Mql_to_pgsql.of_mql_err
  | Mql_to_pgsql.audit_err
  | Pgsql_io.err
  | Pgsql_pool.err
  | Mql.Ast.err
  ]
[@@deriving show]

(* Run an MQL query end to end: build the query, execute it, trim the result
   set, and decide its pagination links. Also returns the effective [limit] so
   callers can surface it on their typed response shape. *)
let query ?(sensitive = false) ?tz ?page ~caps config storage user ast =
  let open Abbs_fc.Infix_result_monad in
  let guard =
    if sensitive then Sg_caps_ops.Read_sensitive_guard.make caps
    else Sg_caps_ops.Read_sensitive_guard.empty
  in
  build_query_ast config ast page
  >>= fun (query, limit, limit_defaulted) ->
  execute_query ~caps config storage user ~guard tz query
  >>| fun rows ->
  let rows, excessive_rows = trim_rows ~limit ~page rows in
  (* The result was capped by the server default (not the caller's LIMIT) iff the
     query carried no LIMIT and more rows than the default existed. *)
  let default_limit_applied = limit_defaulted && excessive_rows in
  {
    pagination = decide_pagination ~excessive_rows ~page rows query;
    rows;
    limit;
    default_limit_applied;
  }

let parse_page_param raw =
  match raw with
  | None -> None
  | Some s -> (
      match Yojson.Safe.from_string s with
      | exception Yojson.Json_error _ -> None
      | json -> (
          match Mql_to_pgsql.Page.of_yojson json with
          | Ok p -> Some p
          | Error _ -> None))

let with_limit ?default limit ast =
  match (limit, default) with
  | Some n, _ when n > 0 -> Mql.Ast.set_limit n ast
  | (Some _ | None), Some default -> Mql.Ast.set_limit default ast
  | (Some _ | None), None -> ast

let bad_request ~id ~data ctx =
  let module Br = Sgs_api_components.Bad_request_err in
  Brtl_ctx.set_response
    (Brtl_rspnc.create ~status:`Bad_request (Yojson.Safe.to_string (Br.to_yojson { Br.id; data })))
    ctx

(* Decode every row, short-circuiting on the first failure so the offending row
   travels with the [of_yojson] message: a decode failure means the AST's column
   list has drifted from the API schema -- a server-side bug -- so the whole
   request fails rather than returning partial / empty-shelled data. *)
let decode_all decode rows =
  CCResult.map_l (fun row -> CCResult.map_err (fun msg -> (msg, row)) (decode row)) rows

let respond_query_err ~src ~tag ctx err =
  let token = Brtl_ctx.token ctx in
  let label suffix = tag ^ "_" ^ suffix in
  let respond_500 suffix pp err =
    Logs.err ~src (fun m -> m "%s : %s : %a" token (label suffix) pp err);
    Sgs_eplib.respond_internal_error ctx
  in
  match err with
  | #Mql_to_pgsql.apply_page_err as err ->
      Logs.warn ~src (fun m ->
          m "%s : %s : %a" token (label "APPLY_PAGE_ERR") Mql_to_pgsql.pp_apply_page_err err);
      bad_request ~id:"APPLY_PAGE_ERR" ~data:(Some (Mql_to_pgsql.show_apply_page_err err)) ctx
  | #Mql_to_pgsql.of_mql_err as err -> respond_500 "OF_MQL_ERR" Mql_to_pgsql.pp_of_mql_err err
  (* The endpoint builds its own AST, so a query with no rendering is our bug,
     not the caller's: a 500. *)
  | #Mql.Ast.err as err -> respond_500 "MQL_RENDER_ERR" Mql.Ast.pp_err err
  (* Likewise the compiler's post-condition audit rejecting the compiler's own
     output -- a guard did not fire. *)
  | #Mql_to_pgsql.audit_err as err -> respond_500 "MQL_AUDIT_ERR" Mql_to_pgsql.pp_audit_err err
  | `Statement_timeout ->
      Logs.warn ~src (fun m -> m "%s : %s" token (label "TIMEOUT"));
      bad_request ~id:"TIMEOUT_ERR" ~data:None ctx
  | #Pgsql_io.err as err -> respond_500 "DB_ERR" Pgsql_io.pp_err err
  | #Pgsql_pool.err as err -> respond_500 "POOL_ERR" Pgsql_pool.pp_err err

let respond ~src ~tag ~decode_row ~body ~page ~caps config storage user ast ctx =
  let token = Brtl_ctx.token ctx in
  let label suffix = tag ^ "_" ^ suffix in
  let open Abb.Future.Infix_monad in
  query ?page:(parse_page_param page) ~caps config storage user ast
  >>| function
  | Ok { pagination; rows; limit; default_limit_applied = _ } -> (
      match decode_all decode_row rows with
      | Ok rows ->
          let headers =
            match pagination with
            | `Paginate (prev, next) -> Some (mk_pagination_headers ~prev ~next ctx)
            | `No_paginate -> None
            | (`Paginate_err _ | `Missing_order_by) as decision ->
                (* The AST is ours, so a page that cannot be chained is a defect
                   -- and one whose symptom is a page cut at [limit] that looks
                   complete. Say so, rather than serving it silently. *)
                Logs.err ~src (fun m ->
                    m "%s : %s : %a" token (label "PAGINATION_ERR") pp_pagination_decision decision);
                None
          in
          Brtl_ctx.set_response
            (Brtl_rspnc.create ?headers ~status:`OK (Yojson.Safe.to_string (body ~rows ~limit)))
            ctx
      | Error (msg, bad_row) ->
          Logs.err ~src (fun m ->
              m
                "%s : %s : row=%s : %s"
                token
                (label "DECODE_ERR")
                (Yojson.Safe.to_string bad_row)
                msg);
          Sgs_eplib.respond_internal_error ctx)
  | Error err -> respond_query_err ~src ~tag ctx err

module Tests = struct
  let select_page_sql = Sql.select_page_sql
  let select_page_query = Sql.select_page_query

  (* The five columns of the guard, as the statement binds them. The tests read it to make sure a
     rule lands in its own column. *)
  let guard_columns rules =
    let module G = Sg_caps_ops.Read_sensitive_guard in
    columns_of_guard
      (CCList.map
         (fun (tenant, tenant_prefix, state, state_prefix, reads) ->
           G.{ tenant; tenant_prefix; state; state_prefix; reads })
         rules)

  (* The page statement as PostgreSQL receives it, every [$name] resolved to its position.  The
     tests read it to make sure that each placeholder the SQL names is one [Sql.select_page] binds,
     and in the same order. *)
  let select_page_statement () =
    Pgsql_io.Typed_sql.to_query (Sql.select_page (select_page_sql ~orchestration:false))
end
