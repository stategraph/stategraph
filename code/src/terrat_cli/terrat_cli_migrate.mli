(** The [migrate] of the Terrateam server. It converts the layout of the database of DB_NAME (RFD
    3223, "T to G"), then runs the one list on it ({!Sgs_migrations.run_terrat}): the database then
    holds the Stategraph tables in [public], which the Terrateam server does not use, and the
    orchestration tables in [orchestration].

    {v
      the database holds                            migrate
      --------------------------------------------  --------------------------------------------
      the one list of R or of a later release       runs the migrations that it does not hold
      no orchestration table                        runs the one list
      the orchestration tables in public (T)        moves them to orchestration, then runs the
                                                    one list; refuses while another session is
                                                    connected to the database
      the orchestration tables in orchestration     runs the one list, which adopts the names of
        (Terrateam 3.2.51 to 3.2.55)                orchestration.migrations
      the schema premerge, orchestration tables     refuses
      in public and in orchestration, or the
      Stategraph tables and orchestration tables
      in public
    v}

    A refusal changes nothing. A start that stops can start again. It does not look for the copy of
    the merge of Stategraph Cloud, which only the servers of Stategraph Cloud make. *)

type err =
  [ Sgs_migrations.run_err
  | `Layout_refused of string
  ]
[@@deriving show]

val run : Terrat_config.t -> (unit, [> err ]) result Abb.Future.t
