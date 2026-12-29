type t = {
  created_at : string;
  namespace : string;
}
[@@deriving yojson { strict = false; meta = true }, show, eq]
