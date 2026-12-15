open Lwt.Syntax
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto
module Oauth = Keystile_oauth.Oauth

let src = Logs.Src.create "keystile.oauth" ~doc:"keystile OAuth refresh"

module Log = (val Logs.src_log src : Logs.LOG)

type t = {
  store : Store.t;
  dek : Crypto.key;
  http : Oauth.http;
  now : unit -> Ptime.t;
}

type error = Failed | Store of string

let margin = 300.
let pause = 30.

(* How long a lease runs: several times a request to the endpoint, so that
   it ends with the refresh, unless the server stops on the way. A lease that
   runs out while the refresh goes on lets a second server refresh at the
   same generation. *)
let lease = 60.
let () = assert (lease >= 3. *. Oauth.timeout)

(* How long a request waits for another server's refresh. *)
let wait = 10.
let poll = 0.2

let add t s =
  Option.get (Ptime.add_span t (Option.get (Ptime.Span.of_float_s s)))

(* An access token is refreshed [margin] before it expires, or half its
   lifetime before when that is shorter: a token that lives 5 minutes or
   less would otherwise be refreshed at each request. *)
let fresh ~now (r : Store.oauth_refresh) =
  match r.expires_at with
  | None -> true
  | Some e ->
      let margin =
        match r.last_refreshed_at with
        | Some got ->
            let lifetime = Ptime.Span.to_float_s (Ptime.diff e got) in
            if lifetime > 0. then Float.min margin (lifetime /. 2.) else margin
        | None -> margin
      in
      Ptime.is_later e ~than:(add now margin)

let usable ~now (r : Store.oauth_refresh) =
  match r.expires_at with None -> true | Some e -> Ptime.is_later e ~than:now

(* A lease that a failure left, as a pause before the next try: it runs to
   [pause] after the failure. A lease of a running refresh ends later than
   that, since it is taken after the pause ends. *)
let paused (r : Store.oauth_refresh) =
  match (r.lease_until, r.last_error_at) with
  | Some l, Some e -> not (Ptime.is_later l ~than:(add e pause))
  | _ -> false

(* Requests of this process for one credential, one at a time. *)
let mutexes : (string, Lwt_mutex.t) Hashtbl.t = Hashtbl.create 16

let mutex id =
  match Hashtbl.find_opt mutexes id with
  | Some m -> m
  | None ->
      let m = Lwt_mutex.create () in
      Hashtbl.replace mutexes id m;
      m

let store_error e = Error (Store (Store.error_message e))

let run t ~vault_id ~key (r : Store.oauth_refresh) ~now =
  let open_ context c = Crypto.open_ t.dek ~context c in
  let refresh_token =
    open_ (Store.refresh_token_context ~vault_id ~key) r.secrets.refresh_token
  in
  let client_secret =
    match r.secrets.client_secret with
    | None -> Ok None
    | Some c ->
        Result.map Option.some
          (open_ (Store.client_secret_context ~vault_id ~key) c)
  in
  match (refresh_token, client_secret) with
  | Error _, _ | _, Error _ ->
      Lwt.return
        (Error (Store (Printf.sprintf "credential %s cannot be opened" key)))
  | Ok refresh_token, Ok client_secret -> (
      let client =
        {
          Oauth.token_url = Uri.of_string r.client.token_url;
          client_id = r.client.client_id;
          token_auth = r.client.token_auth;
          client_secret;
          scopes = r.client.scopes;
        }
      in
      let* res = Oauth.refresh t.http client ~refresh_token in
      let fail ~stop ~retry_at code =
        Log.warn (fun m ->
            m "vault %s, credential %s: refresh failed: %s" vault_id key code);
        let+ w =
          Store.fail_refresh t.store ~credential_id:r.credential_id
            ~generation:r.generation ~error:code ~stop ~retry_at ~now
        in
        match w with Ok _ -> Ok () | Error e -> store_error e
      in
      match res with
      | Ok tokens -> (
          let ciphertext =
            Crypto.seal t.dek
              ~context:(Store.credential_context ~vault_id ~key)
              tokens.access_token
          in
          let refresh_token =
            Option.map
              (Crypto.seal t.dek
                 ~context:(Store.refresh_token_context ~vault_id ~key))
              tokens.refresh_token
          in
          (* An expiry beyond what Ptime holds is no known expiry. *)
          let expires_at =
            Option.bind tokens.expires_in (fun s ->
                Ptime.add_span now (Ptime.Span.of_int_s s))
          in
          let+ w =
            Store.finish_refresh t.store ~credential_id:r.credential_id
              ~generation:r.generation ~ciphertext ~refresh_token ~expires_at
              ~now
          in
          match w with
          | Ok true ->
              Log.info (fun m ->
                  m "vault %s, credential %s: refreshed" vault_id key);
              Ok ()
          (* The owner set the credential meanwhile: its value is used. *)
          | Ok false -> Ok ()
          | Error e -> store_error e)
      | Error (Oauth.Unavailable code) ->
          let+ w = fail ~stop:false ~retry_at:(Some (add now pause)) code in
          Result.bind w (fun () ->
              if usable ~now r then Ok () else Error Failed)
      | Error (Oauth.Rejected code) ->
          let+ w = fail ~stop:true ~retry_at:None code in
          Result.bind w (fun () -> Error Failed))

let rec refresh_or_wait t ~vault_id ~key ~deadline =
  let* r = Store.get_oauth_refresh t.store ~vault_id ~key in
  match r with
  | Error e -> Lwt.return (store_error e)
  | Ok None -> Lwt.return (Ok ())
  | Ok (Some r) -> (
      let now = t.now () in
      if r.stopped then Lwt.return (Error Failed)
      else if fresh ~now r then Lwt.return (Ok ())
      else
        let* got =
          Store.take_refresh_lease t.store ~credential_id:r.credential_id
            ~generation:r.generation ~now ~until:(add now lease)
        in
        match got with
        | Error e -> Lwt.return (store_error e)
        | Ok true -> run t ~vault_id ~key r ~now
        (* Another server refreshes, or the endpoint failed a moment ago: the
           access token is used while it lasts. *)
        | Ok false when usable ~now r -> Lwt.return (Ok ())
        | Ok false when paused r || not (Ptime.is_later deadline ~than:now) ->
            Lwt.return (Error Failed)
        | Ok false ->
            let* () = Lwt_unix.sleep poll in
            refresh_or_wait t ~vault_id ~key ~deadline)

let ensure t ~vault_id ~key =
  let* r = Store.get_oauth_refresh t.store ~vault_id ~key in
  match r with
  | Error e -> Lwt.return (store_error e)
  | Ok None -> Lwt.return (Ok ())
  | Ok (Some r) ->
      let now = t.now () in
      if r.stopped then Lwt.return (Error Failed)
      else if fresh ~now r then Lwt.return (Ok ())
      else
        Lwt_mutex.with_lock (mutex r.credential_id) (fun () ->
            refresh_or_wait t ~vault_id ~key ~deadline:(add now wait))
