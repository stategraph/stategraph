type t = {
  git_scheme : string option; [@default None]
  name : string;
  namespace : string;
  repository : string;
  subdir : string option; [@default None]
  system : string;
  tag_prefix : string option; [@default None]
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
