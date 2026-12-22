let src = Logs.Src.create "group_renewal"

module Logs = (val Logs.src_log src : Logs.LOG)
module Secret = Oauth2_htp.Secret

type renewal =
  [ `Renewable
  | `Not_renewable
  ]

(* A read that failed is not attempted again before this, the minimum groups lifetime. *)
let backoff = Duration.of_min Sgs_config.groups_ttl_minutes_bounds.Sgs_config.min

module Sql = struct
  let upsert_oauth2_credential_sql = Mql_sql.read [%blob "./sql/upsert_oauth2_credential.sql"]

  let upsert_oauth2_credential () =
    Pgsql_io.Typed_sql.(
      sql
      /^ upsert_oauth2_credential_sql
      /% Var.uuid "user_id"
      /% Var.text "auth_config_hash"
      /% Var.(ud (text "credential") Secret.to_stored))

  let delete_oauth2_credential_sql = Mql_sql.read [%blob "./sql/delete_oauth2_credential.sql"]

  let delete_oauth2_credential () =
    Pgsql_io.Typed_sql.(sql /^ delete_oauth2_credential_sql /% Var.uuid "user_id")

  let try_lock_group_renewal_sql = Mql_sql.read [%blob "./sql/try_lock_group_renewal.sql"]

  let try_lock_group_renewal () =
    Pgsql_io.Typed_sql.(sql // Ret.boolean /^ try_lock_group_renewal_sql /% Var.uuid "user_id")

  let select_group_renewal_due_sql = Mql_sql.read [%blob "./sql/select_group_renewal_due.sql"]

  let select_group_renewal_due () =
    Pgsql_io.Typed_sql.(
      sql
      //
      (* external_id *)
      Ret.text
      //
      (* auth_origin *)
      Ret.text
      //
      (* credential *)
      Ret.text
      //
      (* auth_config_hash *)
      Ret.text
      //
      (* groups_valid_until *)
      Ret.text
      //
      (* start of the read *)
      Ret.double
      /^ select_group_renewal_due_sql
      /% Var.uuid "user_id")

  let select_groups_renewal_pending_sql =
    Mql_sql.read [%blob "./sql/select_groups_renewal_pending.sql"]

  let select_groups_renewal_pending () =
    Pgsql_io.Typed_sql.(
      sql // Ret.boolean /^ select_groups_renewal_pending_sql /% Var.uuid "user_id")

  let set_group_renewal_backoff_sql = Mql_sql.read [%blob "./sql/set_group_renewal_backoff.sql"]

  let set_group_renewal_backoff () =
    Pgsql_io.Typed_sql.(
      sql /^ set_group_renewal_backoff_sql /% Var.double "backoff_seconds" /% Var.uuid "user_id")

  let end_group_grace_sql = Mql_sql.read [%blob "./sql/end_group_grace.sql"]
  let end_group_grace () = Pgsql_io.Typed_sql.(sql /^ end_group_grace_sql /% Var.uuid "user_id")
  let lock_group_renewal_user_sql = Mql_sql.read [%blob "./sql/lock_group_renewal_user.sql"]

  let lock_group_renewal_user () =
    Pgsql_io.Typed_sql.(
      sql // Ret.uuid /^ lock_group_renewal_user_sql /% Var.uuid "user_id" /% Var.timestamptz "seen")
end

let store_credential ~config_hash ~user_id authenticator session db =
  let open Abbs_fc.Infix_result_monad in
  match Oauth2_htp.renewal_credential authenticator session with
  | Some credential ->
      Pgsql_io.Prepared_stmt.execute
        db
        (Sql.upsert_oauth2_credential ())
        user_id
        config_hash
        (Oauth2_htp.seal ~user_id authenticator credential)
      >>| fun () -> `Renewable
  | None ->
      Pgsql_io.Prepared_stmt.execute db (Sql.delete_oauth2_credential ()) user_id
      >>| fun () -> `Not_renewable

let durations ~ttls ~graces ~groups rules db =
  Sgs_tenant.group_durations
    ~ttls
    ~graces
    ~tenant_ids:(Sgs_caps_rules.matching_tenants rules ~groups)
    db

let deadlines ~start { Sgs_tenant.ttl; grace } =
  let renew_at = start +. Duration.to_f ttl in
  let valid_until = renew_at +. Duration.to_f grace in
  { Sgs_user.renew_at; valid_until }

type renew =
  user_id:Uuidm.t ->
  external_id:string ->
  sealed:Secret.sealed Secret.t ->
  (Secret.sealed Oauth2_htp.Renewed.t, Oauth2_htp.err) result Abb.Future.t

module Renewer = struct
  type t = {
    auth_origin : string;
    config_hash : string;
    groups_ttl : Sgs_config.Tenant_durations.t;
    groups_grace : Sgs_config.Tenant_durations.t;
    renew : renew;
  }

  let renew ~user_id ~external_id ~sealed authenticator =
    let open Abb.Future.Infix_monad in
    match Oauth2_htp.unseal ~user_id authenticator sealed with
    | Some credential -> (
        Oauth2_htp.renew_groups
          ~now:(Ptime_clock.now ())
          ~user:(Oauth2_htp.Subject.of_string external_id)
          ~credential
          authenticator
        >>| function
        | Ok (Oauth2_htp.Renewed.Groups { groups; credential }) ->
            Ok
              (Oauth2_htp.Renewed.Groups
                 {
                   groups;
                   credential = CCOption.map (Oauth2_htp.seal ~user_id authenticator) credential;
                 })
        | Ok Oauth2_htp.Renewed.Refused -> Ok Oauth2_htp.Renewed.Refused
        | Error (#Oauth2_htp.err as err) -> Error err)
    | None ->
        Logs.warn (fun m ->
            m
              "GROUP_RENEWAL : user=%a : UNSEAL_FAILED : the cookie secret changed since the \
               sign-in"
              Uuidm.pp
              user_id);
        Abbs_fc.return_ok Oauth2_htp.Renewed.Refused

  let of_oauth2 config oauth2_config provider =
    let authenticator = Sgs_service_oauth2.Provider.authenticator provider in
    {
      auth_origin = Sgs_service_oauth2.Provider.provider_name provider;
      config_hash = oauth2_config.Sgs_config.oauth2_config_hash;
      groups_ttl = Sgs_config.groups_ttl config;
      groups_grace = Sgs_config.groups_grace config;
      renew = renew authenticator;
    }
end

type outcome =
  [ `Renewed
  | `Refused
  | `Failed of Oauth2_htp.err * string
  | `Skipped
  | `Stale
  | `Not_due
  | `Busy
  ]
[@@deriving show]

type attempt_err =
  [ Pgsql_pool.err
  | Pgsql_io.err
  | Sgs_user.enrich_err
  ]
[@@deriving show]

module Due = struct
  type t = {
    external_id : string;
    auth_origin : string;
    sealed : Secret.sealed Secret.t;
    config_hash : string;
    seen : string;
    started : float;
  }
end

(* Write what the read answered, unless a sign-in changed the user since [seen]. *)
let write ~renewer ~user_id ~seen ~started renewed db =
  let open Abbs_fc.Infix_result_monad in
  Pgsql_io.Prepared_stmt.fetch db (Sql.lock_group_renewal_user ()) ~f:CCFun.id user_id seen
  >>= function
  | [] -> Abbs_fc.return_ok `Skipped
  | _ :: _ -> (
      match renewed with
      | Oauth2_htp.Renewed.Groups { groups; credential } ->
          Sgs_caps_rules.list_alive db
          >>= fun rules ->
          durations
            ~ttls:renewer.Renewer.groups_ttl
            ~graces:renewer.Renewer.groups_grace
            rules
            ~groups
            db
          >>= fun durations ->
          (* The provider answered: [groups_valid_until] moves to the start of this read + lifetime + grace.
             A failed read leaves it as it is: the grace has been running since [groups_renew_at],
             and the grants lapse at [groups_valid_until] unless a later read answers. *)
          Sgs_user.recompute_login_capabilities
            ~group_caps:(Sgs_caps_rules.eval rules ~groups)
            ~groups_deadlines:(Some (deadlines ~start:started durations))
            db
            user_id
          >>= fun _ ->
          (match credential with
            | Some credential ->
                Pgsql_io.Prepared_stmt.execute
                  db
                  (Sql.upsert_oauth2_credential ())
                  user_id
                  renewer.Renewer.config_hash
                  credential
            | None -> Abbs_fc.return_ok ())
          >>| fun () -> `Renewed
      | Oauth2_htp.Renewed.Refused ->
          (* The provider refused: no grace. The group grants go away, [groups_valid_until]
             becomes null, and the credential is deleted, so they come back only at a sign-in. *)
          Sgs_user.recompute_login_capabilities
            ~group_caps:Sg_caps.empty
            ~groups_deadlines:None
            db
            user_id
          >>= fun _ ->
          Pgsql_io.Prepared_stmt.execute db (Sql.delete_oauth2_credential ()) user_id
          >>| fun () -> `Refused)

let read ~renewer ~user_id due db =
  let open Abbs_fc.Infix_result_monad in
  let { Due.external_id; auth_origin; sealed; config_hash; seen; started } = due in
  let good_origin = CCString.equal auth_origin renewer.Renewer.auth_origin in
  let good_hash = CCString.equal config_hash renewer.Renewer.config_hash in
  if good_origin && good_hash then
    Abb.Future.map (fun r -> Ok r) (renewer.Renewer.renew ~user_id ~external_id ~sealed)
    >>= function
    | Ok renewed -> write ~renewer ~user_id ~seen ~started renewed db
    | Error err ->
        Pgsql_io.Prepared_stmt.execute
          db
          (Sql.set_group_renewal_backoff ())
          (Duration.to_f backoff)
          user_id
        >>| fun () -> `Failed (err, seen)
  else
    (* A credential of another OAuth configuration cannot read the groups: the group grants lapse
       without their grace. *)
    Pgsql_io.Prepared_stmt.execute db (Sql.delete_oauth2_credential ()) user_id
    >>= fun () ->
    Pgsql_io.Prepared_stmt.execute db (Sql.end_group_grace ()) user_id >>| fun () -> `Stale

let attempt ~renewer storage user_id =
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Pgsql_io.tx db ~f:(fun () ->
          let open Abbs_fc.Infix_result_monad in
          Pgsql_io.Prepared_stmt.fetch db (Sql.try_lock_group_renewal ()) ~f:CCFun.id user_id
          >>= function
          | true :: _ -> (
              Pgsql_io.Prepared_stmt.fetch
                db
                (Sql.select_group_renewal_due ())
                ~f:(fun external_id auth_origin sealed config_hash seen started ->
                  {
                    Due.external_id;
                    auth_origin;
                    sealed = Secret.of_stored sealed;
                    config_hash;
                    seen;
                    started;
                  })
                user_id
              >>= function
              | due :: _ -> read ~renewer ~user_id due db
              | [] -> Abbs_fc.return_ok `Not_due)
          | false :: _ | [] -> Abbs_fc.return_ok `Busy))

let log_attempt user_id = function
  | Ok ((`Renewed | `Refused | `Skipped | `Stale) as outcome) ->
      Logs.info (fun m -> m "GROUP_RENEWAL : user=%a : %a" Uuidm.pp user_id pp_outcome outcome)
  | Ok (`Failed (err, valid_until)) ->
      Logs.warn (fun m ->
          m
            "GROUP_RENEWAL : user=%a : FAILED : the group grants lapse at %s : %a"
            Uuidm.pp
            user_id
            valid_until
            Oauth2_htp.pp_err
            err)
  | Ok ((`Not_due | `Busy) as outcome) ->
      Logs.debug (fun m -> m "GROUP_RENEWAL : user=%a : %a" Uuidm.pp user_id pp_outcome outcome)
  | Error err ->
      Logs.err (fun m ->
          m "GROUP_RENEWAL : user=%a : DB_ERR : %a" Uuidm.pp user_id pp_attempt_err err)

let attempt ~renewer storage user_id =
  let open Abb.Future.Infix_monad in
  attempt ~renewer storage user_id
  >>| fun result ->
  log_attempt user_id result;
  result

let pending storage user_id =
  let open Abb.Future.Infix_monad in
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Pgsql_io.Prepared_stmt.fetch db (Sql.select_groups_renewal_pending ()) ~f:CCFun.id user_id)
  >>| function
  | Ok (true :: _) -> true
  | Ok (false :: _ | []) | Error _ -> false

let renew_on_use ?(wait = Duration.of_sec 10) ~renewer storage user_id =
  let open Abb.Future.Infix_monad in
  let busy_poll_interval = 0.25 in
  Abb.Future.fork (attempt ~renewer storage user_id)
  >>= fun attempted ->
  Abb.Sys.time ()
  >>= fun start ->
  (* If another request holds the read (other requests of a burt in the UI?), wait for it by polling; then the outcome reaches this request through the user row. *)
  let rec poll () =
    Abb.Sys.sleep busy_poll_interval
    >>= fun () ->
    pending storage user_id
    >>= fun pending ->
    Abb.Sys.time ()
    >>= fun now ->
    match pending && now -. start < Duration.to_f wait with
    | true -> poll ()
    | false -> Abb.Future.return ()
  in
  (* The first of the attempt's outcome and the end of [wait]. Nothing aborts the attempt: when
     [wait] ends first, it runs on and stores what it reads. *)
  let first = Abb.Future.Promise.create () in
  Abbs_fc.background (attempted >>= fun result -> Abb.Future.Promise.set first (`Attempted result))
  >>= fun () ->
  Abbs_fc.background
    (Abb.Sys.sleep (Duration.to_f wait) >>= fun () -> Abb.Future.Promise.set first `Waited)
  >>= fun () ->
  Abb.Future.Promise.future first
  >>= function
  | `Attempted (Ok `Busy) -> poll ()
  | `Attempted (Ok (`Renewed | `Refused | `Skipped | `Stale | `Failed _ | `Not_due) | Error _)
  | `Waited -> Abb.Future.return ()
