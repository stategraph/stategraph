type t = {
  created_at : string;
  git_scheme : string;
  id : string;
  last_sync_error : string option; [@default None]
  last_synced_at : string option; [@default None]
  name : string;
  namespace : string;
  repository : string;
  source : string;
  subdir : string;
  system : string;
  tag_prefix : string;
  vcs_provider : string;
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
