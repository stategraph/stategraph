type t = {
  states : Sg_caps_wire_scope.t;
  tenant : string;
}
[@@deriving yojson { strict = false; meta = true }, make, show, eq]
