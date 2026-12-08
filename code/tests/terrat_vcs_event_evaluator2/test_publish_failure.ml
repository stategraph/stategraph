(* The publish-failure rule ([Terrat_vcs_event_evaluator2.Publish_failure]).  A publish the provider
   refuses is a named failure and not a silence, so the handler above can tell the user that the
   comment, not the evaluation, is what failed.  Once a handler has attempted the announcement, the
   failure continues up as a silence.  The rule is pure, so these cases need no provider. *)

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

let test_announced_is_silent =
  Oth.test ~name:"an announced publish failure is silent to the handler above" (fun _ ->
      match (Pf.announced `Publish_failure : [ `Silent_failure ]) with
      | `Silent_failure -> ())

let test =
  Oth.parallel
    [
      test_completed_publish_is_not_a_failure;
      test_failed_publish_is_named;
      test_operation_names_the_publish;
      test_announced_is_silent;
    ]

let () =
  Random.self_init ();
  Oth.run ~file:__FILE__ ~setup:(fun () -> Ok ()) ~teardown:(fun _ -> ()) (fun _ -> test)
