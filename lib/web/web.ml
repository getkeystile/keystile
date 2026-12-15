(* No other page may frame the UI, not even one on another port of the same
   host: a framed page can have a person click in it (clickjacking). *)
let refuse_framing resp =
  Dream.add_header resp "X-Frame-Options" "DENY";
  Dream.add_header resp "Content-Security-Policy" "frame-ancestors 'none'";
  resp

let handler (t : Api.t) =
  let router = Dream.router (Api.dream_routes t @ Ui.routes t) in
  fun req ->
    Lwt.map refuse_framing
    @@ Body_limit.middleware
         (fun req ->
           let api =
             let target = Dream.target req in
             String.starts_with ~prefix:"/api/" target || target = "/healthz"
           in
           Lwt.bind (router req) (fun resp ->
               if api then Api.json_not_found resp else Lwt.return resp))
         req
