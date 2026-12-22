let src = Logs.Src.create "ep_group_settings_get"

module Logs = (val Logs.src_log src : Logs.LOG)
module Common = Sgs_service_caps_group_rule_common

let run config storage tenant =
  Sgs_user_session.with_user ~caps:(Common.manage_caps tenant) ~f:(fun _user ->
      Brtl_ep.run_json ~f:(fun ctx ->
          let open Abb.Future.Infix_monad in
          Pgsql_pool.with_conn storage ~f:(fun db ->
              Sgs_tenant.group_settings
                ~ttls:(Sgs_config.groups_ttl config)
                ~graces:(Sgs_config.groups_grace config)
                tenant
                db)
          >>= function
          | Ok (`Settings settings) ->
              Logs.info (fun m ->
                  m
                    "%s : GROUP_SETTINGS_READ : tenant=%a"
                    (Brtl_ctx.token ctx)
                    Uuidm.pp
                    (Sgs_tenant.id tenant));
              let body =
                Yojson.Safe.to_string
                @@ Sgs_api_components_caps_group_settings_response.to_yojson
                     (Common.group_settings_to_api config settings)
              in
              Abb.Future.return (Common.respond_json ~status:`OK body ctx)
          | Ok `Not_found ->
              Logs.warn (fun m ->
                  m
                    "%s : TENANT_NOT_FOUND : tenant=%a"
                    (Brtl_ctx.token ctx)
                    Uuidm.pp
                    (Sgs_tenant.id tenant));
              Abb.Future.return (Common.respond_json ~status:`Not_found "" ctx)
          | Error ((#Pgsql_pool.err | #Pgsql_io.err) as err) ->
              Abb.Future.return (Sgs_eplib.respond_db_err ~src ctx err)))
