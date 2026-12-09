let to_list first second =
  match (first, second) with
  | None, None -> []
  | Some first, None -> [ first ]
  | None, Some second -> [ second ]
  | Some first, Some second -> [ first; second ]
