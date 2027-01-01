type rule = {
  host : Host_pattern.t;
  port : int option;
  path_prefix : string option;
}

type t = {
  name : string;
  rule : rule;
  auth : Auth.t;
  substitutions : Substitution.t list;
  substitution_headers : string list;
  substitution_query_params : string list;
  enabled : bool;
}

let ( let* ) = Result.bind

(* RFC 9110 token characters. *)
let is_tchar c =
  (c >= 'A' && c <= 'Z')
  || (c >= 'a' && c <= 'z')
  || (c >= '0' && c <= '9')
  || String.contains "!#$%&'*+-.^_`|~" c

let rec no_duplicates ~what ~key = function
  | [] -> Ok ()
  | x :: rest ->
      if List.exists (fun y -> key y = key x) rest then
        Error (Printf.sprintf "%s %s is listed twice" what x)
      else no_duplicates ~what ~key rest

let rec all_ok f = function
  | [] -> Ok ()
  | x :: rest ->
      let* () = f x in
      all_ok f rest

let validate_header_names names =
  let* () =
    all_ok
      (fun n ->
        if n = "" || not (String.for_all is_tchar n) then
          Error (Printf.sprintf "%S is not a header name" n)
        else Ok ())
      names
  in
  no_duplicates ~what:"the header" ~key:String.lowercase_ascii names

(* Characters that would end a parameter's name in a query, or that a server
   would decode, are refused: names are compared as sent. *)
let is_param_char c = c > ' ' && c < '\x7f' && not (String.contains "&;=#%+?" c)

let validate_query_param_names names =
  let* () =
    all_ok
      (fun n ->
        if n = "" || not (String.for_all is_param_char n) then
          Error (Printf.sprintf "%S is not a query parameter name" n)
        else Ok ())
      names
  in
  no_duplicates ~what:"the query parameter" ~key:Fun.id names

let make ~name ~host ?port ?path_prefix ~auth ?(substitutions = [])
    ?(substitution_headers = []) ?(substitution_query_params = [])
    ?(enabled = true) () =
  let* name = Name.validate_slug name in
  let* host = Host_pattern.of_string host in
  let* port =
    match port with
    | Some p when p < 1 || p > 65535 -> Error "port must be 1 to 65535"
    | p -> Ok p
  in
  let* path_prefix =
    match path_prefix with
    | None -> Ok None
    | Some p -> Result.map Option.some (Path.validate_prefix p)
  in
  let* auth = Auth.validate auth in
  let* () = validate_header_names substitution_headers in
  let* () = validate_query_param_names substitution_query_params in
  let placeholders =
    List.map (fun (s : Substitution.t) -> s.placeholder) substitutions
  in
  if
    List.length (List.sort_uniq compare placeholders)
    <> List.length placeholders
  then Error "two substitutions have the same placeholder"
  else
    Ok
      {
        name;
        rule = { host; port; path_prefix };
        auth;
        substitutions;
        substitution_headers;
        substitution_query_params;
        enabled;
      }

(* What make returned when the service was written: nothing is checked again,
   so that a stricter check in a later version cannot make a stored service
   unreadable (ADR 042). Only the host pattern is parsed, and the path prefix
   is normalized, as requests are: a prefix that an older version stored
   unnormalized (/%61dmin) still matches what it matched (/admin), and one
   with a stray % is kept as it is, so that a request it would match is
   refused with 400. Normalizing is idempotent, so this checks nothing. *)
let of_stored ~name ~host ?port ?path_prefix ~auth ?(substitutions = [])
    ?(substitution_headers = []) ?(substitution_query_params = [])
    ?(enabled = true) () =
  let* host = Host_pattern.of_string host in
  let path_prefix = Option.map Path.normalize path_prefix in
  Ok
    {
      name;
      rule = { host; port; path_prefix };
      auth;
      substitutions;
      substitution_headers;
      substitution_query_params;
      enabled;
    }

let keys t =
  List.fold_left
    (fun acc k -> if List.mem k acc then acc else acc @ [ k ])
    (Auth.keys t.auth)
    (List.map (fun (s : Substitution.t) -> s.key) t.substitutions)

let same_rule a b =
  Host_pattern.equal a.rule.host b.rule.host
  && a.rule.port = b.rule.port
  && a.rule.path_prefix = b.rule.path_prefix

type scheme = Http | Https
type request = { scheme : scheme; host : string; port : int; path : string }

let https_port = 443

(* Without a port, or with 443, a service is for HTTPS on 443 only, so that a
   credential never goes out in plain HTTP unless the owner sets another
   port. *)
let matches_host t ~scheme ~host ~port =
  Host_pattern.matches t.rule.host host
  &&
  let p = Option.value t.rule.port ~default:https_port in
  p = port && (scheme = Https || p <> https_port)

let same_port a b =
  let port t = Option.value t.rule.port ~default:https_port in
  port a = port b

let matches t (r : request) =
  matches_host t ~scheme:r.scheme ~host:r.host ~port:r.port
  &&
  match t.rule.path_prefix with
  | None -> true
  | Some prefix -> Path.has_prefix ~prefix r.path

let specificity t =
  ( (if Host_pattern.is_exact t.rule.host then 1 else 0),
    (if Option.is_some t.rule.port then 1 else 0),
    Option.fold ~none:0 ~some:String.length t.rule.path_prefix )

let compare_specificity a b = compare (specificity a) (specificity b)

let map_prefix f t =
  let path_prefix = Option.map f t.rule.path_prefix in
  { t with rule = { t.rule with path_prefix } }

let matches_decoded t r = matches (map_prefix Path.decoded t) r
let with_slashes = map_prefix (fun p -> Path.(with_slashes (decoded p)))
let compare_decoded a b = compare_specificity (with_slashes a) (with_slashes b)
