(** The questions the endpoints ask of a capability set: who administers which tenant, who outranks
    whom over users, whether a grant a tenant's administrator writes stays inside that tenant, and
    what a transaction's resources are judged against.

    {!Sg_caps} answers what a capability set allows; this answers what the product does with that.
*)

module Tenant_scope : sig
  (** How much of a tenant a grant covers. [Instance] is the grant that covers every tenant, and
      [Wider] one that reaches this tenant and more without covering every tenant. *)
  type coverage =
    | Not_covered
    | Exact
    | Wider
    | Instance
  [@@deriving show, eq]

  (** [coverage scope tenant] is [Exact] when [scope] reaches that tenant and no other, [Instance]
      when it reaches every tenant, [Wider] when it reaches that tenant and some but not all others,
      and [Not_covered] when it does not reach it. *)
  val coverage : Sg_caps_trie_scope.t -> string -> coverage
end

(** The grants that are scoped to tenants. *)
type tenant_grant =
  [ `Admin
  | `Users_manage
  | `Freeze
  ]
[@@deriving show, eq]

(** Every [tenant_grant], in the order of the declaration. *)
val all_tenant_grants : tenant_grant list

(** [tenant_coverage caps grant ~tenant] is how much of [tenant] that grant of [caps] covers. *)
val tenant_coverage : Sg_caps.t -> tenant_grant -> tenant:string -> Tenant_scope.coverage

(** [grants_tenant caps grant ~tenant] is true when that grant reaches that tenant. *)
val grants_tenant : Sg_caps.t -> tenant_grant -> tenant:string -> bool

(** True when the [admin] grant reaches every tenant, which is what administering an installation
    means. *)
val is_instance_admin : Sg_caps.t -> bool

(** True when the [admin] grant reaches some tenant but not every one. *)
val is_some_tenants_admin : Sg_caps.t -> bool

(** How two users rank against each other over user management. *)
type authority =
  | Dominates
  | Peer_or_greater
  | Tenant_out_of_scope of string
[@@deriving show, eq]

(** [authority_over ~actor ~target ~target_tenants] is [Dominates] when [actor] holds strictly more
    authority over users than [target] and reaches every tenant [target] belongs to,
    [Tenant_out_of_scope] when it holds more but does not reach one of them, and [Peer_or_greater]
    when [target] holds as much as [actor] does. An [admin] grant answers a [users-manage] question
    at the same scope, so a tenant's administrator outranks a users-manage holder confined to it. *)
val authority_over : actor:Sg_caps.t -> target:Sg_caps.t -> target_tenants:string list -> authority

(** [users_reach caps] is the tenants whose users [caps] reaches: administering a tenant reaches its
    users, and so does managing them, so it is the union of the [admin] and [users-manage] scopes.
*)
val users_reach : Sg_caps.t -> Sg_caps_trie_scope.t

(** [reaches_user_tenant ~actor ~tenant] is true when [actor] reaches that tenant's users, with
    either grant that answers user questions: [admin] or [users-manage]. *)
val reaches_user_tenant : actor:Sg_caps.t -> tenant:string -> bool

(** [unreached_tenant ~actor ~target_tenants] is a tenant of [target_tenants] that [actor] reaches
    with neither [admin] nor [users-manage], if there is one. A target in no tenant leaves no tenant
    unreached. *)
val unreached_tenant : actor:Sg_caps.t -> target_tenants:string list -> string option

(** Why a grant cannot be written by a tenant's administrator. *)
type tenant_scope_err =
  | Instance_capability of string
  | Grants_beyond_tenant of string
[@@deriving show, eq]

val tenant_scope_err_to_string : tenant_scope_err -> string

(** [scoped_to_tenant ~tenant caps] is the states whose tenant the caller must confirm for [caps] to
    be bounded to [tenant], or why it is not bounded to it at all. A capability that is not about
    tenants cannot be granted this way however narrow it looks.

    A preview or commit grant that names no tenant is bounded once the states it names are known to
    be this tenant's -- but only when everything it reaches beyond the tenant sits on states it
    names. A grant that also answers for the states it does not name reaches states of every other
    tenant, which no caller can confirm, and is refused. *)
val scoped_to_tenant : tenant:string -> Sg_caps.t -> (string list, tenant_scope_err) result

(** The two actions a transaction is judged for. *)
type action =
  [ `Commit
  | `Preview
  ]
[@@deriving show, eq]

(** [reach caps action axis] is what that action reaches along that axis once the [admin] grant is
    read into it: an administrator of a tenant answers for the action there, whatever the action
    grant says. *)
val reach : Sg_caps.t -> action -> [ `Modified | `Pulled_in ] -> Sg_caps_reach.t

(** Why one resource of a transaction is refused. *)
type states_denial =
  | State_not_granted
  | Resource_not_granted
[@@deriving show, eq]

(** [states_denial reach ~tenant ~state_id ~fq_address] is why that resource is refused, or [None]
    when it is not. A state that reaches no address at all is out of scope; one that reaches some
    but not this address refuses the resource. *)
val states_denial :
  Sg_caps_reach.t -> tenant:string -> state_id:string -> fq_address:string -> states_denial option

(** [reaches_tenant reach ~tenant] is true when [reach] reaches some address of some state of that
    tenant. A refusal is about the tenant itself when it does not. *)
val reaches_tenant : Sg_caps_reach.t -> tenant:string -> bool

(** [reaches_every_address reach ~tenant] is true when nothing of that tenant can be refused, which
    is what lets a check skip fetching the resources at all. *)
val reaches_every_address : Sg_caps_reach.t -> tenant:string -> bool

module Db_checks : sig
  module Scope_rule : sig
    (** One rule of a scope as a query takes it: whether it refuses, and the literal it compares a
        string against, as a prefix or in full. No character of [pat] means anything to the query --
        ['*'] and ['!'] are gone by the time it gets there. *)
    type t = {
      neg : bool;
      prefix : bool;
      pat : string;
    }
    [@@deriving show, eq]
  end

  (** One rule as the refusal queries take it: the state it applies to, and the rule over the
      addresses of that state. *)
  type rule = {
    state : string;
    address : Scope_rule.t;
  }
  [@@deriving show, eq]

  type caps = {
    governed : string list;
    rules : rule list;
  }
  [@@deriving show, eq]

  (** [scope_rules scope] is [scope] as rules a query evaluates without reading a pattern: a string
      is in [scope] when the most specific rule matching it -- the longest [pat], a literal before a
      prefix of the same length -- does not refuse. Every string matches one rule, since the refusal
      of everything is written down when [scope] leaves it implicit:

      {v
      scope_rules (of_strings [ "t1"; "a*" ]) =
        { neg = true;  prefix = true;  pat = "" }     (every string, refused...)
        { neg = false; prefix = true;  pat = "a" }    (...but those starting with a)
        { neg = false; prefix = false; pat = "t1" }   (...and t1)
      v} *)
  val scope_rules : Sg_caps_trie_scope.t -> Scope_rule.t list

  (** [encode reach ~tenant] is the state rules of that tenant, as the columns of the refusal
      queries. [governed] is the states that reach at least one address, which is what tells a
      refused resource from a state that is out of scope. It fails on a rule that names a family of
      states, which a query resolving a state by equality has no counterpart for. *)
  val encode :
    Sg_caps_reach.t -> tenant:string -> (caps, [> `Unencodable_state_err of string ]) result
