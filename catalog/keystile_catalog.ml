open Keystile_core

type entry = { title : string; docs_url : string; service : Service.t }

let max_entries = 30
let ( let* ) = Result.bind

let rec all_ok f = function
  | [] -> Ok []
  | x :: rest ->
      let* y = f x in
      let* ys = all_ok f rest in
      Ok (y :: ys)

(* The rules of the catalog, beyond those of a service: a template is a
   static key in a fixed header on one exact host. *)
let check_entry e =
  let s = e.service in
  let fail m = Error (Printf.sprintf "%s: %s" s.name m) in
  if not (String.starts_with ~prefix:"https://" e.docs_url) then
    fail "docs_url must be an https:// URL"
  else if String.trim e.title = "" then fail "title is empty"
  else if not (Host_pattern.is_exact s.rule.host) then
    fail "the host must be exact"
  else if Option.is_some s.rule.port then fail "a template has no port"
  else if s.substitutions <> [] then fail "a template has no substitutions"
  else if Service.keys s = [] then fail "a template needs a credential"
  else if not s.enabled then fail "a template must be enabled"
  else Ok e

let entry_of_json j =
  match j with
  | `Assoc kvs ->
      let str k =
        match List.assoc_opt k kvs with
        | Some (`String s) -> Ok s
        | _ -> Error (Printf.sprintf "%s must be a string" k)
      in
      let* title = str "title" in
      let* docs_url = str "docs_url" in
      let rest =
        List.filter (fun (k, _) -> k <> "title" && k <> "docs_url") kvs
      in
      let* service =
        Result.map_error
          (fun m ->
            match List.assoc_opt "name" kvs with
            | Some (`String n) -> n ^ ": " ^ m
            | _ -> m)
          (Json.service_of_json (`Assoc rest))
      in
      check_entry { title; docs_url; service }
  | _ -> Error "an entry must be an object"

let parse s =
  let* j =
    try Ok (Yojson.Safe.from_string s)
    with Yojson.Json_error m -> Error ("not JSON: " ^ m)
  in
  let* entries =
    match j with
    | `List l -> all_ok entry_of_json l
    | _ -> Error "the catalog must be a list"
  in
  let names = List.map (fun e -> e.service.Service.name) entries in
  if List.length entries > max_entries then
    Error (Printf.sprintf "the catalog has more than %d entries" max_entries)
  else if List.length (List.sort_uniq compare names) <> List.length names then
    Error "two entries have the same name"
  else
    Ok
      (List.sort
         (fun a b -> compare a.service.Service.name b.service.Service.name)
         entries)

let all =
  match parse Catalog_json.json with
  | Ok l -> l
  | Error m -> failwith ("catalog/services.json: " ^ m)

let find name = List.find_opt (fun e -> e.service.Service.name = name) all

let to_json e =
  match Json.service_to_json e.service with
  | `Assoc kvs ->
      `Assoc
        ([ ("title", `String e.title); ("docs_url", `String e.docs_url) ] @ kvs)
  | j -> j
