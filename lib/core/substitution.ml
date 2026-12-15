type surface = Query | Header | Body
type t = { key : string; placeholder : string; surfaces : surface list }

let is_alnum c =
  (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')

let is_unreserved c = is_alnum c || c = '-' || c = '.' || c = '_' || c = '~'

let contains_sub ~sub s =
  let n = String.length s and m = String.length sub in
  let rec go i = i + m <= n && (String.sub s i m = sub || go (i + 1)) in
  m > 0 && go 0

let validate_placeholder p =
  if String.length p < 4 then Error "a placeholder needs at least 4 characters"
  else if not (String.for_all is_unreserved p) then
    Error "a placeholder may only contain A-Z, a-z, 0-9, -, ., _ and ~"
  else if
    not
      (contains_sub ~sub:"__" p
      || String.exists (fun c -> not (is_alnum c || c = '_')) p)
  then Error "a placeholder must contain __, -, . or ~, so that it stands out"
  else if not (String.exists is_alnum p) then
    Error "a placeholder needs a letter or a digit"
  else Ok p

let make ~key ~placeholder ?(surfaces = [ Header ]) () =
  match
    (Name.validate_credential_key key, validate_placeholder placeholder)
  with
  | Error e, _ | _, Error e -> Error e
  | Ok key, Ok placeholder ->
      if surfaces = [] then Error "a substitution needs at least one surface"
      else Ok { key; placeholder; surfaces = List.sort_uniq compare surfaces }

let surface_of_string = function
  | "path" ->
      Error
        "path is not a place for substitutions: a server can show its path \
         back, for example in a 404"
  | "query" -> Ok Query
  | "header" -> Ok Header
  | "body" -> Ok Body
  | s -> Error ("unknown surface: " ^ s)

let string_of_surface = function
  | Query -> "query"
  | Header -> "header"
  | Body -> "body"

let replace_all ~pattern ~by s =
  let n = String.length s and m = String.length pattern in
  if m = 0 then s
  else
    let b = Buffer.create n in
    let rec go i =
      if i > n - m then Buffer.add_substring b s i (n - i)
      else if String.sub s i m = pattern then (
        Buffer.add_string b by;
        go (i + m))
      else (
        Buffer.add_char b s.[i];
        go (i + 1))
    in
    go 0;
    Buffer.contents b

let encode ~space s =
  let b = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      if is_unreserved c then Buffer.add_char b c
      else if c = ' ' && space then Buffer.add_char b '+'
      else Buffer.add_string b (Printf.sprintf "%%%02X" (Char.code c)))
    s;
  Buffer.contents b

let percent_encode = encode ~space:false
let form_encode = encode ~space:true

let json_escape s =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c when Char.code c < 0x20 || c = '\x7f' ->
          Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

type body_kind = Form | Json | Raw | Skip

let body_kind ~content_type ~content_encoding =
  let encoded =
    match content_encoding with
    | None -> false
    | Some e -> String.lowercase_ascii (String.trim e) <> "identity"
  in
  if encoded then Skip
  else
    let media =
      match content_type with
      | None -> ""
      | Some ct -> (
          match String.split_on_char ';' ct with
          | m :: _ -> String.lowercase_ascii (String.trim m)
          | [] -> "")
    in
    if media = "application/x-www-form-urlencoded" then Form
    else if media = "application/json" || String.ends_with ~suffix:"+json" media
    then Json
    else if String.starts_with ~prefix:"multipart/" media then Skip
    else Raw

(* One pass, left to right, taking the longest placeholder that starts at each
   position: a value put in is never searched again, and of two placeholders
   where one starts the other, the longer wins. *)
