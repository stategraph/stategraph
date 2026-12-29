type t = { modules_v1 : string [@key "modules.v1"] }
[@@deriving yojson { strict = false; meta = true }, show, eq]
