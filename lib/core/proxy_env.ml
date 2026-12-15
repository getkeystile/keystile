let loopback = [ "localhost"; "127.0.0.1"; "::1" ]

(* An IPv6 address may come in brackets, as in a URL; NO_PROXY takes it bare. *)
let bare host =
  let n = String.length host in
  if n >= 2 && host.[0] = '[' && host.[n - 1] = ']' then
    String.sub host 1 (n - 2)
  else host

let no_proxy_value extra =
  List.fold_left
    (fun acc h ->
      let h = bare (String.trim h) in
      if h = "" || List.mem h acc then acc else acc @ [ h ])
    loopback extra
  |> String.concat ","

let vars ?(no_proxy = []) ~proxy_url ~ca_file () =
  let no_proxy = no_proxy_value no_proxy in
  [
    ("HTTPS_PROXY", proxy_url);
    ("HTTP_PROXY", proxy_url);
    ("https_proxy", proxy_url);
    ("http_proxy", proxy_url);
    ("NO_PROXY", no_proxy);
    ("no_proxy", no_proxy);
    ("SSL_CERT_FILE", ca_file);
    ("NIX_SSL_CERT_FILE", ca_file);
    ("NODE_EXTRA_CA_CERTS", ca_file);
    ("REQUESTS_CA_BUNDLE", ca_file);
    ("CURL_CA_BUNDLE", ca_file);
    ("GIT_SSL_CAINFO", ca_file);
    ("DENO_CERT", ca_file);
    ("NODE_USE_ENV_PROXY", "1");
  ]

let plain = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> true
  | '@' | '%' | '+' | '=' | ':' | ',' | '.' | '/' | '_' | '-' -> true
  | _ -> false

let shell_quote s =
  if s <> "" && String.for_all plain s then s
  else "'" ^ String.concat "'\\''" (String.split_on_char '\'' s) ^ "'"

let export_lines vars =
  List.map (fun (k, v) -> Printf.sprintf "export %s=%s" k (shell_quote v)) vars
