module Versions = struct
  type t = Sgs_api_components_registry_module_version.t list
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

type t = { versions : Versions.t } [@@deriving yojson { strict = false; meta = true }, show, eq]
