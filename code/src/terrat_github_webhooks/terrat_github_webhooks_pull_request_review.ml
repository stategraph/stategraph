type t = { state : string } [@@deriving yojson { strict = false; meta = true }, make, show, eq]
