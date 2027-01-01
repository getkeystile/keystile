type policy = Deny | Passthrough

let policy_of_string = function
  | "deny" -> Ok Deny
  | "passthrough" -> Ok Passthrough
  | s -> Error ("unknown policy: " ^ s)

let string_of_policy = function Deny -> "deny" | Passthrough -> "passthrough"

type outcome =
  | Use of Service.t
  | Forward_unmatched
  | Host_not_allowed
  | Service_disabled of Service.t
  | Invalid_path of string
  | Ambiguous of Service.t list

let select services request =
  let candidates = List.filter (fun s -> Service.matches s request) services in
  match candidates with
  | [] -> []
  | first :: rest ->
      let best =
        List.fold_left
          (fun best s ->
            if Service.compare_specificity s best > 0 then s else best)
          first rest
      in
      List.filter (fun s -> Service.compare_specificity s best = 0) candidates

(* The most specific service of the path as a server may read it, decoded and
   with %2F and %5C kept or read as /, when it is more specific than [chosen],
   the service of the path as it is. In a prefix, they are read as / only when
   the service is disabled: next to an enabled one for /@scope%2F, npm's
   /@scope/pkg/-/pkg-1.0.0.tgz is for the less specific service. *)
let other_decoded services (request : Service.request) chosen =
  let path = Path.decoded request.path in
  let kept = { request with path }
  and as_slashes = { request with path = Path.with_slashes path } in
  let more_specific s = function
    | None -> true
    | Some than -> Service.compare_decoded s than > 0
  in
  List.filter
    (fun (s : Service.t) ->
      (Service.matches_decoded s kept
      || Service.matches_decoded s as_slashes
      || ((not s.enabled) && Service.(matches (with_slashes s) as_slashes)))
      && more_specific s chosen)
    services
  |> List.fold_left
       (fun best s -> if more_specific s best then Some s else best)
       None

let in_other_service (s : Service.t) =
  Printf.sprintf
    "a server may read it as being in the path prefix %s of service %s%s"
    (Option.value s.rule.path_prefix ~default:"/")
    s.name
    (if s.enabled then
       "; to allow it as it is, add a service whose path prefix is written as \
        the path is, such as /a%2F for /a/"
     else ", which is disabled")

let decide policy services (request : Service.request) =
  match Path.check request.path with
  | Error e -> Invalid_path e
  | Ok () -> (
      let unless_other chosen outcome =
        match other_decoded services request chosen with
        | Some s -> Invalid_path (in_other_service s)
        | None -> outcome
      in
      match (select services request, policy) with
      | [], Deny -> Host_not_allowed
      | [], Passthrough -> unless_other None Forward_unmatched
      | [ s ], _ when not s.enabled -> Service_disabled s
      | [ s ], _ -> unless_other (Some s) (Use s)
      | many, _ -> Ambiguous many)

let connect_allowed policy services ~host ~port =
  match policy with
  | Passthrough -> true
  | Deny ->
      List.exists
        (fun (s : Service.t) ->
          s.enabled && Service.matches_host s ~scheme:Https ~host ~port)
        services
