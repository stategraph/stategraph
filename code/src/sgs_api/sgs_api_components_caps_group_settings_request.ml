type t = {
  groups_grace_hours : int option; [@default None]
  groups_ttl_minutes : int option; [@default None]
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