end

module Read_sensitive_guard : sig
  (** The [read-sensitive] grant, flattened for the MQL wrapper.

      The wrapper in [select_mql_page.sql] decides, for each row, whether the sensitive values of
      the row's state may be read. It cannot ask OCaml, so the grant travels to it as rows: the
      tenant rules, the state rules that apply in each, and whether each pair reads.

      A pattern travels as its text and a prefix flag, apart. The query then matches by comparison
      -- [starts_with] for a prefix, [=] for a literal -- and never reads a character of the text as
      a wildcard, so no tenant or state name can be a rule of its own.

      [t] is one rule per row, and the columns the query binds are transposed from it at the binding
      site. Every rule carries all five fields of its row, so a column of the wrong length cannot
      exist: the rows are built from one list of rules, and a rule that is half-written is not a
      record. [unnest()] pads a short array with NULLs rather than failing, so the invariant would
      matter if the columns could drift; they cannot.

      Every tenant rule carries a rule that reaches every state of its tenant, so the wrapper always
      finds the tenant rule that decides a row. A rule that refuses the states it does not name is
      written out rather than left out: without it the row would fall to a wider tenant rule, which
      would read a state the grant refuses. *)

  type rule = {
    tenant : string;  (** the tenant rule of the row *)
    tenant_prefix : bool;  (** true when the tenant rule is a prefix, false when a literal *)
    state : string;  (** the state rule of the row *)
    state_prefix : bool;  (** true when the state rule is a prefix, false when a literal *)
    reads : bool;  (** whether the pair of rules allows the sensitive values *)
  }
  [@@deriving show, eq]

  (** One rule per (tenant rule, state rule) pair: the grant as the wrapper's query reads it. An
      empty list matches no state, so the query masks every state of every tenant. *)
  type t = rule list [@@deriving show, eq]

  (** Reads nothing: every state of every tenant is refused. It is the default of every query, so a
      caller that passes no guard reads the values nowhere. *)
  val empty : t

  (** [make caps] is the guard of a session whose capabilities are [caps]. The grant of [caps] is
      the effective one, so an [admin] grant reaches the states of the tenants it names. A pair that
      [caps] does not allow is either absent from the list or present with [reads] false, and a
      tenant that no rule names is refused rather than read. *)
  val make : Sg_caps.t -> t
end
