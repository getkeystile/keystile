(* Limits on request bodies, checked before any handler reads one. Dream reads
   a body into memory without a limit, and the login needs no token. *)

let api_limit = 1024 * 1024
let form_limit = 64 * 1024

let api target =
  String.starts_with ~prefix:"/api/" target || target = "/healthz"

let limit_for target = if api target then api_limit else form_limit

let refuse req status code message =
  let headers = [ ("Connection", "close") ] in
  if api (Dream.target req) then
    Dream.json ~status ~headers
      (Yojson.Safe.to_string
         (`Assoc [ ("error", `String code); ("message", `String message) ]))
  else Dream.respond ~status ~headers message

let too_large req limit =
  refuse req `Payload_Too_Large "body_too_large"
    (Printf.sprintf "the body is larger than %d bytes" limit)

(* Reads at most [limit] bytes; [None] when there are more. *)
let read_at_most req limit =
  let stream = Dream.body_stream req in
  let buf = Buffer.create 4096 in
  let rec go () =
    let open Lwt.Syntax in
    let* chunk = Dream.read stream in
    match chunk with
    | None -> Lwt.return_some (Buffer.contents buf)
    | Some s ->
        if Buffer.length buf + String.length s > limit then Lwt.return_none
        else (
          Buffer.add_string buf s;
          go ())
  in
  go ()

let middleware ?limit handler req =
  let limit = Option.value limit ~default:(limit_for (Dream.target req)) in
  match Dream.headers req "Content-Length" with
  | [ v ] when Dream.header req "Transfer-Encoding" = None -> (
      match int_of_string_opt (String.trim v) with
      | Some n when n >= 0 && n <= limit -> handler req
      | Some n when n > limit -> too_large req limit
      | _ -> refuse req `Bad_Request "bad_request" "invalid Content-Length")
  | _ :: _ :: _ ->
      refuse req `Bad_Request "bad_request" "more than one Content-Length"
  | _ ->
      (* Chunked, or no length: count while reading. *)
      Lwt.bind (read_at_most req limit) (function
        | None -> too_large req limit
        | Some body ->
            Dream.set_body req body;
            handler req)
