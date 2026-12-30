# OCaml Development Conventions

## Commenting

When writing comments for OCaml apply the following criteria:

- The comments in the .mli describe the WHAT and the WHY of the functionality.
- The comments in the .ml describe the HOW, if the HOW is not obvious from the
  code, and the WHY if the .mli does not expose the functionality.
- A comment in the .ml must not repeat what the .mli already says.
- Each comment is concise and clear, it states what the code actually does, and
  it is written in ASD-STE100 simplified technical english.

It is correct to remove a comment that does not meet these criteria.

## Build System

This project uses **dune**. `dune-project` lives at the repo root; per-package `dune` files live next to the code they describe (e.g. `code/src/abb_intf/dune`, `code/tests/hcl_ast/dune`).

- **Edit the per-package `dune` file** when adding new modules, changing library dependencies, or tweaking build flags. Keep the `(libraries …)` list lexicographically ordered.
- The root `code/dune` defines the `@code/stategraph` aggregate alias and the dev/release env flags. Touch it only when adding a new top-level component.
- `_build/` lives at the repo root, not under `code/`. Don't commit it.

**Avoid cold builds:**

A cold build starts from an empty `_build/`, so dune recompiles the whole tree: many minutes before the first error or test result. Work needs a fast feedback loop, and a cold build breaks it. These start a cold build:

- a build in a new git worktree (for example `.claude/worktrees/*`) or in a fresh clone,
- a build of a `git archive` export, or a build with `--root` or `--build-dir` pointed at another directory,
- `dune clean`, or deleting `_build/`.

Instead, edit and build in the existing checkout. Its `_build/` is warm, so dune recompiles only what changed. Build the narrowest target that shows the result (see the Build System rules in `CLAUDE.md`).

