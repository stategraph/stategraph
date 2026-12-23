type t = {
  created_at : string;
  created_by : string;
  created_by_name : string option; [@default None]
  group_id : string;
  id : string;
  reason : string option; [@default None]
  unfrozen_at : string option; [@default None]
  unfrozen_by : string option; [@default None]
  unfrozen_by_name : string option; [@default None]
  workspace : string option; [@default None]
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
