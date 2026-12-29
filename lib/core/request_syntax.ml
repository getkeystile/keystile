let is_tchar = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> true
  | '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_' | '`'
  | '|' | '~' ->
      true
  | _ -> false

let is_token s = s <> "" && String.for_all is_tchar s
let is_ctl c = Char.code c < 0x20 || Char.code c = 0x7f
let is_ctl_or_space c = is_ctl c || c = ' '

let check_method m =
  if is_token m then Ok () else Error "the method is not a token"

let check_target t =
  let path =
    match String.index_opt t '?' with Some i -> String.sub t 0 i | None -> t
  in
  if String.exists is_ctl_or_space t then
    Error "the target has a control character or a space"
  else if String.contains path '\\' then
    Error "the path has a backslash; write it as %5C"
  else if String.contains path '#' then
    Error "the path has a #; write it as %23"
  else Ok ()

let check_header (name, value) =
  if not (is_token name) then Error "a header name is not a token"
  else if String.exists (fun c -> is_ctl c && c <> '\t') value then
    Error (Printf.sprintf "header %s has a control character" name)
  else Ok ()

let check ~meth ~target ~headers =
  let ( let* ) = Result.bind in
  let* () = check_method meth in
  let* () = check_target target in
  List.fold_left
    (fun acc h -> Result.bind acc (fun () -> check_header h))
    (Ok ()) headers

let escape s =
  if not (String.exists is_ctl_or_space s) then s
  else
    String.concat ""
      (List.map
         (fun c ->
           if is_ctl_or_space c then Printf.sprintf "%%%02X" (Char.code c)
           else String.make 1 c)
         (List.of_seq (String.to_seq s)))
