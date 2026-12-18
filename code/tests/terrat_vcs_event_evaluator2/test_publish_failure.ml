(* The publish-failure rule ([Terrat_vcs_event_evaluator2.Publish_failure]).  A publish the provider
   refuses is a named failure and not a silence, so the handler above can tell the user that the
   comment, not the evaluation, is what failed.  The handlers that announce an error are nested:
   once the user is told, the error continues up as a silence.  The rule is pure, so these cases
   need no provider. *)

module Pf = Terrat_vcs_event_evaluator2.Publish_failure

let test_completed_publish_is_not_a_failure =
  Oth.test ~name:"a publish that completed is a success" (fun _ ->
      (* The annotation closes the error row, so the match is exhaustive. *)
      match (Pf.answer (Ok ()) : (unit, [ `Publish_failure ]) result) with
      | Ok () -> ()
      | Error `Publish_failure -> Oth.Assert.false_ "a completed publish is not a failure")

let test_failed_publish_is_named =
  Oth.test ~name:"a publish that failed is named and is not a silence" (fun _ ->
      match (Pf.answer (Error `Error) : (unit, [ `Publish_failure | `Silent_failure ]) result) with
      | Ok () -> Oth.Assert.false_ "a failed publish is not a success"
      | Error `Publish_failure -> ()
      | Error `Silent_failure -> Oth.Assert.false_ "a failed publish is not a silence")

let test_operation_names_the_publish =
  Oth.test ~name:"the failure is reported under the name of the publish" (fun _ ->
      Oth.Assert.Eq.string ~expected:"PUBLISH_COMMENT" ~actual:Pf.operation)

type err =
  [ `Error
  | `Publish_failure
  | `Silent_failure
  ]

let announced ~attempt err : err = Pf.announced ~attempt err

let test_told_once =
  Oth.test ~name:"an error the user was told about is silent to the handler above" (fun _ ->
      match announced ~attempt:(Ok ()) `Error with
      | `Silent_failure -> ()
      | `Error | `Publish_failure -> Oth.Assert.false_ "the handler above would tell it again")

let test_untold_error_stands =
  Oth.test ~name:"an error whose comment failed is left to the handler above" (fun _ ->
      match announced ~attempt:(Error `Publish_failure) `Error with
      | `Error -> ()
      | `Publish_failure | `Silent_failure -> Oth.Assert.false_ "the user was not told")

let test_publish_failure_is_attempted_once =
  Oth.test ~name:"a failed publish is announced once, whatever the answer" (fun _ ->
      CCList.iter
        (fun attempt ->
          match announced ~attempt `Publish_failure with
          | `Silent_failure -> ()
          | `Error | `Publish_failure -> Oth.Assert.false_ "the forge would be asked again")
        [ Ok (); Error `Publish_failure ])

let test =
  Oth.parallel
    [
      test_completed_publish_is_not_a_failure;
      test_failed_publish_is_named;
      test_operation_names_the_publish;
      test_told_once;
      test_untold_error_stands;
      test_publish_failure_is_attempted_once;
    ]

let () =
  Random.self_init ();
  Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)
