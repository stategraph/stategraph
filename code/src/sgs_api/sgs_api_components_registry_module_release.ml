type t = {
  commit_sha : string;
  first_seen_at : string;
  tag : string;
  tag_deleted_at : string option; [@default None]
  tag_moved_at : string option; [@default None]
  version : string;
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
