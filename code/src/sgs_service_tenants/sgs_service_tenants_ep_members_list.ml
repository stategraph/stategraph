module Common = Sgs_service_tenants_members_common
module Response = Sgs_api_components_tenant_members_response

(* Bounded so a caller cannot ask for the whole table in one page. *)
let max_page_size = 100

(* The pair select_tenant_users.sql orders and pages by: the membership's join time and the member's
   id.  See {!Sgs_eplib.Cursor}. *)
let encode_cursor tenant_member =
  Sgs_eplib.Cursor.encode
    ~timestamp:tenant_member.Sgs_tenant.Member.joined_at
    ~id:tenant_member.Sgs_tenant.Member.id

let page tenant ~search ~cursor ~limit db =
  let open Abbs_fc.Infix_result_monad in
  let limit = CCInt.max 1 (CCInt.min max_page_size limit) in
  let cursor = CCOption.flat_map Sgs_eplib.Cursor.decode cursor in
  (* One row more than [limit] is fetched: when this row comes back, it means that another page
     follows. *)
  Sgs_tenant.list_users ?search ?cursor ~limit:(limit + 1) tenant db
  >>| fun (rows, total_count) ->
  let members = CCList.take limit rows in
  let has_more = CCList.length rows > limit in
  let next_cursor =
    if has_more then CCOption.map encode_cursor (CCList.last_opt members) else None
  in
  {
    Response.members = CCList.map Common.member_to_api members;
    total_count;
    limit;
    has_more;
    next_cursor;
  }

let run _config storage tenant ~search ~cursor ~limit =
  Sgs_user_session.with_user
    ~caps:(Sgs_user_session.Caps.manages_tenant_members (Uuidm.to_string (Sgs_tenant.id tenant)))
    ~f:(fun user ->
      Brtl_ep.run_json ~f:(fun ctx ->
          let open Abb.Future.Infix_monad in
          Pgsql_pool.with_conn storage ~f:(fun db ->
              let open Abbs_fc.Infix_result_monad in
              Sgs_tenant.enforce_user user tenant db
              >>= fun () -> page tenant ~search ~cursor ~limit db)
          >>| function
          | Ok response ->
              Brtl_ctx.set_response
                (Brtl_rspnc.create
                   ~status:`OK
                   (Yojson.Safe.to_string (Response.to_yojson response)))
                ctx
          | Error (#Sgs_eplib.tenant_access_err as err) ->
              Sgs_eplib.respond_tenant_access_err ctx err))

module Tests = struct
  let page = page
end
