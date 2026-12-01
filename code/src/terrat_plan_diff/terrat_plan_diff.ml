let is_marker = function
  | '+' | '-' | '~' -> true
  | _ -> false

(* The whitespace that the marker promotion may move. Terraform plan output is space-indented, but a
   tab-indented line is the same line, so the whole set is accepted. The set is spelled out here,
   because the [%s] class of [Lua_pattern] leaves out the vertical tab and the form feed. *)
let is_re_space = function
  | ' ' | '\t' | '\011' | '\012' | '\r' | '\n' -> true
  | _ -> false

(* The marker of [line] swaps with its leading whitespace run and comes to column 0, then a leading
   [~] becomes [!]. A line with no marker after its indentation is unchanged. *)
let transform_line line =
  let n = CCString.length line in
  let rec indent i = if i < n && is_re_space line.[i] then indent (i + 1) else i in
  let stop = indent 0 in
  let line =
    if stop > 0 && stop < n && is_marker line.[stop] then
      CCString.make 1 line.[stop]
      ^ CCString.sub line 0 stop
      ^ CCString.sub line (stop + 1) (n - stop - 1)
    else line
  in
  if CCString.length line > 0 && Char.equal line.[0] '~' then
    "!" ^ CCString.sub line 1 (CCString.length line - 1)
  else line

let transform plan_text =
  plan_text |> CCString.split_on_char '\n' |> CCList.map transform_line |> CCString.concat "\n"
