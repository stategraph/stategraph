type err =
  [ Sgs_migrations.run_err
  | `Layout_refused of string
  ]
[@@deriving show]

(* The guard of the move counts the sessions whose [application_name] is another one. *)
let application_name = "terrat-migrate"
let refuse msg = Abbs_fc.return_err (`Layout_refused msg)

let stategraph_server what =
  refuse
    (Printf.sprintf
       "The database of DB_NAME holds %s. Only the Stategraph server image converts it: start it \
        on this database. This start changed nothing."
       what)

(* A database without the Stategraph tables, or with the tables of a [migrate] that stopped, needs
   no conversion: the one list runs on it.  The refused layouts are those of a Stategraph server. *)
let convert db =
  let open Abbs_fc.Infix_result_monad in
  Sgs_migrations.past_frozen db
  >>= function
  | true -> Abbs_fc.return_ok ()
  | false -> (
      Sgs_migrations_layout.retired db
      >>= fun retired ->
      Sgs_migrations_layout.probe db
      >>= fun probe ->
      match (retired, probe) with
      | true, _ ->
          refuse
            "The database of DB_NAME holds the schema premerge: it is the old orchestration \
             database of a Stategraph server, which copied its tables into its own database. Set \
             DB_NAME to the database of the Stategraph server. This start changed nothing."
      | false, (true, `Public) ->
          stategraph_server "the Stategraph tables and orchestration tables in the schema public"
      | false, (_, `Several) ->
          stategraph_server "orchestration tables in the schemas public and orchestration"
      | false, (false, `Public) -> Sgs_migrations_layout.move ~guard:application_name db
      | false, (_, (`None | `Orchestration)) -> Abbs_fc.return_ok ())

let layout_err = function
  | `Layout_refused _ as err -> err
  | (#Pgsql_io.err | #Pgsql_pool.err) as err -> `Migration_err err

let run config =
  let open Abb.Future.Infix_monad in
  Terrat_storage.create_public ~application_name config
  >>= fun storage ->
  Abbs_fc.with_finally
    (fun () ->
      let open Abbs_fc.Infix_result_monad in
      Abbs_fc.Result.map_err ~f:layout_err (Pgsql_pool.with_conn storage ~f:convert)
      >>= fun () -> Sgs_migrations.run_terrat config storage)
    ~finally:(fun () -> Pgsql_pool.destroy storage)
