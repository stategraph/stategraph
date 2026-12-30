module Make (Abb : Abb_intf.S) : sig
  module type S = sig
    type k
    type args
    type v
    type err

    val fetch : args -> (v, err) result Abb.Future.t
    val equal_k : k -> k -> bool

    (** Given a value, return how much capacity it consumes. Must return a number greater than or
        equal to 0. *)
    val weight : v -> int
  end

  module type SRC = sig
    type opts
    type t
    type k
    type args
    type v
    type err

    val create : opts -> t
    val fetch : t -> k -> args -> (v, err) result Abb.Future.t

    (** Return the settled result for [k] without a call to the source. Return [None] for an absent
        key, a pending or aborted future, or a future that ended with an exception. For [Expiring],
        an expired value is not returned: an entry is live only while the current monotonic time is
        before its expiration, so a value at or after its expiration time is expired. [lookup] never
        reclaims an entry, never refreshes an expiration, and never calls the source or fires the
        hit or miss hooks. *)
    val lookup : t -> k -> (v, err) result option Abb.Future.t

    (** Store [v] under [k] and replace the previous value without a call to the source.
        [Passthrough] is the exception: its [store] is a no-op and returns [Ok ()]. *)
    val store : t -> k -> v -> (unit, err) result Abb.Future.t

    (** Keep the value under [k] and refresh its position in the policy. [Expiring] gives the value
        a new full expiration duration. [Lru] promotes a settled value to most-recently-used.
        Nothing happens when [k] is absent, pending, aborted, exceptional, or a settled error.
        [Memo], [Passthrough] and [Filesystem] do nothing. No policy calls the source or fires the
        hit or miss hook. *)
    val touch : t -> k -> unit Abb.Future.t
  end

  module Passthrough : sig
    module Make (M : S) :
      SRC
        with type opts = unit
         and type k = M.k
         and type args = M.args
         and type v = M.v
         and type err = M.err
  end

  module Memo : sig
    type opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
    }

    module Make (M : S) :
      SRC
        with type opts = opts
         and type k = M.k
         and type args = M.args
         and type v = M.v
         and type err = M.err
  end

  module Lru : sig
    (** [Make (M)] is a cache bounded by [capacity] that drops least-recently-used entries to stay
        within it. [on_evict] runs once for each entry that a trim drops. *)
    type opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
      on_evict : unit -> unit;
      capacity : int;
    }

    module Make (M : S) :
      SRC
        with type opts = opts
         and type k = M.k
         and type args = M.args
         and type v = M.v
         and type err = M.err
  end

  module Expiring : sig
    (** [Make (M)] is a cache whose entries expire and whose total weight is bounded by [capacity].
        [create] raises [Invalid_argument] when [capacity] is negative. *)
    type opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
      on_evict : unit -> unit;
      duration : Duration.t;
      capacity : int;
    }

    module Make (M : S) :
      SRC
        with type opts = opts
         and type k = M.k
         and type args = M.args
         and type v = M.v
         and type err = M.err
  end

  module Filesystem : sig
    type cache_err =
      [ Abb_io_file.Make(Abb).with_file_err
      | Abb_intf.Errors.write
      | Abb_intf.Errors.read
      | Abb_intf.Errors.rename
      ]
    [@@deriving show]

    type 'v opts = {
      on_hit : unit -> unit;
      on_miss : unit -> unit;
      on_evict : unit -> unit;
      path : string;
      to_string : 'v -> string;
      of_string : string -> 'v option;
    }

    module Make (M : S with type k = string) :
      SRC
        with type opts = M.v opts
         and type k = M.k
         and type args = M.args
         and type v = M.v
         and type err =
          (* [lookup] returns [None] for undecodable contents and
             [Some (Error (`Cache_err ...))] for read failures. This composite error has no
             derived shower because [M.err] is abstract; consumers print the component errors
             instead. *)
          [ `Fetch_err of M.err
          | `Cache_err of cache_err
          ]
  end
end
