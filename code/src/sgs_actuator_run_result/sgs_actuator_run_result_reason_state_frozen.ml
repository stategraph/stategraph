module Freezes = struct
  type t = Sgs_actuator_run_result_state_frozen_freeze.t list
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

module Kind = struct
  let t_of_yojson = function
    | `String "state_frozen" -> Ok `State_frozen
    | json -> Error ("Unknown value: " ^ Yojson.Safe.pretty_to_string json)

  let t_to_yojson = function
    | `State_frozen -> `String "state_frozen"

  type t = ([ `State_frozen ][@of_yojson t_of_yojson] [@to_yojson t_to_yojson])
  [@@deriving yojson { strict = false; meta = true }, show, eq]
end

type t = {
  freezes : Freezes.t;
  kind : Kind.t;
}
[@@deriving yojson { strict = false; meta = true }, make, show, eq]
