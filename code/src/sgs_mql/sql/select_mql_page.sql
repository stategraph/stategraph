-- MQL query wrapper.
--
-- SECURITY: each CTE below shadows a real table with a copy filtered to the
-- caller's tenants (the user MQL query is substituted into the `q` CTE, where
-- every table name resolves to one of these scoped CTEs). Every table in the
-- MQL allow-list (`schema` in sgs_mql_paged.ml) MUST have a tenant-scoped CTE
-- here; otherwise that name resolves to the real, unscoped table. The test in
-- code/tests/sgs_mql asserts the allow-list stays a subset of these CTEs.
--
-- PERFORMANCE (issue #1070): an analytical MQL query references a scoped table
-- many times. A plain CTE referenced more than once is materialised by PG
-- (12+) into an index-less copy, which (a) drops the (state_id, ...) indexes
-- and (b) forces the secret-masking projection to run over every row even when
-- no masked column is selected -- the dominant cost on real estates. So the
-- data-bearing CTEs are marked `AS NOT MATERIALIZED`: the planner inlines them,
-- pushing the tenant predicate down to the indexes and pruning the unused
-- (masked) columns.
--
-- The exception is the *anchor* CTEs that other CTEs join through to reach the
-- tenant scope -- `tenants`, `tenant_users`, `states`, `transactions`,
-- `cost_snapshots`, `security_scans`. These are LEFT as plain (materialised)
-- CTEs on purpose: materialising the small scope set once gives the planner a
-- concrete row count, so the inlined data CTEs that join to it estimate
-- correctly. Inlining the anchors too collapses every join estimate to one row
-- and the planner picks nested loops that re-run the whole scope chain per
-- reference -- ~35x SLOWER on the home dashboard. Every leaf CTE only ever
-- joins through a materialised anchor, so inlining never cascades. Do not flip
-- an anchor to NOT MATERIALIZED, or a leaf to plain, without re-benchmarking.
--
-- The two guard CTEs (`read_sensitive_rules`, `read_sensitive_states`) are
-- `NOT MATERIALIZED` for the same reason, one step further: the masked
-- projections below are their only readers, so a query that selects no masked
-- column never evaluates them at all, and a query that does gets the rules
-- inlined rather than a copy built for every request.
with
tenants as (
  select
    t.id as id,
    t.name as name,
    t.created_at as created_at
  from tenants as t
  inner join tenant_users as tu
    on tu.tenant_id = t.id
  where tu.user_id = $user_id and t.ended_at is null
),
tenant_members as not materialized (
  -- SECURITY (per-role gate, #3991): the member directory of a tenant, emails
  -- included, is an administrative record: it is read under the admin or
  -- users-manage grant that manages those members, not under membership alone
  -- (see sg_caps.mli).  $managed_tenant_ids is that set, decided in OCaml by
  -- Sgs_mql_paged.managed_tenants from the session's capabilities, so the
  -- glob-and-negation rules have one implementation.  It is empty unless the
  -- query names this table.  The join to the tenants CTE keeps the caller's
  -- open tenants only.
  --
  -- No capability column, on purpose: what a member holds over other tenants is
  -- not the manager's to read.
  --
  -- This CTE comes before the tenant_users and users CTEs so that it reads the
  -- real tables: the users CTE holds the caller's own row only, and the
  -- tenant_users CTE has no created_at.
  select
    tu.tenant_id as tenant_id,
    u.id as user_id,
    u.name as name,
    u.email as email,
    u.type as type,
    u.avatar_url as avatar_url,
    tu.created_at as joined_at
  from tenant_users as tu
  inner join tenants as t
    on t.id = tu.tenant_id
  inner join users as u
    on u.id = tu.user_id
  where tu.tenant_id = any($managed_tenant_ids) and u.state = 'active'
),
tenant_users as (
  select
    tu.tenant_id as tenant_id,
    tu.user_id as user_id
  from tenant_users as tu
  inner join tenants as t
    on t.id = tu.tenant_id
),
users as not materialized (
  select
    u.id as id,
    u.name as name,
    u.type as type,
    u.created_at as created_at
  from users as u
  inner join tenant_users as tu
    on tu.user_id = u.id
  where u.id = $user_id
),
states as (
  select
    s.id as id,
    s.group_id as group_id,
    s.workspace as workspace,
    s.name as name,
    s.tenant_id as tenant_id,
    s.created_at as created_at,
    s.updated_at as updated_at,
    s.deleted_at as deleted_at,
    s.deleted_by as deleted_by,
    s.schema_version as schema_version
  from states as s
  inner join tenants as t
    on t.id = s.tenant_id
),
read_sensitive_rules as not materialized (
  -- SECURITY (sensitive values): the states the caller may read with their
  -- sensitive values, as (tenant rule, state rule, reads) rows. The rules come
  -- from Sg_caps_ops.Read_sensitive_guard.make, which has flattened the effective read-sensitive grant.
  -- Each pattern is a literal plus a `prefix` flag, so no character of
  -- $grant_tenants or $grant_states means anything here: `*` and `!` are gone,
  -- and matching is comparison, never LIKE.
  --
  -- The five $grant_* arrays are the columns of one table and are always the
  -- same length, being built from one list on the OCaml side. unnest() pads a
  -- short array with NULLs rather than failing, so that invariant matters.
  select tenant, tenant_prefix, state, state_prefix, reads
  from unnest(
      $grant_tenants::text[],
      $grant_tenant_prefixes::boolean[],
      $grant_states::text[],
      $grant_state_prefixes::boolean[],
      $grant_reads::boolean[]
    ) as r(tenant, tenant_prefix, state, state_prefix, reads)
),
read_sensitive_states as not materialized (
  -- SECURITY (sensitive values): the states whose sensitive values this
  -- request may read, at most one row per state. A state is read when the
  -- most specific rule that matches its tenant and then its id allows it --
  -- the longest pattern, a literal before a prefix of the same length, which
  -- is what DISTINCT ON picks. A state that no rule names is absent, and the
  -- projections below mask it: the joins are inner on purpose, because absence
  -- is the refusal and not a gap. [reads] is filtered outside the DISTINCT ON
  -- on purpose: filtering it in the join would let a wider allowing rule win
  -- where the most specific rule refuses.
  select j.state_id
  from (
    select distinct on (s.id)
      s.id as state_id,
      r.reads as reads
    from states as s
    inner join read_sensitive_rules as r
      on (case when r.tenant_prefix then starts_with(s.tenant_id::text, r.tenant)
               else s.tenant_id::text = r.tenant end)
     and (case when r.state_prefix then starts_with(s.id::text, r.state)
               else s.id::text = r.state end)
    order by s.id,
      length(r.tenant) desc, r.tenant_prefix asc, length(r.state) desc, r.state_prefix asc
  ) as j
  where j.reads
),
providers as not materialized (
  select
    p.name as name,
    p.state_id as state_id
  from providers as p
  inner join states as s
    on p.state_id = s.id
  inner join tenants as t
    on t.id = s.tenant_id
),
resources as not materialized (
  select
    r.address as address,
    r.fq_address as fq_address,
    r.mode as mode,
    r.module_ as module,
    r.name as name,
    r.provider as provider,
    r.state_id as state_id,
    r.type as type
  from resources as r
  inner join states as s
    on r.state_id = s.id
  inner join tenants as t
    on t.id = s.tenant_id
),
instances as not materialized (
  -- SECURITY (secret masking): attributes and private carry raw Terraform
  -- instance state, which can contain secrets. Before they leave the database
  -- every value the state marks sensitive is masked: attribute values declared
  -- in sensitive_attributes are replaced with '__SENSITIVE__' by
  -- pg_temp.mask_sensitive_attributes, and the opaque private blob is replaced
  -- wholesale. sensitive_attributes itself is metadata (which paths were
  -- masked), not a secret, so it is left intact. See sgs_mql_paged.ml.
  select
    i.address as address,
    -- PERFORMANCE (issue #1071): mask_sensitive_attributes is plpgsql and copies
    -- the (detoasted) attributes blob into a local on every call -- paid per row
    -- even when nothing is masked. Skip the call for the common rows that mark
    -- nothing sensitive (sql null / json null / empty array): those are exactly
    -- the cases where the helper is a no-op, so this is output-identical while
    -- avoiding the plpgsql call. Only genuinely-sensitive rows pay the rewrite.
    -- The guards are total jsonb equalities -- no jsonb_array_length on a
    -- possibly-non-array value, whose evaluation Postgres may reorder ahead of a
    -- type check and throw.
    -- SECURITY (sensitive values): a state whose values this request may read
    -- is served as stored. The granted arm comes first, so no mask helper runs
    -- for a granted row.
    case
      when i.state_id in (select state_id from read_sensitive_states) then i.attributes
      when i.sensitive_attributes is null
           or i.sensitive_attributes = '[]'::jsonb
           or i.sensitive_attributes = 'null'::jsonb
      then i.attributes
      else pg_temp.mask_sensitive_attributes(i.attributes, i.sensitive_attributes)
    end as attributes,
    i.create_before_destroy as create_before_destroy,
    coalesce(i.dependencies, '{}'::text[]) as dependencies,
    i.deposed as deposed,
    i.fq_address as fq_address,
    coalesce(i.identity, '{}'::jsonb) as identity,
    i.identity_schema_version as identity_schema_version,
    i.index_key as index_key,
    case
      when i.state_id in (select state_id from read_sensitive_states) then i.private
      when i.private is null then null
      else '__SENSITIVE__'
    end as private,
    i.resource_address as resource_address,
    i.schema_version as schema_version,
    coalesce(i.sensitive_attributes, '{}'::jsonb) as sensitive_attributes,
    i.state_id as state_id,
    i.status as status
  from instances as i
  inner join states as s
    on i.state_id = s.id
  inner join tenants as t
    on t.id = s.tenant_id
),
outputs as not materialized (
  -- SECURITY (secret masking): value carries raw Terraform output values. When
  -- the output is marked sensitive its value is replaced with '__SENSITIVE__'
  -- before it leaves the database. See sgs_mql_paged.ml.
  select
    o.address as address,
    o.name as name,
    coalesce(o.sensitive, false) as sensitive,
    o.state_id as state_id,
    o.type as type,
    case
      when o.state_id in (select state_id from read_sensitive_states) then o.value
      when coalesce(o.sensitive, false) then to_jsonb('__SENSITIVE__'::text)
      else o.value
    end as value
  from outputs as o
  inner join states as s
    on o.state_id = s.id
  inner join tenants as t
    on t.id = s.tenant_id
),
check_results as not materialized (
  select
    c.config_addr as config_addr,
    c.object_kind as object_kind,
    c.state_id as state_id,
    c.status as status
  from check_results as c
  inner join states as s
    on s.id = c.state_id
),
check_entries as not materialized (
  select
    c.config_addr as config_addr,
    c.failure_messages as failure_messages,
    c.object_addr as object_addr,
    c.state_id as state_id,
    c.status as status
  from check_entries as c
  inner join states as s
    on s.id = c.state_id
),
transaction_apply_tasks as not materialized (
  -- The task that ran a tx's apply, for the transaction_output_chunks CTE below.
  -- It is not in the catalog (sgs_mql_paged.ml), so a user query cannot name
  -- it. It comes before the transactions CTE so that it reads the real table:
  -- the transactions CTE projects only the catalog columns, because a user
  -- query can read every column of a CTE with select * or to_jsonb(row).
  select
    tx.id as tx_id,
    tx.apply_task_id as apply_task_id
  from transactions as tx
  inner join tenants as t
    on t.id = tx.tenant_id
),
transactions as (
  select
    tx.completed_at as completed_at,
    tx.created_at as created_at,
    tx.id as id,
    tx.state as state,
    tx.tags as tags,
    tx.params as params,
    tx.tenant_id as tenant_id,
    tx.metadata as metadata,
    tx.created_by as created_by,
    tx.completed_by as completed_by
  from transactions as tx
  inner join tenants as t
    on t.id = tx.tenant_id
),
transaction_logs as not materialized (
  -- SECURITY (secret masking): data carries raw transaction-log payloads, which
  -- for instance/output rows embed the same secret-bearing state. pg_temp.mask_tx_log_data
  -- masks those values (instance attributes via sensitive_attributes, sensitive
  -- output values) before they leave the database. See sgs_mql_paged.ml.
  --
  -- SECURITY (RFD 1377): an ephemeral tfvar generally carries a secret, and its
  -- transaction log entry is the ONLY surviving copy of the value -- it is never
  -- committed to the [tfvars] table -- so this is the one place a reader can
  -- reach it. Masked by ACTION, not object_type: an ephemeral tfvar is stored
  -- as object_type 'tfvar' exactly like an ordinary one, whose value must
  -- remain visible.
  select
    txl.action as action,
    txl.created_at as created_at,
    -- PERFORMANCE (issue #1071): mask_tx_log_data only rewrites 'instance' and
    -- 'output' rows; every other object_type returns data unchanged. Gate the
    -- plpgsql call on those two types so the common log rows skip it entirely.
    case
      when txl.state_id in (select state_id from read_sensitive_states) then txl.data
      when txl.object_type in ('instance', 'output')
      then pg_temp.mask_tx_log_data(txl.object_type, txl.data)
      when txl.action = 'tfvar_ephemeral'
      then pg_temp.mask_tfvar_ephemeral_data(txl.data)
      -- SECURITY: the value of a root variable declared [sensitive = true], by
      -- its committed declaration or by one staged in the same transaction.
      when txl.action = 'tfvar_set'
           and (
             exists (
               select 1
               from hcl as hv
               where hv.state_id = txl.state_id
                 and hv.module_address = ''
                 and hv.fq_address = txl.data ->> 'var_address'
                 and pg_temp.hcl_variable_is_sensitive(hv.data)
             )
             or exists (
               select 1
               from transaction_logs as hl
               where hl.tx_id = txl.tx_id
                 and hl.action = 'hcl_set'
                 and hl.data ->> 'module' = ''
                 and hl.data ->> 'fq_address' = txl.data ->> 'var_address'
                 and pg_temp.hcl_variable_is_sensitive(hl.data -> 'data')
             )
           )
      then pg_temp.mask_tfvar_ephemeral_data(txl.data)
      else txl.data
    end as data,
    txl.id as id,
    txl.object_type as object_type,
    txl.state_id as state_id,
    txl.tx_id as tx_id,
    txl.user_id as user_id
  from transaction_logs as txl
  inner join transactions as tx
    on tx.id = txl.tx_id
),
hcl as not materialized (
  select
    h.fq_address as fq_address,
    h.created_at as created_at,
    -- SECURITY (mask policy): the configuration text is not a secret. A value
    -- in stored HCL is a value the user reads in the code, so [hcl] serves it
    -- as stored.
    h.data as data,
    h.file_refs as file_refs,
    hh.expanded as hints,
    h.id as id,
    h.module_address as module_address,
    h.module_source as module_source,
    h.path_attrs as path_attrs,
    h.refs as refs,
    h.state_id as state_id,
    h.updated_at as updated_at,
    -- RFD 1008 Phase 2: the local module a [module] block reaches, and the reads
    -- of each of its arguments, which a reader outside the walk needs to make the
    -- edge from a child [variable] to what its call gives it.
    h.child_source as child_source,
    h.child_version as child_version,
    h.module_input_edges as module_input_edges
  from hcl as h
  inner join states as s
    on s.id = h.state_id
  left join hcl_hints as hh
    on hh.state_id = h.state_id
   and hh.id = h.id
),
hcl_refs as not materialized (
  select
    hr.state_id as state_id,
    hr.id as id,
    hr.ref as ref,
    coalesce(hr.attr_path, '{}'::text[]) as attr_path,
    hr.index_kind as index_kind,
    coalesce(hr.index_val, 'null'::jsonb) as index_val,
    hr.is_bare as is_bare,
    hr.resolvable as resolvable,
    hr.from_depends_on as from_depends_on,
    hr.to_call as to_call,
    hr.ref_state_id as ref_state_id
  from hcl_refs as hr
  inner join states as s
    on s.id = hr.state_id
),
-- RFD 1008 Phase 3, "Where the hint travels and where it is stored".  The stored
-- hints of each block of the root and of each instance of a body block, by the
-- id of the instance.  The client reads the [filesets] channel with MQL.  This
-- CTE comes after [hcl], whose join names the table.
hcl_hints as not materialized (
  select
    hh.state_id as state_id,
    hh.id as id,
    hh.expanded as expanded,
    hh.filesets as filesets
  from hcl_hints as hh
  inner join states as s
    on s.id = hh.state_id
),
-- RFD 1008 Phase 1.  The module tables join the [states] anchor directly, the
-- same as [hcl] and [hcl_refs], and not through the [tf_modules] CTE: a leaf
-- joins only a materialised anchor.
tf_modules as not materialized (
  select
    tm.state_id as state_id,
    tm.source as source,
    tm.version as version,
    tm.created_at as created_at
  from tf_modules as tm
  inner join states as s
    on s.id = tm.state_id
),
tf_module_hcl as not materialized (
  select
    tmh.state_id as state_id,
    tmh.source as source,
    tmh.version as version,
    tmh.id as id,
    tmh.fq_address as fq_address,
    -- SECURITY (mask policy): the configuration text is not a secret. A value
    -- in stored HCL is a value the user reads in the code, so [tf_module_hcl]
    -- serves it as stored.
    tmh.data as data,
    tmh.refs as refs,
    tmh.path_attrs as path_attrs,
    tmh.created_at as created_at,
    tmh.updated_at as updated_at,
    tmh.child_source as child_source,
    tmh.child_version as child_version,
    tmh.module_input_edges as module_input_edges
  from tf_module_hcl as tmh
  inner join states as s
    on s.id = tmh.state_id
),
tf_module_hcl_refs as not materialized (
  select
    tmr.state_id as state_id,
    tmr.source as source,
    tmr.version as version,
    tmr.id as id,
    tmr.ref as ref,
    coalesce(tmr.attr_path, '{}'::text[]) as attr_path,
    tmr.index_kind as index_kind,
    coalesce(tmr.index_val, 'null'::jsonb) as index_val,
    tmr.is_bare as is_bare,
    tmr.resolvable as resolvable,
    tmr.from_depends_on as from_depends_on,
    tmr.to_call as to_call
  from tf_module_hcl_refs as tmr
  inner join states as s
    on s.id = tmr.state_id
),
-- RFD 1008 Phase 2, "Module connections".  One row for each call path to a
-- module: [[]] is the root, and [p || c] is a call path for each call path [p]
-- and each [module] block [c] of the body at [p] that names a module.  The
-- number of calls of a module is the number of its rows.  A call whose module
-- is already on its own path is not followed: Terraform refuses a module that
-- calls itself, and a state that holds one must still give a finite answer.
-- [Sgs_reifier_subgraph2_calls.View] is the OCaml counterpart, and
-- the integration test [tf_module_calls_witness] compares the two.
--
-- The recursion is local to this CTE, thus each name that it reads is a
-- tenant-scoped CTE above.  The label is the first label of the parsed block,
-- and [module_address] is built from the labels; no address is taken apart.
tf_module_calls as not materialized (
  with recursive call_paths (state_id, call_path, source, version, path_sources, path_versions) as (
    select h.state_id,
           array[coalesce(h.data->0->'labels'->>0, '')],
           h.child_source,
           coalesce(h.child_version, ''),
           array['', h.child_source],
           array['', coalesce(h.child_version, '')]
    from hcl as h
    where h.module_address = ''
      and h.data->0->>'type' = 'module'
      and h.child_source is not null
      and (h.child_source, coalesce(h.child_version, '')) <> ('', '')
    union all
    select p.state_id,
           p.call_path || coalesce(b.data->0->'labels'->>0, ''),
           b.child_source,
           coalesce(b.child_version, ''),
           p.path_sources || b.child_source,
           p.path_versions || coalesce(b.child_version, '')
    from call_paths as p
    inner join tf_module_hcl as b
      on b.state_id = p.state_id
     and b.source = p.source
     and b.version = p.version
    where b.data->0->>'type' = 'module'
      and b.child_source is not null
      and not exists (
        select 1
        from unnest(p.path_sources, p.path_versions) as on_path (source, version)
        where (on_path.source, on_path.version) = (b.child_source, coalesce(b.child_version, '')))
  )
  select cp.state_id as state_id,
         cp.call_path as call_path,
         'module.' || array_to_string(cp.call_path, '.module.') as module_address,
         cp.source as source,
         cp.version as version
  from call_paths as cp
),
-- RFD 1008 Phase 3.  The scope of each module in the revision of a state: its
-- scope hash and kind, and the hash of each node of its body.
tf_module_revision_hashes as not materialized (
  select
    tmrh.state_id as state_id,
    tmrh.source as source,
    tmrh.version as version,
    tmrh.kind as kind,
    tmrh.hash as hash
  from tf_module_revision_hashes as tmrh
  inner join states as s
    on s.id = tmrh.state_id
),
tf_module_revision_node_hashes as not materialized (
  select
    tmrn.state_id as state_id,
    tmrn.source as source,
    tmrn.version as version,
    tmrn.key as key,
    tmrn.hash as hash
  from tf_module_revision_node_hashes as tmrn
  inner join states as s
    on s.id = tmrn.state_id
),
files as not materialized (
  select
    f.state_id as state_id,
    f.filepath as filepath,
    f.content_hash as content_hash,
    -- RFD 1008 Phase 3: the client reads an inside file of a remote package from
    -- its row.  The bytes are base64 text, as the [content] of a [file_set].
    encode(f.content, 'base64') as content,
    f.mode as mode,
    coalesce(f.template_vars, '{}'::text[]) as template_vars,
    f.module_address as module_address,
    f.id as id,
    -- RFD 1008 Phase 2: a path that a read names has a row also when no file is
    -- at it, and then [present] is false.
    f.present as present
  from files as f
  inner join states as s
    on s.id = f.state_id
),
-- RFD 1008 Phase 2.  The link from a block that reads a file to the file, at one
-- call.  The reader is named by its call path and its id in its body: a block of
-- a body has its module in [body_source] and [body_version], and a block of the
-- root has neither and the empty call path.
filepath_refs as not materialized (
  select
    fr.state_id as state_id,
    fr.id as id,
    fr.call_path as call_path,
    fr.body_source as body_source,
    fr.body_version as body_version,
    fr.ref as ref,
    fr.filepath as filepath,
    fr.template_var as template_var,
    fr.file_id as file_id,
    -- The read itself: its call key, which names the use site with the block, and
    -- the collector fields.
    fr.call_key as call_key,
    fr.file_function as file_function,
    fr.refs as refs,
    fr.template_vars as template_vars,
    fr.fileset_rel as fileset_rel,
    fr.inlined_file_expr as inlined_file_expr,
    -- RFD 1008 Phase 3: the entry of the folder read of a member.
    fr.fileset_dir as fileset_dir,
    fr.fileset_pattern as fileset_pattern
  from filepath_refs as fr
  inner join states as s
    on s.id = fr.state_id
),
tfvars as not materialized (
  select
    tv.state_id as state_id,
    tv.id as id,
    tv.var_address as var_address,
    tv.file as file,
    -- SECURITY: the value of a variable declared [sensitive = true]. A var file
    -- can hold a value that never enters the repository -- a CI secret, a [--var]
    -- on a command line, an encrypted var file -- so this arm masks every
    -- tenant. [hcl] is the scoped CTE above, whose [data] keeps the [sensitive]
    -- attribute, and the mask reads the declaration, not the default.
    case
      when tv.state_id in (select state_id from read_sensitive_states) then tv.data
      when exists (
        select 1
        from hcl as hv
        where hv.state_id = tv.state_id
          and hv.module_address = ''
          and hv.fq_address = tv.var_address
          and pg_temp.hcl_variable_is_sensitive(hv.data)
      )
      then to_jsonb('__SENSITIVE__'::text)
      else tv.data
    end as data
  from tfvars as tv
  inner join states as s
    on s.id = tv.state_id
),
transaction_subgraphs as not materialized (
  select
    ts.tx_id as tx_id,
    ts.state_id as state_id,
    ts.node_type as node_type,
    ts.direction as direction,
    ts.depth as depth,
    ts.item as item
  from transaction_subgraphs as ts
  inner join transactions as tx
    on tx.id = ts.tx_id
),
transaction_output_chunks as not materialized (
  -- The captured output of a transaction's apply, as the stored chunk rows of
  -- the task that ran it (transaction_apply_tasks). A task's rows hold the
  -- base64 of a JSON payload, cut across idx in order. Reassembly (concatenate,
  -- base64-decode, parse) is the reader's job. payload names what the rows
  -- reassemble to, from the task's state: a completed apply stored its stdout
  -- (a JSON string), a failed one its run-failure record.
  --
  -- SECURITY (no masking, by design -- #2122): unlike instances, outputs
  -- and transaction_logs above, run output is served as stored. The
  -- payload is base64 cut across rows, so a row cannot be masked on its own
  -- anyway, and the text is what tofu already rendered with its
  -- "(sensitive value)" redaction. Tenant membership is the whole of the
  -- control, here and on the endpoint alike.
  select
    tat.tx_id as tx_id,
    tr.idx as idx,
    tr.data as data,
    case when tk.state = 'completed' then 'apply_stdout' else 'run_failure' end as payload
  from task_results as tr
  inner join tasks as tk
    on tk.id = tr.task_id
  inner join transaction_apply_tasks as tat
    on tat.apply_task_id = tr.task_id
),
transaction_plan_operations as not materialized (
  -- Per-resource plan operations persisted at preview-finalize. One row per changed resource
  -- instance. Scoped through the transactions anchor. Serves
  -- GET /api/v1/tx/{tx_id}/plan-operations.
  select
    po.tx_id as tx_id,
    po.address as address,
    po.operation as operation
  from transaction_plan_operations as po
  inner join transactions as tx
    on tx.id = po.tx_id
),
revision_hashes as not materialized (
  select
    r.created_at as created_at,
    r.hash as hash,
    r.key as key,
    r.state_id as state_id,
    r.tx_id as tx_id,
    r.user_id as user_id
  from revision_hashes as r
  inner join states as s
    on s.id = r.state_id
),
revision_tx_hashes as not materialized (
  select
    r.created_at as created_at,
    r.hash as hash,
    r.key as key,
    r.state_id as state_id,
    r.tx_id as tx_id,
    r.user_id as user_id
  from revision_tx_hashes as r
  inner join states as s
    on s.id = r.state_id
),
cost_snapshots as (
  -- tenant_id is denormalised at write time, so scoping is a direct join on
  -- the tenant-membership CTE (no traversal through states needed). Money
  -- columns are cast to text on the way out so the JSON wire preserves
  -- precision; this matches the cost read API.
  select
    cs.id as id,
    cs.state_id as state_id,
    cs.tenant_id as tenant_id,
    cs.tx_id as tx_id,
    cs.calculated_at as calculated_at,
    cs.kind as kind,
    cs.source as source,
    cs.triggered_by as triggered_by,
    cs.currency as currency,
    cs.monthly_cost::text as monthly_cost,
    cs.hourly_cost::text as hourly_cost,
    cs.resource_count as resource_count,
    cs.supported_count as supported_count,
    cs.priced_count as priced_count,
    cs.pricing_service_version as pricing_service_version
  from cost_snapshots as cs
  inner join tenants as t
    on t.id = cs.tenant_id
),
cost_snapshot_resources as not materialized (
  -- No tenant_id column; scope is inherited from the (already tenant-scoped)
  -- cost_snapshots CTE above by joining on snapshot_id.
  select
    csr.snapshot_id as snapshot_id,
    csr.address as address,
    csr.type as type,
    csr.provider as provider,
    csr.region as region,
    csr.supported as supported,
    csr.no_price as no_price,
    csr.monthly_cost::text as monthly_cost,
    csr.hourly_cost::text as hourly_cost,
    csr.components as components,
    csr.tags as tags,
    csr.cloud_resource_id as cloud_resource_id
  from cost_snapshot_resources as csr
  inner join cost_snapshots as cs
    on cs.id = csr.snapshot_id
),
security_scans as (
  -- Scoped via the (tenant_id-bearing) row's own tenant_id, joined to the
  -- caller-visible tenants CTE.
  select
    ss.id as id,
    ss.state_id as state_id,
    ss.tenant_id as tenant_id,
    ss.tx_id as tx_id,
    ss.scanned_at as scanned_at,
    ss.kind as kind,
    ss.triggered_by as triggered_by,
    ss.scanner as scanner,
    ss.scanner_version as scanner_version,
    ss.status as status,
    ss.finding_count as finding_count,
    ss.severity_breakdown as severity_breakdown,
    ss.error_message as error_message
  from security_scans as ss
  inner join tenants as t
    on t.id = ss.tenant_id
),
security_scan_findings as not materialized (
  -- No tenant_id column; scope is inherited from the (already tenant-scoped)
  -- security_scans CTE above by joining on scan_id.
  select
    sf.scan_id as scan_id,
    sf.fingerprint as fingerprint,
    sf.check_id as check_id,
    sf.resource_fq_address as resource_fq_address,
    sf.state_id as state_id,
    sf.source_file as source_file,
    sf.source_start_line as source_start_line,
    sf.source_end_line as source_end_line,
    sf.severity_base as severity_base,
    sf.severity_effective as severity_effective,
    sf.severity_reason as severity_reason,
    sf.blast_radius_resource_count as blast_radius_resource_count,
    coalesce(sf.blast_radius_modules, '{}'::text[]) as blast_radius_modules,
    sf.is_internet_reachable as is_internet_reachable,
    sf.internet_reachability_evidence as internet_reachability_evidence,
    coalesce(sf.cross_state_refs, '{}'::uuid[]) as cross_state_refs,
    s.workspace as workspace,
    sf.first_seen_scan_id as first_seen_scan_id,
    sf.resolved_scan_id as resolved_scan_id
  from security_scan_findings as sf
  inner join security_scans as ss
    on ss.id = sf.scan_id
  inner join states as s
    on s.id = sf.state_id
),
focus_billing_sources as not materialized (
  -- tenant_id is denormalised on the row, so scoping is a direct join on the
  -- tenant-membership CTE (like cost_snapshots). This table holds no secret or
  -- credential columns (credentials resolve ambiently via DuckDB's
  -- credential_chain), so every column is projected as-is with no masking.
  select
    fbs.id as id,
    fbs.tenant_id as tenant_id,
    fbs.provider as provider,
    fbs.source_uri as source_uri,
    fbs.region as region,
    fbs.window_months as window_months,
    fbs.enabled as enabled,
    fbs.last_status as last_status,
    fbs.last_error as last_error,
    fbs.last_synced_at as last_synced_at,
    fbs.last_row_count as last_row_count,
    fbs.created_at as created_at,
    fbs.updated_at as updated_at
  from focus_billing_sources as fbs
  inner join tenants as t
    on t.id = fbs.tenant_id
){{terrateam_ctes}},
q as (
-- A placeholder that MQL reads.  The query of the user takes its place at the request; see
-- [Sgs_mql_paged.Sql.select_page_sql].
select 1 as placeholder
)
select to_json(q) from q
