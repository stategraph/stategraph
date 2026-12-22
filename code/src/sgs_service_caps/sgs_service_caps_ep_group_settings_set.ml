let src = Logs.Src.create "ep_group_settings_set"

module Logs = (val Logs.src_log src : Logs.LOG)
module Common = Sgs_service_caps_group_rule_common

(* The value to store for a setting of the request: the requested one, unless the configuration sets
   the setting, when the request must carry the configured value and the stored one is kept. *)
let to_store ~to_count { Sgs_tenant.configured; stored } requested =
  match configured with
  | None -> Ok requested
  | Some duration when CCOption.equal CCInt.equal requested (Some (to_count duration)) -> Ok stored
  | Some _ -> Error `Configured

(* Store the tenant's groups lifetime and grace, except those the configuration sets, then answer
   the settings it leaves. *)
let run' ~user ~groups_ttl_minutes ~groups_grace_hours config storage tenant ctx =
  let open Abb.Future.Infix_monad in
  Pgsql_pool.with_conn storage ~f:(fun db ->
      let open Abbs_fc.Infix_result_monad in
      Sgs_tenant.group_settings
        ~ttls:(Sgs_config.groups_ttl config)
        ~graces:(Sgs_config.groups_grace config)
        tenant
        db
      >>= function
      | `Settings ({ Sgs_tenant.ttl_minutes; grace_hours } as settings) -> (
          match
            ( to_store ~to_count:Duration.to_min ttl_minutes groups_ttl_minutes,
              to_store ~to_count:Duration.to_hour grace_hours groups_grace_hours )
          with
          | Ok ttl_stored, Ok grace_stored -> (
              Sgs_tenant.set_group_settings
                ~ttl_minutes:ttl_stored
                ~grace_hours:grace_stored
                tenant
                db
              >>| function
              | `Set ->
                  `Set
                    {
                      Sgs_tenant.ttl_minutes = { ttl_minutes with Sgs_tenant.stored = ttl_stored };
                      grace_hours = { grace_hours with Sgs_tenant.stored = grace_stored };
                    }
              | `Not_found -> `Not_found)
          | Error `Configured, (Ok _ | Error `Configured) | Ok _, Error `Configured ->
              Abbs_fc.return_ok (`Configured settings))
      | `Not_found -> Abbs_fc.return_ok `Not_found)
  >>= function
  | Ok (`Set settings) ->
      let pp_setting = CCOption.map_or ~default:"default" CCInt.to_string in
      Logs.info (fun m ->
          m
            "%s : GROUP_SETTINGS_SET : tenant=%a groups_ttl_minutes=%s groups_grace_hours=%s by=%a"
            (Brtl_ctx.token ctx)
            Uuidm.pp
            (Sgs_tenant.id tenant)
            (pp_setting groups_ttl_minutes)
            (pp_setting groups_grace_hours)
            Uuidm.pp
            (Sgs_user.id user));
      let body =
        Yojson.Safe.to_string
        @@ Sgs_api_components_caps_group_settings_response.to_yojson
             (Common.group_settings_to_api config settings)
      in
      Abb.Future.return (Common.respond_json ~status:`OK body ctx)
  | Ok (`Configured { Sgs_tenant.ttl_minutes; grace_hours }) ->
      Logs.warn (fun m ->
          m
            "%s : GROUP_SETTINGS_CONFIGURED : tenant=%a"
            (Brtl_ctx.token ctx)
            Uuidm.pp
            (Sgs_tenant.id tenant));
      let keys =
        CCList.filter_map
          (fun (key, { Sgs_tenant.configured; stored = _ }) ->
            CCOption.map (fun _ -> key) configured)
          [
            ("STATEGRAPH_OAUTH_GROUPS_TENANTS_TTL_MINUTES", ttl_minutes);
            ("STATEGRAPH_OAUTH_GROUPS_TENANTS_GRACE_HOURS", grace_hours);
          ]
      in
      Abb.Future.return
        (Sgs_eplib.respond_error
           ~status:`Conflict
           ~id:"GROUP_SETTINGS_CONFIGURED"
           ~data:
             (Printf.sprintf
                "%s sets the group settings of this tenant: send the configured values"
                (CCString.concat " and " keys))
           ctx)
  | Ok `Not_found ->
      Logs.warn (fun m ->
          m "%s : TENANT_NOT_FOUND : tenant=%a" (Brtl_ctx.token ctx) Uuidm.pp (Sgs_tenant.id tenant));
      Abb.Future.return (Common.respond_json ~status:`Not_found "" ctx)
  | Error ((#Pgsql_pool.err | #Pgsql_io.err) as err) ->
      Abb.Future.return (Sgs_eplib.respond_db_err ~src ctx err)

(* The first request value outside its bounds, as a message. *)
let out_of_bounds ~groups_ttl_minutes ~groups_grace_hours =
  let check name unit { Sgs_config.min = low; max = high } = function
    | Some count when count < low || count > high ->
        Some
          (Printf.sprintf
             {|%s must be from %d to %d %s, or null for the installation default: got %d|}
             name
             low
             high
             unit
             count)
    | Some _ | None -> None
  in
  CCOption.or_lazy
    ~else_:(fun () ->
      check "groups_grace_hours" "hours" Sgs_config.groups_grace_hours_bounds groups_grace_hours)
    (check "groups_ttl_minutes" "minutes" Sgs_config.groups_ttl_minutes_bounds groups_ttl_minutes)

let run config storage tenant body =
  let { Sgs_api_components_caps_group_settings_request.groups_ttl_minutes; groups_grace_hours } =
    body
  in
  Sgs_user_session.with_user ~caps:(Common.manage_caps tenant) ~f:(fun user ->
      Brtl_ep.run_json ~f:(fun ctx ->
          match out_of_bounds ~groups_ttl_minutes ~groups_grace_hours with
          | Some msg ->
              Logs.warn (fun m -> m "%s : VALIDATION_FAILED : %s" (Brtl_ctx.token ctx) msg);
              Abb.Future.return (Common.bad_request "INVALID_REQUEST_BODY" msg ctx)
          | None -> run' ~user ~groups_ttl_minutes ~groups_grace_hours config storage tenant ctx))
