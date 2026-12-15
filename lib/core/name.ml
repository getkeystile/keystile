let is_lower c = c >= 'a' && c <= 'z'
let is_upper c = c >= 'A' && c <= 'Z'
let is_digit c = c >= '0' && c <= '9'

let validate_slug s =
  let n = String.length s in
  if n < 3 || n > 64 then Error "must be 3 to 64 characters long"
  else if not (String.for_all (fun c -> is_lower c || is_digit c || c = '-') s)
  then Error "may only contain a-z, 0-9 and -"
  else if s.[0] = '-' || s.[n - 1] = '-' then
    Error "must not start or end with -"
  else Ok s

let validate_credential_key s =
  let n = String.length s in
  if n < 1 || n > 128 then Error "must be 1 to 128 characters long"
  else if not (is_upper s.[0]) then Error "must start with a letter A-Z"
  else if not (String.for_all (fun c -> is_upper c || is_digit c || c = '_') s)
  then Error "may only contain A-Z, 0-9 and _"
  else Ok s

let label_chars = "-_.:/@="

let validate_label s =
  let n = String.length s in
  if n < 1 || n > 64 then Error "must be 1 to 64 characters long"
  else if
    not
      (String.for_all
         (fun c ->
           is_lower c || is_upper c || is_digit c
           || String.contains label_chars c)
         s)
  then Error ("may only contain A-Z, a-z, 0-9 and " ^ label_chars)
  else Ok s
