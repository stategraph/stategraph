type t = {
  default_groups_grace_hours : int;
  default_groups_ttl_minutes : int;
  groups_grace_configured : bool;
  groups_grace_hours : int option; [@default None]
  groups_ttl_configured : bool;
  groups_ttl_minutes : int option; [@default None]
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
