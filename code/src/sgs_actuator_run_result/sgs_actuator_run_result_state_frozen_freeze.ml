type t = {
  created_at : string;
  created_by : string;
  created_by_name : string option; [@default None]
  group_id : string;
  id : string;
  reason : string option; [@default None]
  state_name : string;
  state_workspace : string;
  workspace : string option; [@default None]
}
[@@deriving yojson { strict = false; meta = true }, make, show, eq]
