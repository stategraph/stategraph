type t = {
  env_name : string;
  token : string;
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
