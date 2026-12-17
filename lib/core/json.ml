type t = Yojson.Safe.t

let ( let* ) = Result.bind
let field name = function `Assoc kvs -> List.assoc_opt name kvs | _ -> None
let obj = function `Assoc _ as j -> Ok j | _ -> Error "expected an object"

let only names = function
  | `Assoc kvs ->
      let rec check seen = function
        | [] -> Ok ()
        | (k, _) :: _ when not (List.mem k names) ->
            Error ("unknown field: " ^ k)
        | (k, _) :: _ when List.mem k seen -> Error ("duplicate field: " ^ k)
        | (k, _) :: rest -> check (k :: seen) rest
      in
      check [] kvs
  | _ -> Ok ()

let string_field name j =
  match field name j with
  | Some (`String s) -> Ok s
  | Some _ -> Error (Printf.sprintf "%s must be a string" name)
  | None -> Error (Printf.sprintf "%s is missing" name)

let opt_string_field name j =
  match field name j with
  | None | Some `Null -> Ok None
  | Some (`String s) -> Ok (Some s)
  | Some _ -> Error (Printf.sprintf "%s must be a string" name)

let all_ok l =
  List.fold_right
    (fun x acc ->
      let* acc = acc in
      let* x = x in
      Ok (x :: acc))
    l (Ok [])

let auth_to_json : Auth.t -> t = function
  | Bearer { token } ->
      `Assoc [ ("type", `String "bearer"); ("token", `String token) ]
  | Basic { username; password } ->
      `Assoc
        ([ ("type", `String "basic"); ("username", `String username) ]
        @ Option.fold ~none:[]
            ~some:(fun p -> [ ("password", `String p) ])
            password)
  | Api_key { key; header; prefix } ->
      `Assoc
        [
          ("type", `String "api_key");
          ("key", `String key);
          ("header", `String header);
          ("prefix", `String prefix);
        ]
  | Headers hs ->
      `Assoc
        [
          ("type", `String "headers");
          ( "headers",
            `Assoc
              (List.map (fun (h, t) -> (h, `String (Template.to_string t))) hs)
          );
        ]
  | No_auth -> `Assoc [ ("type", `String "none") ]

let auth_of_json j =
  let* j = obj j in
  let* ty = string_field "type" j in
  let fields names = only ("type" :: names) j in
  let* auth =
    match ty with
    | "bearer" ->
        let* () = fields [ "token" ] in
        let* token = string_field "token" j in
        Ok (Auth.Bearer { token })
    | "basic" ->
        let* () = fields [ "username"; "password" ] in
        let* username = string_field "username" j in
        let* password = opt_string_field "password" j in
        Ok (Auth.Basic { username; password })
    | "api_key" ->
        let* () = fields [ "key"; "header"; "prefix" ] in
        let* key = string_field "key" j in
        let* header =
          Result.map
            (Option.value ~default:"Authorization")
            (opt_string_field "header" j)
        in
        let* prefix =
          Result.map (Option.value ~default:"") (opt_string_field "prefix" j)
        in
        Ok (Auth.Api_key { key; header; prefix })
    | "headers" -> (
        let* () = fields [ "headers" ] in
        match field "headers" j with
        | Some (`Assoc hs) ->
            let* hs =
              all_ok
                (List.map
                   (fun (h, v) ->
                     match v with
                     | `String s ->
                         Result.map (fun t -> (h, t)) (Template.parse s)
                     | _ -> Error "header values must be strings")
                   hs)
            in
            Ok (Auth.Headers hs)
        | _ -> Error "headers must be an object")
    | "none" ->
        let* () = fields [] in
        Ok Auth.No_auth
    | t -> Error ("unknown auth type: " ^ t)
  in
  Auth.validate auth

