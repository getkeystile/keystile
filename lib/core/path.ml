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

let is_hex c = Option.is_some (hex_value c)

(* RFC 3986, section 2.1: pct-encoded = "%" HEXDIG HEXDIG. *)
let well_formed s =
  let n = String.length s in
  let rec go i =
    if i >= n then true
    else if s.[i] = '%' then
      i + 2 < n && is_hex s.[i + 1] && is_hex s.[i + 2] && go (i + 3)
    else go (i + 1)
  in
  go 0

let decode ~keep s =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let rec go i =
    if i >= n then ()
    else if s.[i] = '%' then (
      (* [well_formed] holds: two hex digits follow. *)
      let h = Option.get (hex_value s.[i + 1])
      and l = Option.get (hex_value s.[i + 2]) in
      let c = Char.chr ((h * 16) + l) in
      if not (keep c) then Buffer.add_char b c
      else (
        Buffer.add_char b '%';
        Buffer.add_char b (Char.uppercase_ascii s.[i + 1]);
        Buffer.add_char b (Char.uppercase_ascii s.[i + 2]));
      go (i + 3))
    else (
      Buffer.add_char b s.[i];
      go (i + 1))
  in
  go 0;
  Buffer.contents b

(* A malformed path is left as it is, for check to refuse: decoding the
   percent-encodings around a stray % could make a new one (%7%41 gives %7A),
   and normalizing again would change the path. *)
let normalize s =
  if well_formed s then decode ~keep:(fun c -> not (is_unreserved c)) s else s

(* %25 stays, so that what is decoded is not decoded again. *)
let decoded s =
  if well_formed s then
    decode ~keep:(function '%' | '/' | '\\' -> true | _ -> false) s
  else s

(* A segment before its path parameters: servers such as Tomcat remove
   [;...] from each segment before they resolve . and .. *)
let without_parameters seg =
  match String.index_opt seg ';' with
  | Some i -> String.sub seg 0 i
  | None -> seg

(* In a normalized path, the hex digits are in upper case. *)
let with_slashes s =
  let b = Buffer.create (String.length s) in
  let slash () =
    let n = Buffer.length b in
    if n = 0 || Buffer.nth b (n - 1) <> '/' then Buffer.add_char b '/'
  in
  let n = String.length s in
  let rec go i =
    if i < n then
      match s.[i] with
      | '/' ->
          slash ();
          go (i + 1)
      | '%'
        when i + 2 < n
             &&
             let c = String.sub s (i + 1) 2 in
             c = "2F" || c = "5C" ->
          slash ();
          go (i + 3)
      | c ->
          Buffer.add_char b c;
          go (i + 1)
  in
  go 0;
  Buffer.contents b

let is_dots seg =
  match without_parameters seg with "." | ".." -> true | _ -> false

let check s =
  if not (String.starts_with ~prefix:"/" s) then Error "must start with /"
  else if not (well_formed s) then
    Error "must not contain a % that is not followed by two hex digits"
  else
    (* The segments after the leading /; the last may be empty (a trailing
       /). *)
    let rec go = function
      | [] | [ "" ] -> Ok ()
      | "" :: _ -> Error "must not contain an empty segment (//)"
      | seg :: _ when is_dots seg -> Error "must not contain . or .. segments"
      | seg :: _
        when List.exists is_dots (String.split_on_char '/' (with_slashes seg))
        ->
          Error "must not contain . or .. next to %2F or %5C"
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

let is_valid_prefix s = validate_prefix s = Ok s
let has_prefix ~prefix path = String.starts_with ~prefix path
