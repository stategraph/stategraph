type t = {
  created_at : string;
  created_by_name : string option; [@default None]
  expires_at : string option; [@default None]
  id : string;
  name : string;
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
