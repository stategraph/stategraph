let src = Logs.Src.create "sgs_tenant_retention"

module Logs = (val Logs.src_log src : Logs.LOG)

type settings = {
  mode : [ `Off | `Schedule | `Delete ];
  days : int;
  notice_days : int;
}

let settings_of_config config =
  {
    mode = Sgs_config.tenant_retention_mode config;
    days = Sgs_config.tenant_retention_days config;
    notice_days = Sgs_config.tenant_retention_notice_days config;
  }

type counts = {
  scheduled : int;
  unscheduled : int;
  deleted : (Uuidm.t * Yojson.Safe.t) list;
  blocked : int;
  failed : int;
}

let kind = "tenant_retention"
let advisory_lock_key = 3921l
let max_deletions_per_run = 10

module Sql = struct
  let try_advisory_lock_sql = Mql_sql.read [%blob "./sql/try_advisory_lock.sql"]

  let try_advisory_lock () =
    Pgsql_io.Typed_sql.(sql // Ret.boolean /^ try_advisory_lock_sql /% Var.integer "key")

  let schedule_sql = Mql_sql.read [%blob "./sql/schedule.sql"]

  let schedule () =
    Pgsql_io.Typed_sql.(
      sql // Ret.uuid /^ schedule_sql /% Var.integer "days" /% Var.integer "notice_days")

  let unschedule_sql = Mql_sql.read [%blob "./sql/unschedule.sql"]
  let unschedule () = Pgsql_io.Typed_sql.(sql // Ret.uuid /^ unschedule_sql)
  let select_due_sql = Mql_sql.read [%blob "./sql/select_due.sql"]
  let select_due () = Pgsql_io.Typed_sql.(sql // Ret.uuid /^ select_due_sql)
  let select_batch_sql = Mql_sql.read [%blob "./sql/select_batch.sql"]

  let select_batch () =
    Pgsql_io.Typed_sql.(sql // Ret.uuid /^ select_batch_sql /% Var.uuid "tenant_id")

  let lock_due_sql = Mql_sql.read [%blob "./sql/lock_due.sql"]

  let lock_due () =
    Pgsql_io.Typed_sql.(sql // Ret.uuid /^ lock_due_sql /% Var.(array (uuid "tenant_ids")))

  let select_members_sql = Mql_sql.read [%blob "./sql/select_members.sql"]

  let select_members () =
    Pgsql_io.Typed_sql.(sql // Ret.uuid /^ select_members_sql /% Var.(array (uuid "tenant_ids")))

  let delete_tenant_sql = Mql_sql.read [%blob "./sql/delete_tenant.sql"]

  let delete_tenant () =
    Pgsql_io.Typed_sql.(sql // Ret.jsonb /^ delete_tenant_sql /% Var.(array (uuid "tenant_ids")))

  let cleanup_users_sql = Mql_sql.read [%blob "./sql/cleanup_users.sql"]

  let cleanup_users () =
    Pgsql_io.Typed_sql.(sql // Ret.jsonb /^ cleanup_users_sql /% Var.(array (uuid "user_ids")))

  let record_deletion_sql = Mql_sql.read [%blob "./sql/record_deletion.sql"]

  let record_deletion () =
    Pgsql_io.Typed_sql.(
      sql /^ record_deletion_sql /% Var.(array (uuid "tenant_ids")) /% Var.json "deleted_rows")
end

let show_ids ids = CCString.concat "," (CCList.map Uuidm.to_string ids)

let log_err what = function
  | #Pgsql_pool.err as err -> Logs.err (fun m -> m "%s : %s" what (Pgsql_pool.show_err err))
  | #Pgsql_io.err as err -> Logs.err (fun m -> m "%s : %a" what Pgsql_io.pp_err err)

let update_schedule storage settings =
  let open Abb.Future.Infix_monad in
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Pgsql_io.tx db ~f:(fun () ->
          let open Abbs_fc.Infix_result_monad in
          Pgsql_io.Prepared_stmt.fetch db (Sql.try_advisory_lock ()) ~f:CCFun.id advisory_lock_key
          >>= function
          | [ true ] ->
              Pgsql_io.Prepared_stmt.fetch
                db
                (Sql.schedule ())
                ~f:CCFun.id
                (Int32.of_int settings.days)
                (Int32.of_int settings.notice_days)
              >>= fun scheduled ->
              Pgsql_io.Prepared_stmt.fetch db (Sql.unschedule ()) ~f:CCFun.id
              >>| fun unscheduled -> Some (CCList.length scheduled, CCList.length unscheduled)
          | _ ->
              Logs.info (fun m -> m "TENANT_RETENTION : skipped, another runner holds the lock");
              Abbs_fc.return_ok None))
  >>= function
  | Ok r -> Abb.Future.return r
  | Error err ->
      log_err "TENANT_RETENTION : SCHEDULE" err;
      Abbs_fc.none

(* The deleted rows of each table, with the counts of the members that left with the tenants, and
   the tenants of the batch when it holds more than one. *)
let merge_rows batch tenant_rows user_rows =
  let batch_rows =
    match batch with
    | [] | [ _ ] -> []
    | _ :: _ :: _ ->
        [ ("batch", `List (CCList.map (fun id -> `String (Uuidm.to_string id)) batch)) ]
  in
  match (tenant_rows, user_rows) with
  | `Assoc a, `Assoc b -> `Assoc (a @ b @ batch_rows)
  | rows, _ -> rows

(* [`Not_due]: [tenant_id] is no longer due, or an earlier batch of the run deleted it.
   [`Blocked]: the tenants of the batch of [tenant_id] that are not due. *)
let delete_batch storage tenant_id =
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Pgsql_io.tx db ~f:(fun () ->
          let open Abbs_fc.Infix_result_monad in
          Pgsql_io.Prepared_stmt.fetch db (Sql.select_batch ()) ~f:CCFun.id tenant_id
          >>= fun batch ->
          Pgsql_io.Prepared_stmt.fetch db (Sql.lock_due ()) ~f:CCFun.id batch
          >>= fun due ->
          match CCList.filter (fun id -> not (Sln_list.Uuidm.mem id due)) batch with
          | _ when not (Sln_list.Uuidm.mem tenant_id due) -> Abbs_fc.return_ok `Not_due
          | _ :: _ as not_due -> Abbs_fc.return_ok (`Blocked not_due)
          | [] -> (
              Pgsql_io.Prepared_stmt.fetch db (Sql.select_members ()) ~f:CCFun.id batch
              >>= fun members ->
              Pgsql_io.Prepared_stmt.fetch db (Sql.delete_tenant ()) ~f:CCFun.id batch
              >>= function
              | [] -> Abbs_fc.return_ok `Not_due
              | tenant_rows :: _ -> (
                  Pgsql_io.Prepared_stmt.fetch db (Sql.cleanup_users ()) ~f:CCFun.id members
                  >>= function
                  | [] -> Abbs_fc.return_ok `Not_due
                  | user_rows :: _ ->
                      let deleted_rows = merge_rows batch tenant_rows user_rows in
                      Pgsql_io.Prepared_stmt.execute db (Sql.record_deletion ()) batch deleted_rows
                      >>| fun () -> `Deleted (batch, deleted_rows)))))

let delete_due storage =
  let open Abb.Future.Infix_monad in
  Pgsql_pool.with_conn storage ~f:(fun db ->
      Pgsql_io.Prepared_stmt.fetch db (Sql.select_due ()) ~f:CCFun.id)
  >>= function
  | Error err ->
      log_err "TENANT_RETENTION : SELECT_DUE" err;
      Abb.Future.return ([], 0, 1)
  | Ok ids ->
      (* [left]: the tenants that the run can still delete.  A failed deletion counts as one, and a
         blocked tenant as none. *)
      let rec loop ~left deleted blocked failed = function
        | [] -> Abb.Future.return (CCList.rev deleted, blocked, failed)
        | _ :: _ when left <= 0 -> Abb.Future.return (CCList.rev deleted, blocked, failed)
        | tenant_id :: rest -> (
            delete_batch storage tenant_id
            >>= function
            | Ok (`Deleted (batch, deleted_rows)) ->
                Logs.info (fun m ->
                    m
                      "TENANT_RETENTION : DELETED : tenants=%s : rows=%s"
                      (show_ids batch)
                      (Yojson.Safe.to_string deleted_rows));
                loop
                  ~left:(left - CCList.length batch)
                  (CCList.rev_append (CCList.map (fun id -> (id, deleted_rows)) batch) deleted)
                  blocked
                  failed
                  rest
            | Ok `Not_due -> loop ~left deleted blocked failed rest
            | Ok (`Blocked by) ->
                Logs.warn (fun m ->
                    m
                      "TENANT_RETENTION : BLOCKED : tenant=%a : by=%s"
                      Uuidm.pp
                      tenant_id
                      (show_ids by));
                loop ~left deleted (blocked + 1) failed rest
            | Error err ->
                log_err
                  (Format.asprintf "TENANT_RETENTION : DELETE : tenant=%a" Uuidm.pp tenant_id)
                  err;
                loop ~left:(left - 1) deleted blocked (failed + 1) rest)
      in
      loop ~left:max_deletions_per_run [] 0 0 ids

let show_mode = function
  | `Off -> "off"
  | `Schedule -> "schedule"
  | `Delete -> "delete"

let run_counts settings storage =
  let open Abb.Future.Infix_monad in
  match settings.mode with
  | `Off -> Abbs_fc.none
  | (`Schedule | `Delete) as mode -> (
      update_schedule storage settings
      >>= function
      | None -> Abbs_fc.none
      | Some (scheduled, unscheduled) ->
          (match mode with
            | `Delete -> delete_due storage
            | `Schedule -> Abb.Future.return ([], 0, 0))
          >>| fun (deleted, blocked, failed) ->
          Logs.info (fun m ->
              m
                "TENANT_RETENTION : mode=%s : scheduled=%d : unscheduled=%d : deleted=%d : \
                 blocked=%d : failed=%d"
                (show_mode mode)
                scheduled
                unscheduled
                (CCList.length deleted)
                blocked
                failed);
          Some { scheduled; unscheduled; deleted; blocked; failed })

let run config storage _db _data =
  let open Abb.Future.Infix_monad in
  run_counts (settings_of_config config) storage >>| fun _ -> ()
