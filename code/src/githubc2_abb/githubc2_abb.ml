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

module Curl_io = Openapic_abb.Curl_io
module Rate_limit = Githubc2_abb_rate_limit

(* The cache key: the installation the credential belongs to, the method and the URL. The URL
   is held as a string because the layers hash and compare the key structurally, and a [Uri.t]
   holds its query as an unforced lazy value. *)
module Key = struct
  type identity = int

  type t = {
    installation_id : identity;
    meth : [ `Get | `Post | `Delete | `Patch | `Put ];
    uri : string;
  }

  let make ~identity ~meth uri = { installation_id = identity; meth; uri = Uri.to_string uri }

  let equal a b =
    CCInt.equal a.installation_id b.installation_id && a.meth = b.meth && CCString.equal a.uri b.uri
end

(* The transport the client sends through: the etag layer over the curl transport, wrapped in
   the 404 layer. Both cache layers key on the same [Key], so one installation's stored answers
   never serve another's. *)
module Etag_io = Openapic_abb_io_etag.Make (Openapic_abb.Curl_io) (Key)
module Io_404 = Openapic_abb_io_404.Make (Etag_io) (Key)
module Client = Openapic_abb.Make (Io_404)

type t = Client.t

module Transport = struct
  type t = Io_404.t
end

(* The cache bundle: the etag layer revalidates against [etag] and the 404 layer answers its
   [`Get]s from [io_404]. The bundle is private so the two handles always move together. *)
module Api_cache = struct
  (* What a layer reports: the layer that answered, and whether it answered from a stored entry
     ([`Hit]), sent the request to GitHub ([`Miss]), or dropped a stored entry ([`Evict]). *)
  type event = [ `Etag | `Io_404 ] * [ `Hit | `Miss | `Evict ]

  type t = {
    etag : Etag_io.Cache_handle.t;
    io_404 : Io_404.Cache_handle.t;
  }

  (* The endpoints whose 404 is an expected verdict, so a stored 404 may answer them: the
     contents of a path, a branch, and the repository itself. A 404 from any other endpoint is
     a fault or a transient answer, so a retry reaches GitHub again. *)
  let cache_404 uri =
    let rec rest_after_repos = function
      | "repos" :: _owner :: _repo :: rest -> Some rest
      | _ :: rest -> rest_after_repos rest
      | [] -> None
    in
    match rest_after_repos (CCString.split_on_char '/' (Uri.path uri)) with
    | Some [] -> true
    | Some [ "branches"; _ ] -> true
    | Some ("contents" :: _) -> true
    | Some _ | None -> false

  let create ?(on_event = fun (_ : event) -> ()) ~capacity_mb ~capacity_404_kb ~ttl_404_seconds () =
    let report layer kind () = on_event (layer, kind) in
    {
      etag =
        Etag_io.create_cache
          ~capacity:(capacity_mb * 1024)
          ~on_hit:(report `Etag `Hit)
          ~on_miss:(report `Etag `Miss)
          ~on_evict:(report `Etag `Evict)
          ();
      io_404 =
        Io_404.create_cache
          ~capacity:capacity_404_kb
          ~duration:(Duration.of_sec ttl_404_seconds)
          ~cacheable:cache_404
          ~on_hit:(report `Io_404 `Hit)
          ~on_miss:(report `Io_404 `Miss)
          ~on_evict:(report `Io_404 `Evict)
          ();
    }
end

let make_io ~cache ~installation_id () =
  let etag_io =
    Etag_io.make_io ~io:(Curl_io.create ()) ~cache:cache.Api_cache.etag ~identity:installation_id
  in
  Io_404.make_io ~io:etag_io ~cache:cache.Api_cache.io_404 ~identity:installation_id

(* Each application of [Openapic_abb.Make] declares its own rate-limit type, so the instance the
   wrapper's signature names is repacked for the application this client uses. *)
let client_rate_limit (Openapic_abb.Rate_limit_state.Rate_limit ((module R), t)) =
  Client.Rate_limit_state.Rate_limit ((module R : Client.RATE_LIMIT with type t = R.t), t)

let base_url = Uri.of_string "https://api.github.com/"

(* Every GitHub client paces itself unless the caller says otherwise, so a client minted
   outside [terrat_github] -- which threads its own configured ceiling -- is still paced. *)
let default_max_wait = 10.0

let create
    ?(user_agent = "Githubc2_abb")
    ?(base_url = base_url)
    ?call_timeout
    ?rate_limit
    ?io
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
  Client.create
    ~user_agent
    ?call_timeout
    ~rate_limit:(client_rate_limit rate_limit)
    ?io
    ~base_url
    (auth :> Client.Authorization.t)

let accept_header = ("accept", "application/vnd.github.v3+json")
let call t req = Client.call t Openapi.Request.(add_headers [ accept_header ] req)
let call_timeout t = Client.call_timeout t

let fold t ~init ~f req =
  Client.fold
    ~page:Client.Page.github
    ~init
    ~f
    t
    Openapi.Request.(add_headers [ accept_header ] req)

let collect_all t req =
  Client.collect_all ~page:Client.Page.github t Openapi.Request.(add_headers [ accept_header ] req)

module Tests = Client.Tests
