(* The GitHub client is [Openapic_abb] with GitHub's own conventions: the GitHub media
   type on the accept header, the API base URL as the default, and GitHub's Link-header
   pagination. Everything else -- the transport and the error union -- is
   [Openapic_abb]'s; pacing is a rate-limit instance the transport asks before every
   request and feeds every response to, built by [Rate_limit.make] unless the caller
   brings one. *)
module Authorization = struct
  type t =
    [ `Token of string
    | `Bearer of string
    ]
end

type call_err = Openapic_abb.call_err [@@deriving show]
type t = Openapic_abb.t

module Rate_limit = Githubc2_abb_rate_limit

let base_url = Uri.of_string "https://api.github.com/"

(* Every GitHub client paces itself unless the caller says otherwise, so a client minted
   outside [terrat_github] -- which threads its own configured ceiling -- is still paced. *)
let default_max_wait = 10.0

let create
    ?(user_agent = "Githubc2_abb")
    ?(base_url = base_url)
    ?call_timeout
    ?rate_limit
    ?(max_wait = default_max_wait)
    ?log_wait_threshold
    ?on_pause
    ?sleep
    auth =
  (* The default instance is minted only when the caller brings none. *)
  let rate_limit =
    CCOption.get_lazy
      (fun () -> Rate_limit.make ~max_wait ?log_wait_threshold ?on_pause ?sleep ())
      rate_limit
  in
  Openapic_abb.create
    ~user_agent
    ?call_timeout
    ~rate_limit
    ~base_url
    (auth :> Openapic_abb.Authorization.t)

let accept_header = ("accept", "application/vnd.github.v3+json")
let call t req = Openapic_abb.call t Openapi.Request.(add_headers [ accept_header ] req)
let call_timeout t = Openapic_abb.call_timeout t

let fold t ~init ~f req =
  Openapic_abb.fold
    ~page:Openapic_abb.Page.github
    ~init
    ~f
    t
    Openapi.Request.(add_headers [ accept_header ] req)

let collect_all t req =
  Openapic_abb.collect_all
    ~page:Openapic_abb.Page.github
    t
    Openapi.Request.(add_headers [ accept_header ] req)
