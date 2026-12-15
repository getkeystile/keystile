open Keystile_core

type headers = (string * string) list

let lower = String.lowercase_ascii

let get h name =
  let name = lower name in
  List.find_map (fun (k, v) -> if lower k = name then Some v else None) h

let remove h name =
  let name = lower name in
  List.filter (fun (k, _) -> lower k <> name) h

let tokens v =
  String.split_on_char ',' v |> List.map String.trim |> List.map lower
  |> List.filter (( <> ) "")

let always_removed =
  [
    "proxy-authorization";
    "proxy-connection";
    "proxy-authenticate";
    "keep-alive";
    "te";
    "trailer";
    "transfer-encoding";
  ]

let strip_hop_by_hop h =
  let connection =
    List.concat_map
      (fun (k, v) -> if lower k = "connection" then tokens v else [])
      h
  in
  let upgrade = List.mem "upgrade" connection in
  let named =
    List.filter (fun t -> t <> "upgrade" && t <> "close") connection
  in
  List.filter
    (fun (k, _) ->
      let k = lower k in
      not
        (List.mem k always_removed || List.mem k named
        || (k = "connection" && not upgrade)
        || (k = "upgrade" && not upgrade)))
    h
  |> List.map (fun (k, v) ->
      if lower k = "connection" then (k, "Upgrade") else (k, v))

type request = { path : string; query : string option; headers : headers }

let ( let* ) = Result.bind

let rec map_result f = function
  | [] -> Ok []
  | x :: rest ->
      let* y = f x in
      let* ys = map_result f rest in
      Ok (y :: ys)

type error = Substitution.error = Not_allowed of string | Bad_value of string

let apply (service : Service.t) value r =
  let subs = service.substitutions in
  let* () = Substitution.check_path subs r.path in
  let* query =
    match r.query with
    | None -> Ok None
    | Some q ->
        Result.map Option.some
          (Substitution.apply_query subs
             ~names:service.substitution_query_params value q)
  in
  let* headers =
    map_result
      (fun (k, v) ->
        let* v =
          Substitution.apply_header subs ~names:service.substitution_headers
            value ~name:k v
        in
        Ok (k, v))
      r.headers
  in
  let* auth =
    Result.map_error
      (fun m -> Bad_value m)
      (map_result Fun.id (Auth.headers service.auth value))
  in
  let headers =
    List.fold_left (fun h (k, _) -> remove h k) headers auth @ auth
  in
  Ok { r with query; headers }

let body_substitutions (service : Service.t) =
  List.exists
    (fun (s : Substitution.t) -> List.mem Substitution.Body s.surfaces)
    service.substitutions

let apply_body (service : Service.t) value headers body =
  let kind =
    Substitution.body_kind
      ~content_type:(get headers "content-type")
      ~content_encoding:(get headers "content-encoding")
  in
  Substitution.apply_body service.substitutions value kind body
