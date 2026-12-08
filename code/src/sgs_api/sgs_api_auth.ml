module Logout = struct
  module Parameters = struct
    type t = { rd : string option [@default None] } [@@deriving make, show, eq]
  end

  let route () =
    let open Brtl_rtng.Route.Query in
    let open Brtl_rtng.Route in
    rel / "api" / "v1" / "logout" /? option (string "rd")

  module Responses = struct
    module Found = struct end

    type t = [ `Found ] [@@deriving show, eq]

    let t = [ ("302", fun _ -> Ok `Found) ]
  end

  let url = "/api/v1/logout"

  let make params =
    Openapi.Request.make
      ~headers:[]
      ~url_params:[]
      ~query_params:
        (let open Openapi.Request.Var in
         let open Parameters in
         [ ("rd", Var (params.rd, Option String)) ])
      ~url
      ~responses:Responses.t
      `Get
end

module Set_cookie = struct
  module Parameters = struct
    type t = {
      redirect : string option; [@default None]
      session_id : string; [@key "session-id"]
    }
    [@@deriving make, show, eq]
  end

  let route () =
    let open Brtl_rtng.Route.Query in
    let open Brtl_rtng.Route in
    rel / "api" / "v1" / "auth" / "set-cookie" /? string "session-id" /? option (string "redirect")

  module Responses = struct
    module OK = struct end
    module Found = struct end

    type t =
      [ `OK
      | `Found
      ]
    [@@deriving show, eq]

    let t = [ ("200", fun _ -> Ok `OK); ("302", fun _ -> Ok `Found) ]
  end

  let url = "/api/v1/auth/set-cookie"

  let make params =
    Openapi.Request.make
      ~headers:[]
      ~url_params:[]
      ~query_params:
        (let open Openapi.Request.Var in
         let open Parameters in
         [
           ("session-id", Var (params.session_id, String));
           ("redirect", Var (params.redirect, Option String));
         ])
      ~url
      ~responses:Responses.t
      `Get
end
