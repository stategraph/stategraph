module Vcs_provider = struct
  let t_of_yojson = function
    | `String "github" -> Ok `Github
    | `String "gitlab" -> Ok `Gitlab
    | json -> Error ("Unknown value: " ^ Yojson.Safe.pretty_to_string json)

  let t_to_yojson = function
    | `Github -> `String "github"
    | `Gitlab -> `String "gitlab"

  type t =
    ([ `Github
     | `Gitlab
     ]
    [@of_yojson t_of_yojson] [@to_yojson t_to_yojson])
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

type t = {
  git_scheme : string option; [@default None]
  name : string;
  namespace : string;
  repository : string;
  subdir : string option; [@default None]
  system : string;
  tag_prefix : string option; [@default None]
  vcs_provider : Vcs_provider.t option; [@default None]
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
