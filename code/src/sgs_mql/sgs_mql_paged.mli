(** MQL over the tenant-scoped catalog (#1720): the table allow-list, the compile-and-execute
    pipeline, the keyset pagination with its [Link] headers, and the typed paged response a list
    endpoint is built from -- build the query as an {!Mql.Build} AST and hand it to {!respond} with
    how to decode a row and shape the body. *)

(** Row-limit policy: a query that names no [LIMIT] gets [default_limit] rows, an explicit [LIMIT]
    is capped at [max_limit]. *)
val default_limit : int

val max_limit : int

(** The table/column allow-list, base variant (stategraph tables only). *)
val schema : Mql_to_pgsql.Schema.t

(** The orchestration variant: {!schema} plus the catalog-generated terrateam tables. *)
val schema_orchestration : Mql_to_pgsql.Schema.t

(** Pagination decision attached to a {!page}: either a cursor pair, or one of the diagnostic tags
    explaining why pagination is unavailable. *)
type pagination_decision =
  [ `Paginate of string option * string option
  | `Paginate_err of string
  | `Missing_order_by
  | `No_paginate
  ]
[@@deriving show]

(** One page of a query's result: the pagination decision, the row payload (each row already
    trimmed), the effective limit the caller asked for, and whether that limit was the server
    [default_limit] applied to a query with no explicit [LIMIT] that had more rows than the default
    ([default_limit_applied]) -- a result truncated by the server default rather than by the
    caller's own [LIMIT]. *)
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
  | (* Rendering the compiled query back to SQL failed. Unreachable for a query
       [Mql_to_pgsql] produced, but [Mql.Ast.to_string] reports rather than
       raises, so the error is carried. *)
    Mql.Ast.err
  ]
[@@deriving show]

(** [query ?sensitive ?tz ?page ~caps config storage user ast] runs [ast] against the caller's
    tenants: the page cursor is applied, the query compiled against the catalog and executed under
    the configured statement timeout (and [tz], when given), the rows trimmed to the effective
    limit, and the next/prev cursors decided.

    [sensitive] asks for the values of the states the [read-sensitive] grant of [caps] covers. When
    it is [false], the default, every masked column of every state is replaced by the mask before
    the row leaves the database. The guard is built from [caps], so no caller can read with a grant
    other than the session's.

    [caps] are the capabilities the caller's session resolved to. [tenant_members] shows the members
    of the caller's tenants whose members [caps] manage (administering the tenant, or holding
    [users-manage] over it), and of no other tenant. *)
val query :
  ?sensitive:bool ->
  ?tz:string ->
  ?page:Mql_to_pgsql.Page.t ->
  caps:Sg_caps.t ->
  Sgs_config.t ->
  Sgs_storage.t ->
  Sgs_user.stored Sgs_user.t ->
  Mql.Ast.t ->
  (page, [> query_err ]) result Abb.Future.t

(** Build the [Link: rel="next", rel="prev"] response header given the prev/next cursor pair and the
    current request's URL. Each cursor is the opaque string {!query} returned. *)
val mk_pagination_headers :
  prev:string option -> next:string option -> (string, 'a) Brtl_ctx.t -> Cohttp.Header.t

(** Bound [ast] to [limit] rows when a positive one was asked for, else to [default] when the
    endpoint has one; otherwise the query keeps its own limit, or falls back to {!default_limit}. *)
val with_limit : ?default:int -> int option -> Mql.Ast.t -> Mql.Ast.t

(** Answer 400 with a [bad-request-err] body carrying [id] and the optional [data]. *)
val bad_request :
  id:string -> data:string option -> ('a, 'b) Brtl_ctx.t -> ('a, Brtl_rspnc.t) Brtl_ctx.t

(** [parse_page_param raw] is the cursor a request carries as [raw]. Anything that is not a
    well-formed cursor (the only source of one is us) is [None], the first page. *)
val parse_page_param : string option -> Mql_to_pgsql.Page.t option

(** [respond_query_err ~src ~tag ctx err] answers a failed {!query} of an endpoint that builds its
    own AST: [400] [bad-request-err] for a cursor that does not fit the query ([APPLY_PAGE_ERR]) and
    for a statement timeout ([TIMEOUT_ERR]), [500] for the rest. The log lines are labelled [tag].
*)
val respond_query_err :
  src:Logs.src ->
  tag:string ->
  ('a, 'b) Brtl_ctx.t ->
  [< query_err ] ->
  ('a, Brtl_rspnc.t) Brtl_ctx.t

(** [respond ~src ~tag ~decode_row ~body ~page ~caps config storage user ast ctx] serves one page of
    [ast]: the rows are decoded with [decode_row], the body is [body ~rows ~limit] ([limit] being
    the effective row limit, for responses that echo it), and the [Link] header carries the
    next/prev cursors when the page is one of several. [page] is the raw [page] query parameter,
    read by {!parse_page_param}. [caps] are as in {!query}. *)
val respond :
  src:Logs.src ->
  tag:string ->
  decode_row:(Yojson.Safe.t -> ('row, string) result) ->
  body:(rows:'row list -> limit:int -> Yojson.Safe.t) ->
  page:string option ->
  caps:Sg_caps.t ->
  Sgs_config.t ->
  Sgs_storage.t ->
  Sgs_user.stored Sgs_user.t ->
  Mql.Ast.t ->
  (string, 'a) Brtl_ctx.t ->
  (string, Brtl_rspnc.t) Brtl_ctx.t Abb.Future.t

module Tests : sig
  (** The page query with the terrateam CTE block spliced in ([orchestration:true]) or not, exactly
      as {!query} sends it modulo the body of its [q] CTE, where the query of the user goes. *)
  val select_page_sql : orchestration:bool -> string

  (** The page query that {!query} sends for the compiled query of the user, which is in the [q]
      CTE. The tests read it to make sure that the query of the user is in [q], after all the
      tenant-scoped CTEs. *)
  val select_page_query : orchestration:bool -> Mql.Ast.t -> (string, [> Mql.Ast.err ]) result

  (** The five bindables of the guard, in the order the statement declares them: the tenant rules,
      their prefix flags, the state rules, their prefix flags, and the read flags. Each rule is a
      [(tenant, tenant prefix, state, state prefix, reads)] tuple. The tests read it to make sure
      each rule lands in its own column and none is transposed with a neighbour of the same type. *)
  val guard_columns :
    (string * bool * string * bool * bool) list ->
    string list * bool list * string list * bool list * bool list

  (** The page statement with every [$name] resolved to its position. The tests read it to make sure
      that each placeholder the SQL names is one {!query} binds, and in the same order. *)
  val select_page_statement : unit -> (string, Pgsql_io.sql_parse_err) result
end
