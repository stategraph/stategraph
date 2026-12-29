module Releases = struct
  type t = Sgs_api_components_registry_module_release.t list
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

type t = { releases : Releases.t } [@@deriving yojson { strict = false; meta = true }, show, eq]
