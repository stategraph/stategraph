type t = {
  user : string;
  email : string;
  groups : string list option;
  avatar_url : string option;
  access_token : string;
  refresh_token : string option;
}
