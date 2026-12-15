type warning =
  | New_host of { key : string; used_by : (string * string) list }
  | Covers of string list
  | Moves of { host : string * string; port : int option * int option }
  | Opens_without_auth
  | Sends_differently of string list

let host s = Host_pattern.to_string s.Service.rule.host

let destination (s : Service.t) =
  host s
  ^ Option.fold ~none:"" ~some:(Printf.sprintf ":%d") s.rule.port
  ^ Option.value s.rule.path_prefix ~default:""

(* Whether some request could match both rules. A rule without a port matches
   HTTPS on 443 only. *)
let overlap (a : Service.t) (b : Service.t) =
  let hosts =
    match (a.rule.host, b.rule.host) with
    | Host_pattern.Exact x, Host_pattern.Exact y -> x = y
    | Exact x, (Wildcard _ as w) | (Wildcard _ as w), Exact x ->
        Host_pattern.matches w x
    | Wildcard x, Wildcard y -> x = y
  in
  let ports =
    match (a.rule.port, b.rule.port) with
    | None, None -> true
    | Some p, None | None, Some p -> p = 443
    | Some p, Some q -> p = q
  in
  let paths =
    match (a.rule.path_prefix, b.rule.path_prefix) with
    | None, _ | _, None -> true
    | Some p, Some q ->
        Path.has_prefix ~prefix:p q || Path.has_prefix ~prefix:q p
  in
  hosts && ports && paths

let warnings ~policy ~existing ~keys (s : Service.t) =
  let others = List.filter (fun (e : Service.t) -> e.name <> s.name) existing in
  let current =
    List.find_opt (fun (e : Service.t) -> e.name = s.name) existing
  in
  let new_host =
    List.filter_map
      (fun key ->
        if not (List.mem key keys) then None
        else
          let used_by =
            List.filter_map
              (fun (e : Service.t) ->
                if List.mem key (Service.keys e) then
                  Some (e.name, destination e)
                else None)
              existing
          in
          (* Whether every request that [s] matches, [e] matches too: the
             same port (a rule without one is HTTPS on 443 only, so it cannot
             stand for [Some 443]), and a path inside [e]'s. *)
          let reaches (e : Service.t) =
            List.mem key (Service.keys e)
            && (match (e.rule.host, s.rule.host) with
              | (Wildcard _ as w), Exact h -> Host_pattern.matches w h
              | a, b -> Host_pattern.equal a b)
            && e.rule.port = s.rule.port
            &&
            match (e.rule.path_prefix, s.rule.path_prefix) with
            | None, _ -> true
            | Some p, Some q -> Path.has_prefix ~prefix:p q
            | Some _, None -> false
          in
          if List.exists reaches existing then None
          else Some (New_host { key; used_by }))
      (Service.keys s)
  in
  let covers =
    match
      List.filter_map
        (fun (e : Service.t) ->
          if overlap s e && Service.compare_specificity s e > 0 then Some e.name
          else None)
        others
    with
    | [] -> []
    | l -> [ Covers l ]
  in
  let moves =
    match current with
    | Some e when host e <> host s || e.rule.port <> s.rule.port ->
        [ Moves { host = (host e, host s); port = (e.rule.port, s.rule.port) } ]
    | _ -> []
  in
  let without_auth =
    match policy with
    | Decision.Deny when Service.keys s = [] -> [ Opens_without_auth ]
    | _ -> []
  in
  let sends_differently =
    match current with
    | Some e when s.auth <> e.auth -> (
        match
          List.sort_uniq compare
            (List.filter
               (fun k -> List.mem k keys)
               (Auth.keys e.auth @ Auth.keys s.auth))
        with
        | [] -> []
        | l -> [ Sends_differently l ])
    | _ -> []
  in
  new_host @ covers @ moves @ without_auth @ sends_differently

(* The public suffixes of two labels that are common enough to matter here,
   without a copy of the Public Suffix List: a second-level label of a
   country's domain (co.uk, com.au, ne.jp). *)
let second_level = [ "ac"; "co"; "com"; "edu"; "gov"; "ne"; "net"; "or"; "org" ]

let split_registrable h =
  let labels = String.split_on_char '.' h in
  let n = List.length labels in
  let is_ip =
    List.for_all
      (fun l -> l <> "" && String.for_all (fun c -> c >= '0' && c <= '9') l)
      labels
  in
  if is_ip || n <= 2 then ("", h)
  else
    let tld = List.nth labels (n - 1) and sld = List.nth labels (n - 2) in
    let keep =
      if String.length tld = 2 && List.mem sld second_level && n > 3 then 3
      else if String.length tld = 2 && List.mem sld second_level then n
      else 2
    in
    let prefix = List.filteri (fun i _ -> i < n - keep) labels in
    let rest = List.filteri (fun i _ -> i >= n - keep) labels in
    ( (match prefix with [] -> "" | l -> String.concat "." l ^ "."),
      String.concat "." rest )
