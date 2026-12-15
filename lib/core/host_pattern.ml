type t = Exact of string | Wildcard of string

let is_label_char c =
  (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-'

let valid_label l =
  let n = String.length l in
  n >= 1 && n <= 63
  && String.for_all is_label_char l
  && l.[0] <> '-'
  && l.[n - 1] <> '-'

let is_ipv4 s =
  match String.split_on_char '.' s with
  | [ _; _; _; _ ] as parts ->
      List.for_all
        (fun p ->
          let n = String.length p in
          n >= 1 && n <= 3
          && String.for_all (fun c -> c >= '0' && c <= '9') p
          && (n = 1 || p.[0] <> '0')
          && int_of_string p <= 255)
        parts
  | _ -> false

let normalize_host s =
  let s = String.lowercase_ascii s in
  let n = String.length s in
  if n = 0 then Error "empty host"
  else if n > 253 then Error "host is longer than 253 characters"
  else if String.exists (fun c -> Char.code c >= 128) s then
    Error "host names that are not ASCII are not supported yet"
  else if String.contains s ':' then Error "IPv6 addresses are not supported"
  else if is_ipv4 s then Ok s
  else if List.for_all valid_label (String.split_on_char '.' s) then Ok s
  else Error ("not a valid host name: " ^ s)

let of_string s =
  if String.starts_with ~prefix:"*." s then
    let rest = String.sub s 2 (String.length s - 2) in
    match normalize_host rest with
    | Error e -> Error e
    | Ok d when is_ipv4 d -> Error "a wildcard cannot cover an IP address"
    | Ok d when not (String.contains d '.') ->
        Error "a wildcard needs at least two labels after *."
    | Ok d -> Ok (Wildcard d)
  else if String.contains s '*' then
    Error "* is only allowed as the whole first label, as in *.example.com"
  else Result.map (fun h -> Exact h) (normalize_host s)

let to_string = function Exact h -> h | Wildcard d -> "*." ^ d
let equal a b = a = b
let is_exact = function Exact _ -> true | Wildcard _ -> false

let matches p host =
  match p with
  | Exact h -> String.equal h host
  | Wildcard d -> (
      let suffix = "." ^ d in
      String.ends_with ~suffix host
      &&
      let label =
        String.sub host 0 (String.length host - String.length suffix)
      in
      match label with "" -> false | l -> not (String.contains l '.'))
