type t =
  | Proxy_auth_required
  | Host_not_allowed
  | Service_disabled
  | Ambiguous_service
  | Forbidden_address
  | Bad_request
  | Placeholder_not_allowed
  | Body_too_large
  | Credential_error
  | Credential_refresh_failed
  | Upstream_error
  | Upstream_timeout
  | Too_many_connections
  | Internal_error

let code = function
  | Proxy_auth_required -> "proxy_auth_required"
  | Host_not_allowed -> "host_not_allowed"
  | Service_disabled -> "service_disabled"
  | Ambiguous_service -> "ambiguous_service"
  | Forbidden_address -> "forbidden_address"
  | Bad_request -> "bad_request"
  | Placeholder_not_allowed -> "placeholder_not_allowed"
  | Body_too_large -> "body_too_large"
  | Credential_error -> "credential_error"
  | Credential_refresh_failed -> "credential_refresh_failed"
  | Upstream_error -> "upstream_error"
  | Upstream_timeout -> "upstream_timeout"
  | Too_many_connections -> "too_many_connections"
  | Internal_error -> "internal_error"

let status = function
  | Proxy_auth_required -> 407
  | Host_not_allowed | Service_disabled | Ambiguous_service | Forbidden_address
    ->
      403
  | Bad_request | Placeholder_not_allowed -> 400
  | Body_too_large -> 413
  | Credential_error | Internal_error -> 500
  | Upstream_error | Credential_refresh_failed -> 502
  | Upstream_timeout -> 504
  | Too_many_connections -> 429

let body ?proposals_url t ~message ~host ~vault =
  let opt k = function None -> [] | Some v -> [ (k, `String v) ] in
  Yojson.Safe.to_string
    (`Assoc
       ([ ("error", `String (code t)); ("message", `String message) ]
       @ opt "host" host @ opt "vault" vault
       @ opt "proposals_url" proposals_url))
