module Scope = Sg_caps_trie_scope

type t = Scope.t Sg_caps_trie.t [@@deriving show]

let empty = Sg_caps_trie.const Scope.empty
let everything = Sg_caps_trie.const Scope.full

(* The coercion annotation is load-bearing: without it the compiler reads it as the identity. *)
let make ~(tenants : Scope.t) ~states =
  Sg_caps_trie.map
    ~equal:Scope.equal
    (fun reached -> if reached then states else Scope.empty)
    (tenants :> bool Sg_caps_trie.t)

let mem t ~tenant ~state = Scope.mem (Sg_caps_trie.find t tenant) state
let combine f = Sg_caps_trie.merge ~equal:Scope.equal f
let union = combine Scope.union
let inter = combine Scope.inter
let diff = combine Scope.diff
let is_empty = Sg_caps_trie.for_all Scope.is_empty
let entails a b = is_empty (diff b a)
let of_rules rules = Sg_caps_trie.of_rules ~equal:Scope.equal ~default:Scope.empty rules
let to_rules t = Sg_caps_trie.to_rules ~equal:Scope.equal ~default:Scope.empty t