let substitution_to_json (s : Substitution.t) : t =
  `Assoc
    [
      ("key", `String s.key);
      ("placeholder", `String s.placeholder);
      ( "in",
        `List
          (List.map
             (fun x -> `String (Substitution.string_of_surface x))
             s.surfaces) );
    ]

let substitutions_to_json l = `List (List.map substitution_to_json l)

let substitution_of_json j =
  let* j = obj j in
  let* () = only [ "key"; "placeholder"; "in" ] j in
  let* key = string_field "key" j in
  let* placeholder = string_field "placeholder" j in
  let* surfaces =
    match field "in" j with
    | None | Some `Null -> Ok None
    | Some (`List l) ->
        Result.map Option.some
          (all_ok
             (List.map
                (function
                  | `String s -> Substitution.surface_of_string s
                  | _ -> Error "in must be a list of strings")
                l))
    | Some _ -> Error "in must be a list"
  in
  Substitution.make ~key ~placeholder ?surfaces ()

let substitutions_of_json = function
  | `List l -> all_ok (List.map substitution_of_json l)
  | `Null -> Ok []
  | _ -> Error "substitutions must be a list"

let names_to_json l = `List (List.map (fun s -> `String s) l)

let names_of_json what = function
  | `Null -> Ok []
  | `List l ->
      all_ok
        (List.map
           (function
             | `String s -> Ok s
             | _ -> Error (Printf.sprintf "%s must be a list of strings" what))
           l)
  | _ -> Error (Printf.sprintf "%s must be a list" what)

let service_to_json (s : Service.t) : t =
  `Assoc
    [
      ("name", `String s.name);
      ("host", `String (Host_pattern.to_string s.rule.host));
      ("port", Option.fold ~none:`Null ~some:(fun p -> `Int p) s.rule.port);
      ( "path_prefix",
        Option.fold ~none:`Null ~some:(fun p -> `String p) s.rule.path_prefix );
      ("auth", auth_to_json s.auth);
      ("substitutions", substitutions_to_json s.substitutions);
      ("substitution_headers", names_to_json s.substitution_headers);
      ("substitution_query_params", names_to_json s.substitution_query_params);
      ("enabled", `Bool s.enabled);
    ]

let service_fields =
  [
    "name";
    "host";
    "port";
    "path_prefix";
    "auth";
    "substitutions";
    "substitution_headers";
    "substitution_query_params";
    "enabled";
  ]

let unnamed_target (s : Service.t) =
  List.find_map
    (fun (sub : Substitution.t) ->
      let unnamed surface names = List.mem surface sub.surfaces && names = [] in
      if unnamed Substitution.Header s.substitution_headers then
        Some (sub.key, Substitution.Header)
      else if unnamed Substitution.Query s.substitution_query_params then
        Some (sub.key, Substitution.Query)
      else None)
    s.substitutions

let unnamed_target_message key = function
  | Substitution.Header ->
      Printf.sprintf
        "the substitution %s replaces in headers: name them in \
         substitution_headers"
        key
  | Substitution.Query | Substitution.Body ->
      Printf.sprintf
        "the substitution %s replaces in the query: name the parameters in \
         substitution_query_params"
        key

(* The fields of a service, given to [make] or [of_stored]. *)
let read_service j
    (build :
      name:string ->
      host:string ->
      ?port:int ->
      ?path_prefix:string ->
      auth:Auth.t ->
      ?substitutions:Substitution.t list ->
      ?substitution_headers:string list ->
      ?substitution_query_params:string list ->
      ?enabled:bool ->
      unit ->
      (Service.t, string) result) =
  let* j = obj j in
  let* () = only service_fields j in
  let* name = string_field "name" j in
  let* host = string_field "host" j in
  let* port =
    match field "port" j with
    | None | Some `Null -> Ok None
    | Some (`Int p) -> Ok (Some p)
    | Some _ -> Error "port must be an integer"
  in
  let* path_prefix = opt_string_field "path_prefix" j in
  let* auth =
    match field "auth" j with
    | Some a -> auth_of_json a
    | None -> Error "auth is missing"
  in
  let* substitutions =
    substitutions_of_json
      (Option.value ~default:`Null (field "substitutions" j))
  in
  let names k = names_of_json k (Option.value ~default:`Null (field k j)) in
  let* substitution_headers = names "substitution_headers" in
  let* substitution_query_params = names "substitution_query_params" in
  let* enabled =
    match field "enabled" j with
    | None | Some `Null -> Ok true
    | Some (`Bool b) -> Ok b
    | Some _ -> Error "enabled must be a boolean"
  in
  build ~name ~host ?port ?path_prefix ~auth ~substitutions
    ~substitution_headers ~substitution_query_params ~enabled ()

let service_of_json ?(unnamed = unnamed_target_message) j =
  let* s = read_service j Service.make in
  match unnamed_target s with
  | Some (key, surface) -> Error (unnamed key surface)
  | None -> Ok s

let service_of_stored_json j = read_service j Service.of_stored
