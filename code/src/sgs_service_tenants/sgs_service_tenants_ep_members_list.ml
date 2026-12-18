let src = Logs.Src.create "ep_members_list"

module Logs = (val Logs.src_log src : Logs.LOG)
module Common = Sgs_service_tenants_members_common
module Response = Sgs_api_components_tenant_members_response

let log_tag = "TENANT_MEMBERS_LIST"

(* Bounded so a caller cannot ask for the whole table in one page. *)
let max_page_size = 100

type page_err =
  [ `Row_decode_err of Yojson.Safe.t
  | `Pagination_err of Sgs_mql_paged.pagination_decision
  ]
[@@deriving show]

(* One row of a page: the member it names.  The member itself is read by [Sgs_tenant.find_members],
   which classifies its grants over the tenant from the capabilities that MQL does not serve. *)
module Row = struct
  type t = { user_id : string } [@@deriving of_yojson { strict = false }]
end

module Count = struct
  type t = { total_count : int } [@@deriving of_yojson { strict = false }]
end

(* The members of [tenant] that [search] keeps: those whose name or email contains it, ignoring
   case.  [strpos] is a literal substring test: every character of [search] stands for itself, where
   LIKE would read [%] and [_] as wildcards. *)
let matching tenant search =
  let module B = Mql.Build in
  let in_tenant = B.eq (B.id "tenant_id") (B.string (Uuidm.to_string (Sgs_tenant.id tenant))) in
  let contains column search =
    B.gt
      (B.func "strpos" [ B.func "lower" [ B.id column ]; B.func "lower" [ B.string search ] ])
      (B.int 0)
  in
  CCOption.map_or
    ~default:in_tenant
    (fun search -> B.and_ in_tenant (B.or_ (contains "name" search) (contains "email" search)))
    search

(* Oldest membership first.  Members added together share a [joined_at], so [user_id] completes the
   key, and the keyset cursor splits them cleanly across a page boundary. *)
let page_ast ~search ~limit tenant =
  let module B = Mql.Build in
  Sgs_mql_paged.with_limit (Some limit)
  @@ B.select
       ~from:[ B.table "tenant_members" ]
       ~cols:(B.columns [ B.col (B.id "user_id"); B.col (B.id "joined_at") ])
       ~where:(matching tenant search)
       ~order_by:[ B.order_by (B.id "joined_at"); B.order_by (B.id "user_id") ]
       ()

(* The number of members [search] keeps: the same on every page. *)
let count_ast ~search tenant =
  let module B = Mql.Build in
  B.select
    ~from:[ B.table "tenant_members" ]
    ~cols:(B.columns [ B.col ~alias:"total_count" B.count_star ])
    ~where:(matching tenant search)
    ()

let member_id row =
  match Row.of_yojson row with
  | Ok { Row.user_id } -> CCOption.to_result (`Row_decode_err row) (Uuidm.of_string user_id)
  | Error _ -> Error (`Row_decode_err row)

let total_count = function
  | [ row ] ->
      CCResult.map_err (fun _ -> `Row_decode_err row) (Count.of_yojson row)
      |> CCResult.map (fun { Count.total_count } -> total_count)
  | rows -> Error (`Row_decode_err (`List rows))

(* The AST is ours, so a page that cannot be chained is a defect, whose symptom would be a last page
   that is not the last. *)
let next_cursor = function
  | `Paginate (_, next) -> Ok next
  | `No_paginate -> Ok None
  | (`Paginate_err _ | `Missing_order_by) as decision -> Error (`Pagination_err decision)

let page ~caps ~search ~cursor ~limit config storage user tenant =
  let open Abbs_fc.Infix_result_monad in
  let limit = CCInt.max 1 (CCInt.min max_page_size limit) in
  Sgs_mql_paged.query
    ?page:(Sgs_mql_paged.parse_page_param cursor)
    ~caps
    config
    storage
    user
    (page_ast ~search ~limit tenant)
  >>= fun { Sgs_mql_paged.rows; pagination; limit; default_limit_applied = _ } ->
  Sgs_mql_paged.query ~caps config storage user (count_ast ~search tenant)
  >>= fun count ->
  Abb.Future.return
    (let open CCResult.Infix in
     CCResult.map_l member_id rows
     >>= fun user_ids ->
     total_count count.Sgs_mql_paged.rows
     >>= fun total_count ->
     next_cursor pagination >|= fun next_cursor -> (user_ids, total_count, next_cursor))
  >>= fun (user_ids, total_count, next_cursor) ->
  Pgsql_pool.with_conn storage ~f:(Sgs_tenant.find_members tenant user_ids)
  >>| fun members ->
  (* [find_members] answers in no particular order: the page's order is the listing's. *)
  let members =
    CCList.filter_map
      (fun id -> CCList.find_opt (fun m -> Uuidm.equal m.Sgs_tenant.Member.id id) members)
      user_ids
  in
  {
    Response.members = CCList.map Common.member_to_api members;
    total_count;
    limit;
    has_more = CCOption.is_some next_cursor;
    next_cursor;
  }

let run ~search ~cursor ~limit config storage tenant =
  Sgs_user_session.with_session
    ~caps:(Sgs_user_session.Caps.manages_tenant_members (Uuidm.to_string (Sgs_tenant.id tenant)))
    ~f:(fun session ->
      let user = Sgs_user_session.Session.user session in
      let caps = Sgs_user_session.Session.capabilities session in
      Brtl_ep.run_json ~f:(fun ctx ->
          let open Abb.Future.Infix_monad in
          Pgsql_pool.with_conn storage ~f:(Sgs_tenant.enforce_user user tenant)
          >>= function
          | Ok () -> (
              page ~caps ~search ~cursor ~limit config storage user tenant
              >>| function
              | Ok response ->
                  Logs.info (fun m -> m "%s : TENANT_MEMBERS_LIST_SUCCESS" (Brtl_ctx.token ctx));
                  Brtl_ctx.set_response
                    (Brtl_rspnc.create
                       ~status:`OK
                       (Yojson.Safe.to_string (Response.to_yojson response)))
                    ctx
              | Error (#Sgs_mql_paged.query_err as err) ->
                  Sgs_mql_paged.respond_query_err ~src ~tag:log_tag ctx err
              | Error (#page_err as err) ->
                  Logs.err (fun m ->
                      m
                        "%s : TENANT_MEMBERS_LIST_PAGE_ERR : %a"
                        (Brtl_ctx.token ctx)
                        pp_page_err
                        err);
                  Sgs_eplib.respond_internal_error ctx)
          | Error (#Sgs_eplib.tenant_access_err as err) ->
              Abb.Future.return (Sgs_eplib.respond_tenant_access_err ctx err)))

module Tests = struct
  let page = page
end
