(* [Terrat_github.branches_contain_commit] against a local server that serves canned GraphQL answers:
   the lookup of the commit, the pages of comparisons, and the answers that decide nothing. *)

module Oth_abb = Oth_abb.Make (Abb)

let tags = [ "branches_contain_commit" ]

(* Serve [answers] in order and run [f] with a client of the server. The result carries the
   [variables] of each request. *)
let with_client answers f =
  let open Abb.Future.Infix_monad in
  let bodies = ref [] in
  Canned_http_server.with_server
    ~on_request:(fun ~target:_ ~body -> bodies := body :: !bodies)
    (CCList.map (fun body -> Canned_http_server.response ~body []) answers)
    (fun base_url -> f (Githubc2_abb.create ~base_url ~call_timeout:5.0 (`Token "abc")))
  >>| fun result ->
  let variables =
    CCList.rev_map
      (fun body -> Yojson.Safe.Util.member "variables" (Yojson.Safe.from_string body))
      !bodies
  in
  (result, variables)

let known = {|{"data":{"repository":{"object":{"__typename":"Commit"}}}}|}

(* One page of comparisons. [next] is the cursor of the page after it. *)
let page ?next statuses =
  Printf.sprintf
    {|{"data":{"repository":{"refs":{"nodes":[%s],"pageInfo":{"hasNextPage":%b,"endCursor":%s}}}}}|}
    (CCString.concat "," (CCList.map (Printf.sprintf {|{"compare":{"status":"%s"}}|}) statuses))
    (CCOption.is_some next)
    (CCOption.map_or ~default:"null" (Printf.sprintf "%S") next)

let contains client =
  Terrat_github.branches_contain_commit ~owner:"acme" ~repo:"vpc" ~commit_sha:"c1" client

let assert_answer ~expected = function
  | Ok answer -> Oth_abb.Assert.eq ~eq:CCBool.equal ~pp:CCBool.pp expected answer
  | Error (#Terrat_github.branches_contain_commit_err as err) ->
      Oth_abb.Assert.false_ (Terrat_github.show_branches_contain_commit_err err)

(* The [after] cursor of each request, the lookup of the commit among them. *)
let assert_cursors ~expected variables =
  Oth_abb.Assert.String_list.eq
    ~expected
    ~actual:
      (CCList.map
         (fun json -> Yojson.Safe.to_string (Yojson.Safe.Util.member "after" json))
         variables)

let test ~name answers check =
  Oth_abb.test ~tags ~name (fun () ->
      let open Abb.Future.Infix_monad in
      with_client answers contains >>| fun (result, variables) -> check result variables)

let test_unknown_commit =
  test
    ~name:"no branch contains a commit that the repository does not have, and none is compared"
    [ {|{"data":{"repository":{"object":null}}}|} ]
    (fun result variables ->
      assert_answer ~expected:false result;
      assert_cursors ~expected:[ "null" ] variables)

let test_no_branch_contains =
  test
    ~name:"a commit ahead of or diverged from every branch of every page is in none"
    [ known; page ~next:"p1" [ "DIVERGED"; "AHEAD" ]; page [ "DIVERGED" ] ]
    (fun result variables ->
      assert_answer ~expected:false result;
      assert_cursors ~expected:[ "null"; "null"; {|"p1"|} ] variables)

let test_later_page_contains =
  test
    ~name:"a branch of a later page contains the commit"
    [ known; page ~next:"p1" [ "DIVERGED" ]; page [ "AHEAD"; "BEHIND" ] ]
    (fun result variables ->
      assert_answer ~expected:true result;
      assert_cursors ~expected:[ "null"; "null"; {|"p1"|} ] variables)

let test_first_page_contains =
  test
    ~name:"the pages end at a branch whose head is the commit"
    [ known; page ~next:"p1" [ "DIVERGED"; "IDENTICAL" ] ]
    (fun result variables ->
      assert_answer ~expected:true result;
      assert_cursors ~expected:[ "null"; "null" ] variables)

let assert_graphql_err = function
  | Error (`Graphql_err [ "boom" ]) -> ()
  | Error (#Terrat_github.branches_contain_commit_err as err) ->
      Oth_abb.Assert.false_ (Terrat_github.show_branches_contain_commit_err err)
  | Ok _ -> Oth_abb.Assert.false_ "expected a GraphQL error"

let test_failed_page =
  test
    ~name:"a page that fails is an error, not a commit in no branch"
    [
      known;
      page ~next:"p1" [ "DIVERGED" ];
      {|{"data":{"repository":{"refs":{"nodes":[{"compare":null}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}},"errors":[{"message":"boom"}]}|};
    ]
    (fun result _ -> assert_graphql_err result)

let test_failed_lookup =
  test
    ~name:"a lookup that fails is an error, not an unknown commit"
    [ {|{"data":{"repository":{"object":null}},"errors":[{"message":"boom"}]}|} ]
    (fun result _ -> assert_graphql_err result)

let test_missing_comparison =
  test
    ~name:"a branch without a comparison is an error"
    [
      known;
      {|{"data":{"repository":{"refs":{"nodes":[{"compare":null}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}|};
    ]
    (fun result _ ->
      Oth_abb.Assert.true_
        (match result with
        | Error (`Conversion_err _) -> true
        | Error #Terrat_github.branches_contain_commit_err | Ok _ -> false))

let test_unknown_repository =
  test
    ~name:"a repository that the token does not read is an error"
    [ {|{"data":{"repository":null}}|} ]
    (fun result _ ->
      Oth_abb.Assert.true_
        (match result with
        | Error `Not_found -> true
        | Error #Terrat_github.branches_contain_commit_err | Ok _ -> false))

let () =
  Oth_abb.run
    ~file:__FILE__
    ~setup:(fun () -> Abbs_fc.return_ok ())
    ~teardown:(fun () -> Abb.Future.return ())
    (fun () ->
      Oth_abb.serial
        [
          test_unknown_commit;
          test_no_branch_contains;
          test_later_page_contains;
          test_first_page_contains;
          test_failed_page;
          test_failed_lookup;
          test_missing_comparison;
          test_unknown_repository;
        ])