**Adding a new OCaml module:**
1. Create files in `code/src/<module_name>/` (always `<name>.ml` + `<name>.mli`, see [Interface Files](#interface-files)).
2. Create a `dune` file alongside them. See `code/src/abb_intf/dune` for the minimal shape.
3. Run `make stategraph` from `code/` (delegates to `dune build @code/stategraph`).

OCaml files are auto-formatted by a PostToolUse hook (`ocamlformat -i`). After editing, build and check for warnings:
```bash
make stategraph 2>&1 | grep -i warning
make stategraph
```

## Prefer Containers Over Stdlib

Use `CCList`, `CCString`, `CCMap`, `CCSet`, `CCOption`, `CCResult` instead of Stdlib equivalents.
A call that is qualified with `Stdlib.` is deliberate: leave it.

## Prefer `sln` Over Lower-Level Helpers

`sln` is this repository's own layer over Containers and Stdlib. Where it already names the operation, use it:

- **String-keyed lists** - `Sln_list.String.{mem,sort,sort_uniq,equal,uniq,remove,assoc_opt,mem_assoc,sort_assoc}`
  instead of the same call with `~eq:CCString.equal` or `~cmp:CCString.compare`. `Sln_list.Uuidm.mem` for `Uuidm.t`.
- **String-keyed maps and sets** - `Sln_map.String` instead of `CCMap.Make (CCString)`, `Sln_set.String` instead of a
  string `CCSet`.
- **Splitting on whitespace** - `Sln_string.words` and `Sln_string.take_words`.
- **Cutting stored text at a byte bound** - `Sln_utf8.split` for raw UTF-8, `Sln_json_text.split` for JSON text.
- **Base64** - `Sln_base64.encode` and `Sln_base64.decode`. Its result type is the point: `Base64.decode_exn` silently
  pads malformed input.
- **Paths** - `Sln_fs.concat_many` to join a list of segments, `Sln_fs.normalize_path` instead of a hand-written walk of
  `.` and `..`, `Sln_fs.has_no_parent_escape` for a containment check, which `Filename.is_relative` does not answer.

Match on the shape of the operation, not on the name of the function: the `~eq` or `~cmp` variant of a list or set
function, a fold that joins path segments, or a dedup of strings is a `sln` call, even when the current code is correct.
Add `sln` or `sln_fs` to the `(libraries …)` list of the package when it is missing.

## File Naming Convention

Files in `code/src/<folder>/` must have the folder name as prefix, e.g. a file about feature `foo` in `<folder>` should be named `<folder>_foo.ml`.

## Module Conventions

**No top-level opens.**

**Use `let open` only for syntax extensions** - an `Infix`, `Infix_monad`,
`Infix_result_monad`, `Syntax` or `Let_syntax` module. Never open a plain module path to shorten
its names.

**Create `let module` aliases for plain paths** - write `let module C = Common in` and read
`C.helper`, never `let open Common in` and `helper`. Take the alias from the distinctive segment of
the name: `Common` becomes `C`, `Terrat_api_components` becomes `Api`,
`Terrat_base_repo_config_v1` becomes `Repo_config`. See
`code/src/sgs/sgs_ep_state_revision_compare.ml` for the alias form.

**Alias a module at file level when many functions read it** - `module Cfg = Common.Cfg` beside
the other file-level aliases, so the record paths below stay three segments long.

**Delete type annotations that module-qualified access makes unnecessary** - keep `(x : T)` only
where it disambiguates something the qualified access cannot express.

Never use `include` on a module at the top-level of a file.  `let open Module
in` is only acceptable for modules which provide syntax.  For example, `let open
Abb.Future.Infix_notation in` infix operators which can only be used with
operators in scope.

## Compiler Warnings (Zero Tolerance)

Fix ALL compiler warnings. Check every build because successful rebuilds produce no output.

- **Warning 27 (unused variable)** - Remove or prefix with underscore (see `code/src/sgs_service_users/sgs_service_users_ep_delete.ml`)
- **Warning 32 (unused value binding)** - Remove unused let bindings
- **Warning 26 (unused variable in pattern match)** - Use `_` for unused fields

## Error Handling Pattern

Use `Fc.Infix_result_monad` for code that can error. Keep `run` functions as happy-path `>>=` chains. Do not open `Abb.Future.Infix_monad` and manually catch/return errors mid-function.

See `code/src/sgs_service_users/sgs_service_users_ep_delete.ml` for a clean example.

## Interface Files

Create `.mli` files for every new `.ml` file of production code. Test code (`code/tests/`, and the test suites in
`code/src/`, such as `code/src/sgs_test/` and `code/src/e2e_tests/`) is exempt: there, a `.mli` is optional.

Use `@@deriving` in `.mli` files for concrete types instead of manually writing `val pp`, `val equal`, etc.

See `code/src/abb_io/abb_io_file.mli` for `@@deriving show` on a concrete type.

Do not list a function's callers in its `.mli` documentation ("used by X and Y"): the list rots as callers come and go and says little about the function itself. Document what the function does and its contract; `grep` answers who calls it (or even better for precision: the LSP).

## Documentation

If a function is exported in a `.mli` file, don't write documentation in its implementation in the `.ml` file,
except if there is something implementation specific to document. In the documentation of a function, don't refer
to other functions, except if there is very strong invariant relating the two which is interesting to callers of this function.
For example, if a function lifts another function to a new type, no need to document it. It is obvious from both
the function's implementation and its prototype.

Don't explain why a function is improving over a previous buggy state. The git history fills this role.
Prefer writing examples relating inputs and outputs of a function, rather than stating facts in English.
For example, giving a small JSON snippet that the function takes as input, and what it produces; is easier to grasp
than sentences describing the JSON. When you do such snippets, make sure to use a construct which is resistant
to `ocamlformat`ting, so that the typesetting making it more readable to humans resist formatting.

## Unsafe Functions

Functions suffixed with `_unsafe` must only be used in test code (`code/tests/` and `code/src/sgs_test/`).

## Parameter Ordering

Optional keyword parameters (`?`) first, then required keyword parameters (`~`), then positional parameters last. See `code/src/terrat_github/terrat_github.ml`.

## Optional Parameter Defaults

Use `?(name = default)` directly in the function signature, not `CCOption.get_or`. See `code/src/terrat_sql_of_tag_query/terrat_sql_of_tag_query.ml`.

## Togglable Config Values

Use `option` types for config values that can be turned off. Env var semantics: unset = default value, empty string = `None` (disabled).

See `code/src/sgs_config/sgs_config.ml` for the pattern.

## Record Name Punning

Prefer name punning when the variable name matches the field name: `{ Foo.field; other }` not
`{ Foo.field = field; other = other }`.

## Record Submodules and Qualified Access

Declare every record type inside a submodule of its own file, named `t`:

```ocaml
module Ctx = struct
  type t = { state : State.t; engine : Engine.t }
end
```

Read a field as `expr.Submodule.field`, where `expr` is the value and `Submodule` is the module
that declares the record: `ctx.Ctx.state`, `answer.Answer.success`, `state.State.env`. The
qualified path removes the label ambiguity that warning 40 reports, so no annotation is needed.

Write a construction and a pattern in the `{Submodule.a; b; c}` form: the first field names the
owning module and the rest follow it. `{ Ctx.state; engine }` and `{ Ctx.state; engine = _ }` both
read the record of `Ctx.t`. A record update qualifies its first label too:
`{ ctx with Ctx.state }`.

An alias for the defining module is re-anchored at the submodule, so `module State =
Sgc_orc_run_state.State` keeps `state.State.env` and `State.t` working unchanged.

## Process Management

Use `Abb.process` (interface in `Abb_intf.ml`), not `Unix.create_process`.

## Mapping over options

Don't use a `match` to map over an option:

```ocaml
match f x with
| Some y -> Some (g y)
| None -> None
```

Instead use `CCOption.map`, which is designed for this:

```ocaml
f x |> CCOption.map g
```

Don't use a `match` to default an option's value:

```ocaml
match x with
| Some y -> Some y
| None -> z
```

Instead use `CCOption.get_or`, which is designed for this:

```ocaml
CCOption.get_or ~default:z x
```

## Mapping over result

Don't use a `match` to default a result value:

```ocaml
match some_result with
| Ok x -> x
| Error _ -> default_value
```

Instead use `CCResult.get_or`:

```ocaml
CCResult.get_or some_result ~default:default_value
```

## Mapping over lists

Don't use a `match` to return an option containing the first member of a list:

```ocaml
match some_list with
| fst_element :: _ -> Some fst_element
| [] -> None
```

Instead use `CCList.head_opt`

## Use pure combinator in monadic code

In the context of `let open Abbs_fc.Infix_result_monad`, don't do:

```ocaml
>>= fun x ->
Abb.Future.return (Ok (f x))
```

Instead do:

```ocaml
>>| fun x ->
f x
```

Similarly, in the context of `let open Abb.Future.Infix_monad`, don't do:

```ocaml
>>= fun x ->
Abb.Future.return (f x)
```

Instead do:

```ocaml
>>| fun x ->
f x
```

## Using Oth.Assert

Assertions are pure and synchronous — they return a value or raise, and the raise is caught by
whichever backend is running the test — so they live outside the runner's signature.

The vocabulary is named as `Oth.ASSERT`. `Oth_abb.ASSERT` is that signature plus the assertions
that name an `Abb_intf` type (`Exit_code.{zero,non_zero}`), which is what keeps `oth` itself free of
a dependency on `abb_intf`. So:

- a synchronous test uses `Oth.Assert.*`;
- an async test can use `Oth_abb.Assert.*` for **everything**, including `Exit_code` — one module
  path, and the shared part is the same implementation, not a copy.

`Oth.Assert.*` still resolves from an async body, so existing call sites are fine; prefer
`Oth_abb.Assert.*` in new async tests for consistency. `Oth.Diff.check` (golden-file comparison) has
no Abb-specific counterpart and is always spelled `Oth.Diff.check`.

Runner combinators — `test`, `serial`, `parallel`, `loop`, `run`, `run_phases`, `expect_failure` —
are backend-specific and use the local alias: `Oth.*` in synchronous tests, `Oth_abb.*` in async
ones.

Do not use bare `assert` in tests. The release profile compiles with `-noassert` (`code/dune`) and
`dune-workspace` pins `(profile release)`, so `assert cond` is **elided in CI** and the check
silently never runs. Only `assert false` survives.

When using functions from the `Oth.Assert` module (from @code/src/oth/oth.mli), use the most relevant function
to achieve your goal, to minimize the combinators. For example don't do:

```ocaml
Oth.Assert.true_ (CCString.mem ~sub:"string" string_being_searched_in)
```

Instead use the dedicated functions for asserting that a string contains something:

```ocaml
Oth.Assert.String.contains ~haystackstring_being_searched_in ~needle:"string"
```

Likewise, for list assertions prefer the dedicated `Oth.Assert.List` functions
(`length`, `length_one`, `non_empty`, `empty`) over hand-rolled checks. For example don't do:

```ocaml
Oth.Assert.true_ (CCList.length l > 0)
```

Instead use:

```ocaml
Oth.Assert.List.non_empty l |> ignore
```

Don't repeat `true_` or `not_true` for consecutive cases. For example don't do:

```ocaml
Oth.Assert.true_ (in_group "acme" "acme/vpc");
Oth.Assert.true_ (in_group "acme" "acme/infra/vpc");
Oth.Assert.not_true (in_group "acme" "acme");
Oth.Assert.not_true (in_group "acme" "acme-infra/vpc")
```

Instead use `all_true` and `all_false`, whose failures give the zero-based position of the first wrong value:

```ocaml
Oth.Assert.all_true [ in_group "acme" "acme/vpc"; in_group "acme" "acme/infra/vpc" ];
Oth.Assert.all_false [ in_group "acme" "acme"; in_group "acme" "acme-infra/vpc" ]
```

For a single value, keep `true_` or `not_true`.

Don't write a custom list equality or membership check for strings, ints, bools or UUIDs:
`Oth.Assert.String_list`, `Int_list`, `Bool_list` and `Uuidm_list` cover them with `eq`, `mem`,
`not_mem`, `all_mem` and `none_mem`, and their failures name the differing index or the missing
element. For example don't do:

```ocaml
Oth.Assert.eq ~eq:(CCList.equal CCString.equal) ~pp:pp_string_list [ "a"; "b" ] ids;
Oth.Assert.not_true (CCList.mem ~eq:CCString.equal "index" attrs)
```

Instead use:

```ocaml
Oth.Assert.String_list.eq ~expected:[ "a"; "b" ] ~actual:ids;
Oth.Assert.String_list.not_mem "index" attrs
```

For another element type, build the same module with `Oth.Assert.Make` from a module whose type has
`[@@deriving eq, show]`.

Also try to avoid additional nesting, by eliminating impossible cases in the current monad. For example don't do:

```ocaml
match some_option with
  | None -> Oth.Assert.false_ "Expected option to be Some _"
  | Some opt -> continue the test
```

Instead do:

```ocaml
let opt = Oth.Assert.some some_option in
contine the test
```

So that the test's continuation (the positive case) is at the same level of indentation.

Next tip: don't check that the size of a list is one and then get the only element, i.e. don't do that:

```ocaml
Oth.Assert.Eq.int ~expected:1 ~actual:(CCList.length states);
let state = CCList.hd states
```

Instead use `Oth.Assert.List.length_one` which both checks the length and returns the only element:


```ocaml
let state = Oth.Assert.List.length_one states
```

## Property tests

A property test is useful when its specification is independent of the implementation, and simpler
than it: a naive reference model (a linear scan that checks a trie), an algebraic law (associativity,
a round trip through `of_rules` and `to_rules`), or a relation between two functions.

Do not add a property test whose specification restates the implementation. It passes by
construction, and a mistake in the implementation is usually copied into the specification. For
example, don't test a validating parser against a predicate that performs the parser's own checks:

```ocaml
(* No: [valid] is the check of [of_string], written a second time *)
let valid text =
  CCString.for_all in_range text
  && (match CCString.index_opt text '*' with
      | None -> true
      | Some i -> i = CCString.length text - 1)
in
check (fun text -> Bool.equal (CCResult.is_ok (of_string text)) (valid text))
```

Test such a function with unit tests on chosen examples instead, including its edge cases.

When you write generators for property-tests (functions that return values of type `QCheck2.Gen.t` and their helpers),
put them in a submodule called `Gen`, within the file where those generators are used. It helps drawing the line
between the generator's code and the rest.

## Writing functional code

Prefer using functional data structure over using data structure that use mutations internally. E.g. prefer using maps over `Hashtbl`.

The same applies to mutable state in general: avoid `ref`, mutable record fields, `Hashtbl`, `Buffer` and `Array` mutation when a pure
formulation exists.

The usual case is a value being built up while walking a structure. Thread it through the fold instead of mutating it on the side, and
return it:

```ocaml
(* No *)
let count = ref 0 in
CCList.iter (fun x -> if p x then incr count) xs;
!count

(* Yes *)
CCList.fold_left (fun count x -> if p x then count + 1 else count) 0 xs
```

When several things are accumulated at once, put them in a record and thread that. If the record's types don't escape the function, define
them in a local `let module M = struct ... end in` rather than at the top of the file.

A `fold_left` whose result is discarded (`ignore (CCList.fold_left ... )`) is the signature of this mistake: the value being constructed is
in a `ref` and the fold is only carrying loop state. Thread both.

**If a situation seems genuinely better served by mutable state, stop and ask the user before writing it.** Some cases really do warrant it
— a hot loop where the allocation shows up in a measurement, an inherently imperative byte scanner, interop with an API that demands it —
but that is the user's call, not an assumption to make silently. Ask, explain what the pure version would cost, and proceed on the answer.

## Storing JSON blobs in the database

When storing JSON values in the database (in jsonb columns), use a dedicated OCaml type at the very boundaries of the interaction with the
database. That is, in queries reading from the database, transform the Yojson value into the blob's associated OCaml type, so that users
of the corresponding queries use the OCaml type instead of raw Yojson values. This helps inform users of the API what's in the database.

Similarly, in queries writing to the database, require callers to pass a value of the OCaml type, so that callers know what to pass (instead
of a generic yojson value).

When you define such OCaml types, don't define `from_yojson` and `to_yojson` manually. Instead rely on `[@@deriving yojson]`.

## Use specific types for different Uuidm.t, use types indicating an id's lifecycle if possible

* Don't use a raw `Uuidm.t` for a transaction id, instead use `Sgs_tx.t`
* Don't use a raw `Uuidm.t` for a tenant id, instead use `Sgs_tenant.t`
* Don't use a raw `Uuidm.t` for a security id, instead use `Sgs_security_scan.t`
* Don't use a raw `Uuidm.t` for a state id, instead use `Sgs_tf_state.t`

## Convention When Writing SQL

Read the RFD "1724 - SQL Conventions" in `./stategraph/rfds` which describes how
to write SQL.

Read the RFD "2716 - SQL Witness Conventions" in `./stategraph/rfds` which
describes where to place witness implementations.

## Naming types

Types should almost always have the two following properties:

1. They are in their own module, with functions operating on them in that module.
2. They are named `t`.

The reason for this is:

1. For records and ADT constructions, it namespaces them so they do not conflict.
2. It gives a clear place that owns a type and the function to interact with it.

### Example

Take following task type:

```ocaml
type task = { name: string; params: string option }

let make ... = ...
let destroy ... = ...
```

This should be:

```ocaml
module Task = struct
    type t = { name: string; params: string option }
    
    let make ... = ...
    let destroy ... = ...
end
```

### Exceptions


If there is a type that exists solely as a helper for an existing type, it can
have a name.

For example:

```ocaml
module Task = struct
    type state = Queued | Running | Completed
    type t = { name: string; params: string option; state : state }
    
    let make ... = ...
    let destroy ... = ...
end
```

Error types are also exempt from this.  For example:

```ocaml
type call_err = [ `Timeout_err ] [@@deriving show]
```

## Functions that return errors

Functions that return a `result` must have the following properties, unless
otherwise specified:

1. They must specify an error type.  This is to the name can be matched on using
   the patter matching `#err` syntax.
2. The error must derive `show`.  This is show the error can always be printed
   in a log.
3. The error type must be a polymorphic variant.  This is so that the type can
   coalesce with other polymorphic variants.
4. The error side of the result must be of the form `[> err ]`.  This is so that
   the type can coalesce with other polymorphic variants.
5. The polymorphic variant names must end in `_err`.  This is so it is clear
   that they are an error.

For example, an HTTP `put` function:

```ocaml
type put_err = [`Timeout_err | `Response_err of (int * string) ] [@@deriving show]

val put : Uri.t -> (Response.t, [> put_err ]) result
```

In some cases, it is not possible to have an error type of the shape `[> err ]`,
in that case, interview the user to determine how to move forward.
