module Http_client = Keystile_http_client.Http_client

let ca_authenticator = Http_client.ca_authenticator

let http ?timeout ?max_body ~authenticator () =
  let request meth uri ~headers body =
    if not (Oidc.secure_uri uri) then
      Lwt.fail_with (Uri.to_string uri ^ " is not HTTPS")
    else
      Http_client.request ?timeout ?max_body ~authenticator ~headers meth uri
        body
  in
  {
    Oidc.get = (fun uri -> request "GET" uri ~headers:[] None);
    post_form =
      (fun uri ~headers params ->
        request "POST" uri ~headers (Some (Http_client.form params)));
  }
