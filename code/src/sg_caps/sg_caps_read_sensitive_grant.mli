(** The [read-sensitive] capability: which states of which tenants a session may read with their
    sensitive values.

    A grant names a tenant scope and, in each tenant it reaches, a scope of states read there: a
    trie of tenants whose answers are {!Sg_caps_trie_scope}, the shape {!Sg_caps_reach} uses with
    one fewer axis. A refusal is a rule of that scope, so a grant names one family of states or
    every state but a few. *)

type t [@@deriving show]

(** Reads no pair: every state of every tenant is refused. An absent entry refuses whatever the two
    are, which is why there is no option around this grant and no special case here: a grant that
    reaches nothing and a grant written as [] answer the same way. *)
val empty : t

(** Reads every pair, for every tenant and every state. *)
val everything : t

(** [make ~tenants ~states] reads every state of [states] in every tenant of [tenants]. A tenant
    [tenants] refuses answers the empty scope. *)
val make : tenants:Sg_caps_trie_scope.t -> states:Sg_caps_trie_scope.t -> t

(** [to_rules t] gives, for each tenant rule, the scope of states read in it. At each level the
    first rule is the [*] rule, which answers for the names no other rule names; {!of_rules} reads
    its absence as the empty scope, so [to_rules] leaves it out when that is what it answers. *)
val to_rules : t -> (Sg_caps_trie.Pattern.t * Sg_caps_trie_scope.t) list

(** [of_rules rules] is the grant whose rules are [rules]; it reads back what {!to_rules} writes. *)
val of_rules : (Sg_caps_trie.Pattern.t * Sg_caps_trie_scope.t) list -> t

(** [mem t ~tenant ~state] is true when [t] reads that pair. *)
val mem : t -> tenant:string -> state:string -> bool

(** [union a b] reads what either reads, [inter a b] what both read, and [diff a b] removes from [a]
    the pairs [b] reads. *)
val union : t -> t -> t

val inter : t -> t -> t
val diff : t -> t -> t

(** [entails a b] is true when every pair [b] reads, [a] reads too. *)
val entails : t -> t -> bool

(** [is_empty t] is true when [t] reads no pair. *)
val is_empty : t -> bool
