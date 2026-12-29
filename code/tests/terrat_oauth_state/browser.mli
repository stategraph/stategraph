(** The browser side of a sign-in: the requests it sends, and what it keeps of an answer. *)

val cookie_name : string

(** A request to the callback, with the value of the state cookie. *)
val ctx : ?cookie:string -> unit -> (string, unit) Brtl_ctx.t

module Answer : sig
  type t = {
    location : Uri.t option;
    set_cookies : string list;
    status : int;
  }

  val of_ctx : (string, Brtl_rspnc.t) Brtl_ctx.t -> t
end

(** An answer that redirects to the provider. *)
module Started : sig
  type t = {
    cookie : string;  (** The value that the browser keeps. *)
    location : Uri.t;
    state : string;  (** The value that the provider returns. *)
  }

  (** Fails the test when the answer sets no state cookie, or has no [state]. *)
  val of_answer : Answer.t -> t
end