let replace subs encode value s =
  if subs = [] then s
  else
    let n = String.length s in
    let at i sub =
      let m = String.length sub.placeholder in
      i + m <= n && String.sub s i m = sub.placeholder
    in
    let b = Buffer.create n in
    let rec go i =
      if i < n then
        let longest =
          List.fold_left
            (fun best sub ->
              if not (at i sub) then best
              else
                match best with
                | Some b
                  when String.length b.placeholder
                       >= String.length sub.placeholder ->
                    best
                | _ -> Some sub)
            None subs
        in
        match longest with
        | Some sub ->
            Buffer.add_string b (encode (value sub.key));
            go (i + String.length sub.placeholder)
        | None ->
            Buffer.add_char b s.[i];
            go (i + 1)
    in
    go 0;
    Buffer.contents b

let in_surface surface subs =
  List.filter (fun sub -> List.mem surface sub.surfaces) subs

let has_placeholder subs s =
  List.exists (fun sub -> contains_sub ~sub:sub.placeholder s) subs

(* Whether a placeholder of [subs] is left in [s] once the placeholders of
   [replaced] are taken out. *)
let leaves subs ~replaced s =
  has_placeholder subs (replace replaced (fun _ -> "") Fun.id s)

type error = Not_allowed of string | Bad_value of string

let check_path subs path =
  if has_placeholder subs path then
    Error
      (Not_allowed
         "the path has a placeholder; placeholders are never replaced in the \
          path")
  else Ok ()

let is_separator c = c = '&'

let apply_query subs ~names value q =
  let replaced = in_surface Query subs in
  (* Split into parameters at [&], keeping the separators. Some servers also
     split at [;] and others do not, so a parameter with a placeholder and a
     [;] is refused: either kind of server could read the value as another
     parameter's. *)
  let n = String.length q in
  let rec params i j acc =
    if j = n then List.rev (String.sub q i (j - i) :: acc)
    else if is_separator q.[j] then
      params (j + 1) (j + 1)
        (String.make 1 q.[j] :: String.sub q i (j - i) :: acc)
    else params i (j + 1) acc
  in
  let parts = params 0 0 [] in
  let one part =
    if String.length part = 1 && is_separator part.[0] then Ok part
    else if String.contains part ';' && has_placeholder subs part then
      Error
        (Not_allowed
           "a query parameter has a placeholder and a semicolon, which servers \
            split differently")
    else
      let name, rest =
        match String.index_opt part '=' with
        | Some i ->
            ( String.sub part 0 i,
              Some (String.sub part i (String.length part - i)) )
        | None -> (part, None)
      in
      match rest with
      | Some rest when List.mem name names ->
          if leaves subs ~replaced rest then
            Error
              (Not_allowed
                 (Printf.sprintf
                    "the query parameter %s has a placeholder that is not \
                     replaced in the query"
                    name))
          else Ok (name ^ replace replaced percent_encode value rest)
      | _ ->
          if has_placeholder subs part then
            Error
              (Not_allowed
                 "the query has a placeholder outside the parameters that the \
                  service allows for substitutions")
          else Ok part
  in
  let rec all acc = function
    | [] -> Ok (String.concat "" (List.rev acc))
    | p :: rest -> (
        match one p with Ok p -> all (p :: acc) rest | Error e -> Error e)
  in
  all [] parts

let apply_header subs ~names value ~name v =
  let allowed =
    List.exists
      (fun n -> String.lowercase_ascii n = String.lowercase_ascii name)
      names
  in
  let replaced = if allowed then in_surface Header subs else [] in
  if leaves subs ~replaced v then
    Error
      (Not_allowed
         (if allowed then
            Printf.sprintf
              "the header %s has a placeholder that is not replaced in headers"
              name
          else
            Printf.sprintf
              "the header %s has a placeholder, and the service does not allow \
               substitutions in it"
              name))
  else
    let r = replace replaced Fun.id value v in
    if String.exists (fun c -> c = '\r' || c = '\n' || c = '\000') r then
      Error
        (Bad_value
           "a credential value contains CR, LF or NUL and cannot go in a header")
    else Ok r

let apply_body subs value kind s =
  let subs = in_surface Body subs in
  match kind with
  | Skip -> s
  | Form -> replace subs form_encode value s
  | Json -> replace subs json_escape value s
  | Raw -> replace subs Fun.id value s
