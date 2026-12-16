(** Refreshing the access token of an OAuth credential when the proxy is about
    to use it. See "OAuth credentials" in
    [site/src/content/docs/how-it-works/oauth-credentials.md].

    An access token that expires in less than 5 minutes is refreshed. Requests
    of one process wait for one refresh; servers take a lease in the database,
    and one of them asks the token endpoint. A credential whose access token has
    no known expiry is never refreshed. *)

type t = {
  store : Keystile_store.Store.t;
  dek : Keystile_crypto.Crypto.key;
  http : Keystile_oauth.Oauth.http;
  now : unit -> Ptime.t;
}

type error =
  | Failed
      (** The credential cannot be used: the endpoint rejected the refresh, or
          failed while the access token had expired, or another server's refresh
          did not end within 10 seconds. *)
  | Store of string  (** The database failed, or a secret did not open. *)

val ensure : t -> vault_id:string -> key:string -> (unit, error) result Lwt.t
(** Makes the credential [key] usable: does nothing for a static credential, or
    one whose access token is fresh. *)

val margin : float
(** 300: seconds before its expiry that an access token is refreshed. *)

val lease : float
(** 60: seconds that a server's lease runs, at least three times
    {!Keystile_oauth.Oauth.timeout}. *)

val pause : float
(** 30: seconds without asking the endpoint again after it failed in a way that
    may pass. *)
