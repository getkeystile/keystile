type t = { token : string; vault : string option }

let split_scheme s =
  let s = String.trim s in
  match String.index_opt s ' ' with
  | None -> None
  | Some i ->
      let scheme = String.lowercase_ascii (String.sub s 0 i) in
      let rest = String.trim (String.sub s (i + 1) (String.length s - i - 1)) in
      Some (scheme, rest)

let non_empty = function "" -> None | s -> Some s

let parse s =
  match split_scheme s with
  | Some ("bearer", token) ->
      Option.map (fun token -> { token; vault = None }) (non_empty token)
  | Some ("basic", encoded) -> (
      match Base64.decode encoded with
      | Error _ -> None
      | Ok decoded -> (
          match String.index_opt decoded ':' with
          | None ->
              Option.map
                (fun token -> { token; vault = None })
                (non_empty decoded)
          | Some i ->
              let token = String.sub decoded 0 i in
              let vault =
                String.sub decoded (i + 1) (String.length decoded - i - 1)
              in
              Option.map
                (fun token -> { token; vault = non_empty vault })
                (non_empty token)))
  | _ -> None
