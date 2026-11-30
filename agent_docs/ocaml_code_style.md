# OCaml Code Style

## Pattern Matching with `when` Clauses

Use `when` clauses instead of nested `if`. See `code/src/sgs_service_auth/sgs_service_auth_ep_login_password.ml` for a clean example.

## Factor Out Common Function Calls

Lift shared wrappers like `Abb.Future.return @@` above the match. See `code/src/sgs/sgs_tx_log.ml`.

## Result Type Pattern Matching Order

Always handle `Ok` before `Error`. See `code/src/sgs_setup/sgs_setup_ep_admin_create.ml`.

## Exhaustive Pattern Matching on Variants

Never use `_` to match remaining variants. List every constructor explicitly so the compiler enforces exhaustiveness when the type changes. See `code/src/sgs/sgs_tx_log.ml`.

## Boolean Blindness

Do not reduce a decision to a `bool` when a named variant can carry what it means, and never rebuild the decision with an equality test. Both operating on a lifted boolean (`CCOption.equal CCBool.equal want (Some false)`) and comparing a variant against a constructor (`if v = Some_variant then ...`) hide the case analysis from the compiler, so adding a constructor silently changes the answer instead of failing the build. Prefer `match v with ...` spelling out every case, and where a caller only needs the decision, return a purpose-named variant (`` `Noop | `Grant | `Revoke ``) rather than a `bool` or `bool option`. See `code/src/sgs_service_tenants/sgs_service_tenants_ep_members_set_role.ml` for examples.

## Exhaustive Pattern Matching on Records

Never use `{ Foo.field; _ }`. Explicitly name every field with `field = _` for ignored ones. See `code/src/sgs_setup/sgs_setup_ep_admin_create.ml`.

## Endpoint Function Structure

Split complex endpoint logic using the `run'` helper pattern:
- `run'` - Core business logic and database operations
- `run` - HTTP concerns (parsing, authorization, calling `run'`, response formatting)

Reference implementations:
- `code/src/sgs_service_users/sgs_service_users_ep_delete.ml`
- `code/src/sgs_service_users/sgs_service_users_ep_create.ml`
- `code/src/sgs_setup/sgs_setup_ep_admin_create.ml`

## Type Annotations

Prefer to not write type annotations in `.ml` files.  For accessing records,
prefer doing `foo.M.bar` instead of specifying the type of `foo` to tell the
compiler where to access `foo.bar`.  In cases where the module name is long, use
a module alias via `let module M = ...` and then do `foo.M.bar`.

