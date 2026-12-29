let is_whitespace = function
  | ' ' | '\t' | '\n' | '\r' -> true
  | _ -> false

let is_digit = function
  | '0' .. '9' -> true
  | _ -> false

let is_alphanum = function
  | '0' .. '9' | 'a' .. 'z' | 'A' .. 'Z' -> true
  | _ -> false

let is_non_empty s = not (CCString.is_empty s)

let take_words ~max_nb_words s =
  if max_nb_words <= 0 then []
  else
    let len = CCString.length s in
    let rec skip_ws i = if i >= len || not (is_whitespace s.[i]) then i else skip_ws (i + 1) in
    let rec find_ws i = if i >= len || is_whitespace s.[i] then i else find_ws (i + 1) in
    let rec collect acc count i =
      if count >= max_nb_words then List.rev acc
      else
        let start = skip_ws i in
        if start >= len then List.rev acc
        else
          let stop = find_ws start in
          collect (CCString.sub s start (stop - start) :: acc) (count + 1) stop
    in
    collect [] 0 0

let words = take_words ~max_nb_words:Int.max_int

let separated ~by s =
  CCList.filter_map
    (fun v ->
      match CCString.trim v with
      | "" -> None
      | v -> Some v)
    (CCString.split_on_char by s)

module Substitute = struct
  type err =
    [ `Missing_env_var_err of string
    | `Invalid_placeholder_err of string
    | `Cyclic_substitution_err of string
    | `Too_many_substitutions_err of string
    ]
  [@@deriving show]

  let is_ident_start = function
    | 'a' .. 'z' | 'A' .. 'Z' | '_' -> true
    | _ -> false

  let is_ident_char = function
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true
    | _ -> false

  let is_ident s =
    (not (CCString.equal s "")) && is_ident_start s.[0] && CCString.for_all is_ident_char s

  let invalid_placeholder ~strict s dollar =
    if strict then
      Error (`Invalid_placeholder_err (CCString.sub s dollar (CCString.length s - dollar)))
    else Ok (dollar + 1, "$")

  let resolve_name ~strict s env ~dollar ~stop name =
    match Sln_map.String.find_opt name env with
    | Some value -> Ok (stop, value)
    | None when strict -> Error (`Missing_env_var_err name)
    | None -> Ok (stop, CCString.sub s dollar (stop - dollar))

  let braced_placeholder ~strict s env dollar =
    match CCString.index_from_opt s (dollar + 2) '}' with
    | Some close ->
        let name = CCString.sub s (dollar + 2) (close - dollar - 2) in
        if is_ident name then resolve_name ~strict s env ~dollar ~stop:(close + 1) name
        else invalid_placeholder ~strict s dollar
    | None -> invalid_placeholder ~strict s dollar

  let bare_placeholder ~strict s env dollar =
    let n = CCString.length s in
    let rec find_stop at = if at < n && is_ident_char s.[at] then find_stop (at + 1) else at in
    let stop = find_stop (dollar + 2) in
    let name = CCString.sub s (dollar + 1) (stop - dollar - 1) in
    resolve_name ~strict s env ~dollar ~stop name

  let placeholder ~strict s env dollar =
    let n = CCString.length s in
    if dollar + 1 >= n then invalid_placeholder ~strict s dollar
    else
      match s.[dollar + 1] with
      | '$' -> Ok (dollar + 2, "$")
      | 'a' .. 'z' | 'A' .. 'Z' | '_' -> bare_placeholder ~strict s env dollar
      | '{' when dollar + 2 < n -> braced_placeholder ~strict s env dollar
      | _ -> invalid_placeholder ~strict s dollar

  let substitute_once ~strict s env =
    let open CCResult.Infix in
    let n = CCString.length s in
    let finish acc = Ok (CCString.concat "" (CCList.rev acc)) in
    let rec go index acc =
      if index >= n then finish acc
      else
        match CCString.index_from_opt s index '$' with
        | None -> finish (CCString.sub s index (n - index) :: acc)
        | Some dollar ->
            let prefix = CCString.sub s index (dollar - index) in
            placeholder ~strict s env dollar
            >>= fun (next, value) -> go next (value :: prefix :: acc)
    in
    go 0 []

  let replace_vars ?(strict = true) s env =
    let rec fixpoint passes seen current =
      if CCList.exists (CCString.equal current) seen then Error (`Cyclic_substitution_err current)
      else if passes >= 1000 then Error (`Too_many_substitutions_err current)
      else
        match substitute_once ~strict current env with
        | Ok next when CCString.equal next current -> Ok next
        | Ok next -> fixpoint (passes + 1) (current :: seen) next
        | Error _ as err -> err
    in
    fixpoint 0 [] s
end
