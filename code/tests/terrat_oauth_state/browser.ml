let cookie_name = "__Host-terrat_oauth"

let ctx ?cookie () =
  let headers =
    CCOption.map_or ~default:[] (fun value -> [ ("cookie", cookie_name ^ "=" ^ value) ]) cookie
  in
  Brtl_ctx.set_body
    ""
    (Brtl_ctx.create
       "127.0.0.1"
       (Cohttp.Request.make
          ~headers:(Cohttp.Header.of_list headers)
          (Uri.of_string "https://app.example.com/callback")))

module Answer = struct
  type t = {
    location : Uri.t option;
    set_cookies : string list;
    status : int;
  }

  let of_ctx ctx =
    let rspnc = Brtl_ctx.response ctx in
    let headers = Brtl_rspnc.headers rspnc in
    {
      location = CCOption.map Uri.of_string (Cohttp.Header.get headers "location");
      set_cookies = Cohttp.Header.get_multi headers "set-cookie";
      status = Cohttp.Code.code_of_status (Brtl_rspnc.status rspnc);
    }
end

module Started = struct
  type t = {
    cookie : string;
    location : Uri.t;
    state : string;
  }

  let of_answer answer =
    let location = Oth.Assert.some answer.Answer.location in
    let set_cookie = Oth.Assert.List.length_one answer.Answer.set_cookies in
    let cookie =
      CCString.chop_prefix
        ~pre:(cookie_name ^ "=")
        (CCList.hd (CCString.split_on_char ';' set_cookie))
    in
    {
      cookie = Oth.Assert.some cookie;
      location;
      state = Oth.Assert.some (Uri.get_query_param location "state");
    }
end
