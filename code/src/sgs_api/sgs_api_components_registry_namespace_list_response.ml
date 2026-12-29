module Namespaces = struct
  type t = Sgs_api_components_registry_namespace.t list
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

type t = { namespaces : Namespaces.t } [@@deriving yojson { strict = false; meta = true }, show, eq]
