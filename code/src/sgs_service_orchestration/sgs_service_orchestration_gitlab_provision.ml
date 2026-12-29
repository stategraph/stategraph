(* The outcome of provisioning a GitLab group installation: the once-returnable
   webhook secret, the installation state, and the tenant<->installation link. *)
type t = {
  group_id : int;
  name : string;
  webhook_secret : string;
  state : string;
  installation_core_id : Uuidm.t;
  claimed : bool;
}

module Sql = struct
  let select_owner_sql = Mql_sql.read [%blob "sql/select_gitlab_installation_owner.sql"]

  let select_owner () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* state *)
      Ret.text
      //
      (* core_id *)
      Ret.uuid
      //
      (* tenant_id *)
      Ret.option Ret.uuid
      /^ select_owner_sql
      /% Var.bigint "group_id")

  let insert_installation_sql = Mql_sql.read [%blob "sql/insert_gitlab_installation.sql"]

  let insert_installation () =
    Pgsql_io.Typed_sql.(
      sql
      /^ insert_installation_sql
      /% Var.bigint "group_id"
      /% Var.text "name"
      /% Var.text "access_token")

  let select_provisioned_sql = Mql_sql.read [%blob "sql/select_gitlab_installation_provisioned.sql"]

  let select_provisioned () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* webhook_secret *)
      Ret.text
      //
      (* state *)
      Ret.text
      //
      (* core_id *)
      Ret.uuid
      /^ select_provisioned_sql
      /% Var.bigint "group_id")

  let update_token_sql = Mql_sql.read [%blob "sql/update_gitlab_installation_token.sql"]

  let update_token () =
    Pgsql_io.Typed_sql.(sql /^ update_token_sql /% Var.text "access_token" /% Var.bigint "group_id")

  let update_secret_sql = Mql_sql.read [%blob "sql/update_gitlab_installation_secret.sql"]

  let update_secret () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* webhook_secret *)
      Ret.text
      /^ update_secret_sql
      /% Var.bigint "group_id")

  let update_restored_sql = Mql_sql.read [%blob "sql/update_gitlab_installation_restored.sql"]

  let update_restored () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* name *)
      Ret.text
      //
      (* state *)
      Ret.text
      /^ update_restored_sql
      /% Var.bigint "group_id")
end

type provision_err =
  [ Pgsql_io.err
  | `Already_provisioned_err
  | `Linked_elsewhere_err
  | `Uninstalled_err
  | `Tenant_not_found_err
  | `Installation_in_use_err
  | `Provisioned_row_missing_err
  ]

let insert ~tenant_id ~group_id ~name ~access_token db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.execute
    db
    (Sql.insert_installation ())
    (Int64.of_int group_id)
    name
    access_token
  >>= fun () ->
  Pgsql_io.Prepared_stmt.fetch
    db
    (Sql.select_provisioned ())
    ~f:(fun webhook_secret state core_id -> (webhook_secret, state, core_id))
    (Int64.of_int group_id)
  >>= function
  | [] ->
      (* The row (and its trigger-written map row) was just inserted in this
         remote transaction, so this shouldn' happen. *)
      Abbs_fc.return_err `Provisioned_row_missing_err
  | (webhook_secret, state, core_id) :: _ -> (
      Sgs_service_orchestration_tenant_vcs_installations.upsert
        ~tenant_id
        ~provider:"gitlab"
        ~installation_core_id:core_id
        db
      >>= function
      (* Roll the whole provision back if the tenant vanished between the
         capability check and here — never leave an orphaned installation. *)
      | `Linked _ ->
          Abbs_fc.return_ok
            {
              group_id;
              name;
              webhook_secret;
              state;
              installation_core_id = core_id;
              claimed = false;
            }
      | `Tenant_not_found -> Abbs_fc.return_err `Tenant_not_found_err
      | `In_use -> Abbs_fc.return_err `Installation_in_use_err)

(* An installation that no tenant holds is linked to this one, takes the new
   access token, gets a new webhook secret, and leaves the uninstalled state. *)
let claim ~tenant_id ~group_id ~installation_core_id ~access_token db =
  let open Abbs_fc.Infix_result_monad in
  Sgs_service_orchestration_tenant_vcs_installations.link_if_unlinked
    ~tenant_id
    ~provider:"gitlab"
    ~installation_core_id
    db
  >>= function
  | `Linked_elsewhere -> Abbs_fc.return_err `Linked_elsewhere_err
  | `Linked _ | `Already_linked_here _ -> (
      Pgsql_io.Prepared_stmt.execute db (Sql.update_token ()) access_token (Int64.of_int group_id)
      >>= fun () ->
      Pgsql_io.Prepared_stmt.fetch db (Sql.update_secret ()) ~f:CCFun.id (Int64.of_int group_id)
      >>= function
      | [] -> Abbs_fc.return_err `Provisioned_row_missing_err
      | webhook_secret :: _ -> (
          Pgsql_io.Prepared_stmt.fetch
            db
            (Sql.update_restored ())
            ~f:(fun name state -> (name, state))
            (Int64.of_int group_id)
          >>= function
          | [] -> Abbs_fc.return_err `Provisioned_row_missing_err
          | (name, state) :: _ ->
              Abbs_fc.return_ok
                { group_id; name; webhook_secret; state; installation_core_id; claimed = true }))

let provision ~tenant_id ~name ~proof db =
  let open Abb.Future.Infix_monad in
  let group_id = Sgs_service_orchestration_gitlab_group_access.group_id proof in
  let access_token = Sgs_service_orchestration_gitlab_group_access.access_token proof in
  Pgsql_io.tx db ~f:(fun () ->
      let open Abbs_fc.Infix_result_monad in
      Pgsql_io.Prepared_stmt.fetch
        db
        (Sql.select_owner ())
        ~f:(fun state core_id owner -> (state, core_id, owner))
        (Int64.of_int group_id)
      >>= function
      | [] -> insert ~tenant_id ~group_id ~name ~access_token db
      | (state, _, Some owner) :: _ when Uuidm.equal owner tenant_id ->
          if CCString.equal state "uninstalled" then Abbs_fc.return_err `Uninstalled_err
          else Abbs_fc.return_err `Already_provisioned_err
      | (_, _, Some _) :: _ -> Abbs_fc.return_err `Linked_elsewhere_err
      | (_, installation_core_id, None) :: _ ->
          claim ~tenant_id ~group_id ~installation_core_id ~access_token db)
  >>| function
  | Ok t -> Ok t
  | Error
      (( `Already_provisioned_err
       | `Linked_elsewhere_err
       | `Uninstalled_err
       | `Tenant_not_found_err
       | `Installation_in_use_err
       | `Provisioned_row_missing_err ) as err) -> Error err
  | Error (`Unique_violation_err _) -> Error `Already_provisioned_err
  | Error (#Pgsql_io.err as err) -> Error err

let claimed t = t.claimed

let to_api t =
  {
    Sgs_api_components.Gitlab_provision_response.group_id = t.group_id;
    name = t.name;
    webhook_secret = t.webhook_secret;
    state = t.state;
    installation_core_id = Uuidm.to_string t.installation_core_id;
  }
