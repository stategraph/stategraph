type t = {
  expires_in_days : int option; [@default None]
  name : string;
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
