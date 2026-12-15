let is_unreserved c =
  (c >= 'A' && c <= 'Z')
  || (c >= 'a' && c <= 'z')
  || (c >= '0' && c <= '9')
  || c = '-' || c = '.' || c = '_' || c = '~'

let hex_value c =
  match c with
  | '0' .. '9' -> Some (Char.code c - 48)
  | 'a' .. 'f' -> Some (Char.code c - 87)
  | 'A' .. 'F' -> Some (Char.code c - 55)
  | _ -> None

let normalize s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i >= n then ()
    else if s.[i] = '%' && i + 2 < n then (
      match (hex_value s.[i + 1], hex_value s.[i + 2]) with
      | Some h, Some l ->
          let c = Char.chr ((h * 16) + l) in
          if is_unreserved c then Buffer.add_char b c
          else (
            Buffer.add_char b '%';
            Buffer.add_char b (Char.uppercase_ascii s.[i + 1]);
            Buffer.add_char b (Char.uppercase_ascii s.[i + 2]));
          go (i + 3)
      | _ ->
          Buffer.add_char b '%';
          go (i + 1))
    else (
      Buffer.add_char b s.[i];
      go (i + 1))
  in
  go 0;
  Buffer.contents b

let check s =
  if not (String.starts_with ~prefix:"/" s) then Error "must start with /"
  else
    (* The segments after the leading /; the last may be empty (a trailing
       /). *)
    let rec go = function
      | [] | [ "" ] -> Ok ()
      | "" :: _ -> Error "must not contain an empty segment (//)"
      | ("." | "..") :: _ -> Error "must not contain . or .. segments"
      | _ :: rest -> go rest
    in
    go (List.tl (String.split_on_char '/' s))

let validate_prefix s =
  if not (String.starts_with ~prefix:"/" s) then Error "must start with /"
  else if String.contains s '?' || String.contains s '#' then
    Error "must not contain ? or #"
  else
    let p = normalize s in
    Result.map (fun () -> p) (check p)

let has_prefix ~prefix path = String.starts_with ~prefix path
