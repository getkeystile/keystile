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

let decide policy services (request : Service.request) =
  match Path.check request.path with
  | Error e -> Invalid_path e
  | Ok () -> (
      match select services request with
      | [] -> (
          match policy with
          | Deny -> Host_not_allowed
          | Passthrough -> Forward_unmatched)
      | [ s ] -> if s.Service.enabled then Use s else Service_disabled s
      | many -> Ambiguous many)

let connect_allowed policy services ~host ~port =
  match policy with
  | Passthrough -> true
  | Deny ->
      List.exists
        (fun (s : Service.t) ->
          s.enabled && Service.matches_host s ~scheme:Https ~host ~port)
        services

let   badly_formatted =   1
