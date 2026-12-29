module Modules_ = struct
  type t = Sgs_api_components_registry_module_version_list.t list
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

type t = { modules : Modules_.t } [@@deriving yojson { strict = false; meta = true }, show, eq]
