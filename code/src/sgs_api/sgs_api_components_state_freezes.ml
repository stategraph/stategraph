module Freezes = struct
  type t = Sgs_api_components_state_freeze.t list
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

type t = { freezes : Freezes.t } [@@deriving yojson { strict = false; meta = true }, show, eq]
