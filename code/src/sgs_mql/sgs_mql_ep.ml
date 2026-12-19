let src = Logs.Src.create "mql_ep"

module Logs = (val Logs.src_log src : Logs.LOG)
module Br = Sgs_api_components.Bad_request_err

(* Parse the query string, then run it through the MQL core, which decides per row whether its
   sensitive values may be read. *)
let run_query ~caps ~sensitive config storage user q tz page =
  let open Abbs_fc.Infix_result_monad in
  Abb.Future.return (Mql.Ast.of_string q)
  >>= fun ast -> Sgs_mql_paged.query ~sensitive ?tz ?page ~caps config storage user ast

(* Respond with [rows] as a JSON array, optionally attaching [headers]. *)
let respond_rows ?headers ctx rows =
  let body = Yojson.Safe.to_string (`List rows) in
  Abb.Future.return (Brtl_ctx.set_response (Brtl_rspnc.create ?headers ~status:`OK body) ctx)

(* Respond with a 400 carrying a [Bad_request_err]. *)
let respond_bad_request ctx id data =
  let body = Yojson.Safe.pretty_to_string @@ Br.to_yojson { Br.id; data } in
  Abb.Future.return (Brtl_ctx.set_response (Brtl_rspnc.create ~status:`Bad_request body) ctx)

(* Respond with a 500 and an empty body. *)
let respond_internal_error ctx = Abb.Future.return (Sgs_eplib.respond_internal_error ctx)
let pagination_error_headers err = Cohttp.Header.of_list [ ("mql-pagination-error", err) ]

(* When the result was truncated by [default_limit] (the caller named no LIMIT
   and more rows existed), advertise it so a client can tell a server-default cap
   from its own explicit-LIMIT page boundary -- the response is otherwise
   byte-identical. Additive: existing cursor consumers ignore the header. *)
let with_default_limit_header ~default_limit_applied headers =
  if default_limit_applied then
    Cohttp.Header.add
      headers
      "mql-default-limit-applied"
      (string_of_int Sgs_mql_paged.default_limit)
  else headers

(* How [respond] answers an error: a 400 that carries the id and data of a
   [Bad_request_err], or a 500.  [respond] and [Tests.status_of_err] read this
   one mapping, thus the tests see the status that the endpoint gives. *)
type err_response =
  | Bad_request of {
      id : string;
      data : string option;
    }
  | Internal_error

let err_response = function
  | #Mql_to_pgsql.apply_page_err as err ->
      Bad_request { id = "APPLY_PAGE_ERR"; data = Some (Mql_to_pgsql.show_apply_page_err err) }
  | `Table_access_err name -> Bad_request { id = "TABLE_ACCESS_ERR"; data = Some name }
  | `Func_access_err name -> Bad_request { id = "FUNC_ACCESS_ERR"; data = Some name }
  | `Cast_err name -> Bad_request { id = "CAST_ERR"; data = Some name }
  (* A construct MQL reads so that it can read the SQL of this repository, but
     that a query from outside must not get. *)
  | `Construct_not_allowed_err name ->
      Bad_request { id = "CONSTRUCT_NOT_ALLOWED_ERR"; data = Some name }
  | `Type_mismatch_err _ as err ->
      Bad_request { id = "TYPE_MISMATCH_ERR"; data = Some (Mql_to_pgsql.show_of_mql_err err) }
  | `Unknown_column_err column -> Bad_request { id = "UNKNOWN_COLUMN_ERR"; data = Some column }
  | `Invalid_identifier_err name -> Bad_request { id = "INVALID_IDENTIFIER_ERR"; data = Some name }
  (* Unreachable from this endpoint -- [run_query] parses with the default
     [variables:false], so a [$name] never gets as far as the compiler.  Handled
     for the case an AST reaches [of_mql] by another route. *)
  | `Variable_err name -> Bad_request { id = "VARIABLE_ERR"; data = Some name }
  (* Unreachable from here -- [run_query] parses with no [Mql.Feature] enabled,
     so a locking clause cannot even be lexed into an AST. Handled because
     [of_mql] refuses it independently of that gate. *)
  | `Locking_not_allowed_err -> Bad_request { id = "LOCKING_NOT_ALLOWED_ERR"; data = None }
  (* Also unreachable from here: a write cannot be parsed without the
     [Mql.Feature.Data_modifying] opt-in, which this endpoint never passes. *)
  | `Data_modifying_not_allowed_err ->
      Bad_request { id = "DATA_MODIFYING_NOT_ALLOWED_ERR"; data = None }
  | `Ddl_not_allowed_err -> Bad_request { id = "DDL_NOT_ALLOWED_ERR"; data = None }
  (* The compiler's post-condition audit rejected the compiler's OWN output: a
     guard did not fire and we were about to emit a query naming something
     outside the schema. That is our bug, not the caller's, so it is a 500 and it
     is logged at error level -- this should never appear in a log. *)
  | #Mql_to_pgsql.audit_err -> Internal_error
  | `Ambiguous_column_err column -> Bad_request { id = "AMBIGUOUS_COLUMN_ERR"; data = Some column }
  | #Mql.Ast.err as err -> Bad_request { id = "QUERY_ERR"; data = Some (Mql.Ast.show_err err) }
  | `Syntax_err { Pgsql_io.message; _ } | `Pgsql_err { Pgsql_io.message; _ } ->
      Bad_request { id = "QUERY_ERR"; data = Some message }
  | `Statement_timeout -> Bad_request { id = "TIMEOUT_ERR"; data = None }
  | #Pgsql_io.err | #Pgsql_pool.err -> Internal_error

(* Translate the outcome of [run_query] into the endpoint's HTTP response. *)
let respond ctx = function
  | Ok { Sgs_mql_paged.pagination = `Paginate (prev, next); rows; default_limit_applied; limit = _ }
    ->
      respond_rows
        ~headers:
          (with_default_limit_header
             ~default_limit_applied
             (Sgs_mql_paged.mk_pagination_headers ~prev ~next ctx))
        ctx
        rows
  | Ok { Sgs_mql_paged.pagination = `Paginate_err err; rows; default_limit_applied; limit = _ } ->
      respond_rows
        ~headers:(with_default_limit_header ~default_limit_applied (pagination_error_headers err))
        ctx
        rows
  | Ok { Sgs_mql_paged.pagination = `Missing_order_by; rows; default_limit_applied; limit = _ } ->
      respond_rows
        ~headers:
          (with_default_limit_header
             ~default_limit_applied
             (pagination_error_headers "ORDER_BY_MISSING"))
        ctx
        rows
  | Ok { Sgs_mql_paged.pagination = `No_paginate; rows; default_limit_applied = _; limit = _ } ->
      respond_rows ctx rows
  | Error err -> (
      match err_response err with
      | Bad_request { id; data } ->
          Logs.info (fun m ->
              m "%s : %s : %a" (Brtl_ctx.token ctx) id Sgs_mql_paged.pp_query_err err);
          respond_bad_request ctx id data
      | Internal_error ->
          Logs.err (fun m ->
              m "%s : MQL_INTERNAL_ERR : %a" (Brtl_ctx.token ctx) Sgs_mql_paged.pp_query_err err);
          respond_internal_error ctx)

(* Why a [page] value names no page: it is no JSON at all, or it is JSON that is no
   [Mql_to_pgsql.Page.t] -- then the payload carries the [Yojson.Safe.show] of the parsed value and
   the error that [Mql_to_pgsql.Page.of_yojson] gave. *)
type page_reject =
  [ `Not_json_err of string
  | `Not_a_page_err of string * string
  ]
[@@deriving show]

(* Decode the first [page] value: the cursor it names, or the reason it names none. Pure, so the
   route shape and the reject response read it without a log source or a context. *)
let decode_page_arg ~value =
  let open CCResult.Infix in
  CCOption.wrap Yojson.Safe.from_string value
  |> CCOption.to_result (`Not_json_err value)
  >>= fun json ->
  Mql_to_pgsql.Page.of_yojson json
  |> CCResult.map_err (fun err -> `Not_a_page_err (Yojson.Safe.show json, err))

(* The bare 404 that the hand-written route gave for a [page] value that names no page, with one
   warning recording what the caller sent. *)
let respond_not_found ~ctx ~reject =
  let () =
    match reject with
    | `Not_json_err value ->
        Logs.warn (fun m -> m "%s : MQL_PAGE_NOT_JSON : %s" (Brtl_ctx.token ctx) value)
    | `Not_a_page_err (json, err) ->
        Logs.warn (fun m -> m "%s : MQL_PAGE_NOT_A_PAGE : %s : %s" (Brtl_ctx.token ctx) json err)
  in
  Abb.Future.return (Brtl_ctx.set_response (Brtl_rspnc.create ~status:`Not_found "") ctx)

(* What the [page] query parameter names: no cursor (the first page), one cursor, or a value that
   is no cursor at all, with the reason. *)
type page_arg =
  | First_page
  | Cursor of Mql_to_pgsql.Page.t
  | Reject of page_reject

(* api.json declares [page] as an array, so the generated route carries its raw strings and the
   handler decodes the first one, as the hand-written route did. A value that is not the JSON of a
   [Mql_to_pgsql.Page.t] names no page. The bare 404 for it is inherited from the hand-written
   route, whose [page] parameter decoder sat in [Brtl_rtng.Query.option] and made an undecodable
   value name no route; what this endpoint adds on top of the 404 is the warning that
   [respond_not_found] logs. [Sgs_mql_paged.parse_page_param] decodes for a different caller and is
   intentionally not shared. *)
let page_of_query page =
  match page with
  | Some (value :: _) -> (
      match decode_page_arg ~value with
      | Ok page -> Cursor page
      | Error reject -> Reject reject)
  | Some [] | None -> First_page

(* The core of the endpoint: run the query as the session's user, with the request's own flag. *)
let run' ?page config storage tz q sensitive =
  Sgs_user_session.with_session ~caps:Sgs_user_session.Caps.allow_all ~f:(fun session ->
      Brtl_ep.run_json ~f:(fun ctx ->
          let open Abb.Future.Infix_monad in
          let user = Sgs_user_session.Session.user session in
          let caps = Sgs_user_session.Session.capabilities session in
          let sensitive = CCOption.get_or ~default:false sensitive in
          run_query ~caps ~sensitive config storage user q tz page >>= respond ctx))

(* The arguments are the query parameters in the order the generated route gives them, which is the
   order of the parameters in api.json: [page], [tz], [q], [sensitive]. *)
let run config storage page tz q sensitive =
  match page_of_query page with
  | Reject reject ->
      Brtl_ep.run ~content_type:"text/html" ~f:(fun ctx -> respond_not_found ~ctx ~reject)
  | First_page -> run' config storage tz q sensitive
  | Cursor page -> run' ~page config storage tz q sensitive

module Schema = struct
  (* The schema-endpoint body, built from the compiler's schema plus the
     endpoint's row-limit policy via the generated [mql-schema-response] type so
     the wire shape stays pinned to api.json. The table/column map is reused
     verbatim from [Mql_to_pgsql.Schema.to_yojson] -- its single definition --
     rather than re-walked here; on the (unreachable) parse failure we fall back
     to the legacy tables-only body so the endpoint never fails over a
     serialization quirk. Computed once per variant: the schemas and limits are
     constants, and [run] picks the variant from the config flag so the wire
     schema advertises exactly the tables queries can name. *)
  let response_json_of_schema schema =
    let module R = Sgs_api_components.Mql_schema_response in
    let schema_json = Mql_to_pgsql.Schema.to_yojson schema in
    match R.Tables.of_yojson (Yojson.Safe.Util.member "tables" schema_json) with
    | Ok tables ->
        R.to_yojson
          {
            R.tables;
            default_limit = Sgs_mql_paged.default_limit;
            max_limit = Sgs_mql_paged.max_limit;
          }
    | Error _ -> schema_json

  let response_json = response_json_of_schema Sgs_mql_paged.schema
  let response_json_orchestration = response_json_of_schema Sgs_mql_paged.schema_orchestration

  let run config =
    Sgs_user_session.with_user ~caps:Sgs_user_session.Caps.allow_all ~f:(fun _user ->
        Brtl_ep.run_json ~f:(fun ctx ->
            let body =
              Yojson.Safe.to_string
                (if Sgs_config.orchestration_enabled config then response_json_orchestration
                 else response_json)
            in
            Abb.Future.return @@ Brtl_ctx.set_response (Brtl_rspnc.create ~status:`OK body) ctx))
end

module Tests = struct
  let response_json = Schema.response_json
  let response_json_orchestration = Schema.response_json_orchestration

  let status_of_err err =
    match err_response err with
    | Bad_request _ -> `Bad_request
    | Internal_error -> `Internal_server_error
end
