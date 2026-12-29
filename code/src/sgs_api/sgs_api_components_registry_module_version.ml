type t = { version : string } [@@deriving yojson { strict = false; meta = true }, show, eq]
