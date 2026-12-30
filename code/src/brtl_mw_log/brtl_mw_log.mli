module Config : sig
  type t

  val make :
    ?remote_ip_header:string -> ?metrics:(Uri.t -> Cohttp.Code.meth -> float -> unit) -> unit -> t
end

(** Logs one line for each request:
    [<client address> : <request id> : <METHOD> : <seconds> : <uri> : <status> : body=<bytes> :
     session=<yes|no>]. [body] is the size of the request body. [session] is
    {!Brtl_mw_session.has_session}. *)
val create : Config.t -> Brtl_mw.Mw.t
