type t = {
  env_name : string option; [@default None]
  secret : string;
  token : Sgs_api_components_registry_token.t;
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
