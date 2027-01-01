type warning =
  | New_host of { key : string; used_by : (string * string) list }
  | Covers of string list
  | Moves of { host : string * string; port : int option * int option }
  | Opens_without_auth
  | Sends_differently of string list
  | Opens_disabled of string list

let host s = Host_pattern.to_string s.Service.rule.host

let destination (s : Service.t) =
  host s
  ^ Option.fold ~none:"" ~some:(Printf.sprintf ":%d") s.rule.port
  ^ Option.value s.rule.path_prefix ~default:""

(* Whether some request could match both rules. *)
let overlap (a : Service.t) (b : Service.t) =
  let hosts =
    match (a.rule.host, b.rule.host) with
    | Host_pattern.Exact x, Host_pattern.Exact y -> x = y
    | Exact x, (Wildcard _ as w) | (Wildcard _ as w), Exact x ->
        Host_pattern.matches w x
    | Wildcard x, Wildcard y -> x = y
  in
  let paths =
    match (a.rule.path_prefix, b.rule.path_prefix) with
    | None, _ | _, None -> true
    | Some p, Some q ->
        Path.has_prefix ~prefix:p q || Path.has_prefix ~prefix:q p
  in
  hosts && Service.same_port a b && paths

(* Whether every request that [a] matches, [b] matches too. *)
let within (a : Service.t) (b : Service.t) =
  (match (b.rule.host, a.rule.host) with
    | (Wildcard _ as w), Exact h -> Host_pattern.matches w h
    | x, y -> Host_pattern.equal x y)
  && Service.same_port a b
  &&
  match (b.rule.path_prefix, a.rule.path_prefix) with
  | None, _ -> true
  | Some p, Some q -> Path.has_prefix ~prefix:p q
  | Some _, None -> false

let same_name (s : Service.t) =
  List.find_opt (fun (e : Service.t) -> e.name = s.name)

(* [enabled] are the vault's enabled services after the approval. *)
let service_warnings ~policy ~existing ~keys ~enabled (s : Service.t) =
  let others = List.filter (fun (e : Service.t) -> e.name <> s.name) existing in
  let current = same_name s existing in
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
          let reaches (e : Service.t) =
            List.mem key (Service.keys e) && within s e
          in
          if List.exists reaches existing then None
          else Some (New_host { key; used_by }))
      (Service.keys s)
  in
  let covered =
    List.filter
      (fun e -> overlap s e && Service.compare_specificity s e > 0)
      others
  in
  (* The disabled services whose requests the approval lets pass, with the
     prefixes read as Decision.decide reads those of disabled services. *)
  let read = Service.with_slashes in
  (* Whether [e], enabled after the approval, takes requests that [d] refuses
     now. The approval makes [d] into [d']. Decision.decide refuses what [d]
     matches as it is written (403), where /%2F wins over /, then what it
     matches once read (400). *)
  let opens d d' e =
    let wins form a b = Service.compare_specificity (form a) (form b) > 0 in
    let takes_now form (x : Service.t) =
      x.enabled && within e x && not (wins form d x)
    and still_refuses form = within d d' && wins form d' e in
    (not (wins read d' e))
    && List.exists
         (fun form ->
           overlap (form e) (form d)
           && (not (List.exists (takes_now form) existing))
           && not (still_refuses form))
         [ Fun.id; read ]
  in
  let opened =
    match current with
    | Some c when not c.enabled ->
        (* Approving keeps it disabled: only what it leaves can pass, and what
           an enabled service takes. *)
        if within (read c) (read s) && not (List.exists (opens c s) enabled)
        then []
        else [ c ]
    | _ ->
        List.filter
          (fun (d : Service.t) -> (not d.enabled) && opens d d s)
          others
  in
  let naming warning = function
    | [] -> []
    | l -> [ warning (List.map (fun (e : Service.t) -> e.name) l) ]
  in
  (* The port as it is written, not Service.same_port: a service that drops 443
     matches the same requests, but may lose them to another service. *)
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
  new_host
  @ naming (fun l -> Covers l) covered
  @ moves @ without_auth @ sends_differently
  @ naming (fun l -> Opens_disabled l) opened

let warnings ~policy ~existing ~keys services =
  (* Approving keeps a service enabled or disabled, and enables a new one. *)
  let enabled =
    List.filter
      (fun (e : Service.t) -> e.enabled && same_name e services = None)
      existing
    @ List.filter
        (fun s ->
          match same_name s existing with Some e -> e.enabled | None -> true)
        services
  in
  List.map
    (fun s -> (s, service_warnings ~policy ~existing ~keys ~enabled s))
    services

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
