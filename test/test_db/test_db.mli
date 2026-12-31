(** The database that a test opens: a new SQLite file, removed afterwards, or,
    when [KEYSTILE_TEST_DATABASE_URL] is set, an empty schema of that PostgreSQL
    database. *)

val postgres : Uri.t option
(** [KEYSTILE_TEST_DATABASE_URL], if set. *)

val with_store : (Keystile_store.Store.t -> 'a Lwt.t) -> 'a Lwt.t
(** [with_store f] opens an empty store with the latest schema, runs [f] on it,
    then closes and removes it. *)

val with_second_store :
  Keystile_store.Store.t -> (Keystile_store.Store.t -> 'a Lwt.t) -> 'a Lwt.t
(** Inside {!with_store} on PostgreSQL, another store on the same schema, as a
    second server would open. On SQLite, the same store. *)

val current_url : unit -> Uri.t option
(** Inside {!with_store} on PostgreSQL, the URL of its schema. *)

val while_locked :
  Keystile_store.Store.t ->
  (Caqti_lwt.connection -> (unit, Caqti_error.t) result Lwt.t) ->
  (unit -> 'a Lwt.t) ->
  'a Lwt.t
(** [while_locked store change f], inside {!with_store}: the answer of [f] when
    another store saves [change] before the first write of [f]; on SQLite, where
    a store has one connection, before its first read. *)

val with_empty :
  (Uri.t ->
  open_store:(unit -> Keystile_store.Store.t Keystile_store.Store.r) ->
  'a Lwt.t) ->
  'a Lwt.t
(** [with_empty f] gives [f] the URL of an empty database, of the same kind as
    {!with_store}, for a test that builds an older schema there, and a function
    that opens it as keystile does, applying the migrations. *)
