open Keystile_core
open Caqti_request.Infix
module T = Caqti_type

type error =
  | Not_found of string
  | Conflict of string
  | Invalid of string
  | Forbidden of string
  | Db of string

let error_message = function
  | Not_found s -> s ^ " not found"
  | Conflict s | Invalid s | Forbidden s | Db s -> s

type 'a r = ('a, error) result Lwt.t

(* Whom a write is made for: see [check_access]. *)

type proof =
  | Api_token of string
  | Ui_session of string
  | Password of { user_id : string; hash : string }
  | Identity of { user_id : string; issuer : string; subject : string }
  | Run_token of string
  | Session of string

type need =
  | Instance of Role.instance
  | Vault of { vault_id : string; role : Role.vault; owners : bool }
  | Manages of string
  | Revokes of { vault_id : string; created_by : string option }

type refusal = No_proof of proof | Lacks of need

exception Refused of refusal

(* Errors inside a pool: caqti's, ours, or a write that is refused. *)
type perr = [ Caqti_error.t | `K of error | `Refused of refusal ]

let of_caqti (e : [< Caqti_error.t ]) =
  match e with
  | (`Request_failed _ | `Response_failed _) as e -> (
      match Caqti_error.cause e with
      | `Unique_violation -> Conflict "already exists"
      | `Foreign_key_violation | `Restrict_violation -> Conflict "still in use"
      | _ -> Db (Caqti_error.show e))
  | e -> Db (Caqti_error.show e)

let to_error : perr -> error = function
  | `K e -> e
  | `Refused _ -> Forbidden "refused"
  | #Caqti_error.t as e -> of_caqti e

let fail e = Lwt.return (Error (`K e))

type pool = (Caqti_lwt.connection, perr) Caqti_lwt_unix.Pool.t

(* [redact] takes the secrets of the connection string out of a message. *)
type t = { pool : pool; redact : string -> string }

let redact_error redact = function Db s -> Db (redact s) | e -> e

(* caqti's PostgreSQL driver can raise, rather than return, the error of a
   connection that is lost while it waits for a result in a transaction. It
   reconnects afterwards; the caller gets an error. *)
let catch_lost (t : t) p =
  Lwt.catch p (function
    | Postgresql.Error e ->
        Lwt.return
          (Error
             (Db
                (t.redact
                   ("the database connection failed: "
                   ^ Postgresql.string_of_error e))))
    | exn -> Lwt.reraise exn)

(* A refused write raises once the pool has its connection back. *)
let use (t : t) f =
  catch_lost t (fun () ->
      Lwt.bind (Caqti_lwt_unix.Pool.use f t.pool) (function
        | Ok x -> Lwt.return (Ok x)
        | Error (`Refused r) -> Lwt.fail (Refused r)
        | Error e -> Lwt.return (Error (redact_error t.redact (to_error e)))))

let src = Logs.Src.create "keystile.store" ~doc:"keystile store"

module Log = (val Logs.src_log src : Logs.LOG)

let ( let*? ) = Lwt_result.bind
let ( let+? ) x f = Lwt_result.map f x

(* Time, as RFC 3339 text with a fixed width, so that SQL compares it as
   text in the same order as in time. *)
let time =
  T.custom
    ~encode:(fun t -> Ok (Ptime.to_rfc3339 ~tz_offset_s:0 ~frac_s:6 t))
    ~decode:(fun s ->
      match Ptime.of_rfc3339 s with
      | Ok (t, _, _) -> Ok t
      | Error _ -> Error ("invalid time: " ^ s))
    T.string

let now () = Ptime_clock.now ()

let new_id () =
  let b = Bytes.of_string (Keystile_crypto.Crypto.random 16) in
  Bytes.set_uint8 b 6 (Bytes.get_uint8 b 6 land 0x0f lor 0x40);
  Bytes.set_uint8 b 8 (Bytes.get_uint8 b 8 land 0x3f lor 0x80);
  let h = Keystile_crypto.Crypto.hex (Bytes.to_string b) in
  String.concat "-"
    [
      String.sub h 0 8;
      String.sub h 8 4;
      String.sub h 12 4;
      String.sub h 16 4;
      String.sub h 20 12;
    ]

let policy =
  T.custom
    ~encode:(fun p -> Ok (Decision.string_of_policy p))
    ~decode:Decision.policy_of_string T.string

let json =
  T.custom
    ~encode:(fun j -> Ok (Yojson.Safe.to_string j))
    ~decode:(fun s ->
      try Ok (Yojson.Safe.from_string s) with Yojson.Json_error e -> Error e)
    T.string

let string_list =
  T.custom
    ~encode:(fun l ->
      Ok (Yojson.Safe.to_string (`List (List.map (fun s -> `String s) l))))
    ~decode:(fun s ->
      match Yojson.Safe.from_string s with
      | `List l ->
          Ok (List.filter_map (function `String s -> Some s | _ -> None) l)
      | _ -> Error "expected a JSON list"
      | exception Yojson.Json_error e -> Error e)
    T.string

let is_postgres (module C : Caqti_lwt.CONNECTION) =
  match C.dialect with Caqti.Template.Dialect.Pgsql _ -> true | _ -> false

(* Administrative changes. Each write of the store records what it changed
   with [record], in its own transaction; [transaction] writes the records
   before it commits, as [actor], so that a change and its record are written
   together or not at all. *)

type actor = {
  actor_kind : string;
  actor_id : string option;
  actor_label : string;
  auth_kind : string;
  auth_id : string option;
}

let system =
  {
    actor_kind = "system";
    actor_id = None;
    actor_label = "system";
    auth_kind = "system";
    auth_id = None;
  }

let actor_key : actor Lwt.key = Lwt.new_key ()

type expected = A_vault | An_agent | A_maker

(* [clock]: tokens and sessions expire by it. *)
type checks = {
  proofs : proof list;
  needs : need list;
  expected : expected list;
  clock : unit -> Ptime.t;
}

type access = checks option

let unchecked = None

let proven_by ~now proof =
  Some { proofs = [ proof ]; needs = []; expected = []; clock = now }

let access_key : checks Lwt.key = Lwt.new_key ()

let as_actor ~access actor f =
  Lwt.with_value actor_key (Some actor) (fun () ->
      Lwt.with_value access_key access f)

let with_checks f k =
  match Lwt.get access_key with
  | Some a -> Lwt.with_value access_key (Some (f a)) k
  | None -> invalid_arg "Store: a check without Store.proven_by"

let requiring need k =
  with_checks (fun a -> { a with needs = a.needs @ [ need ] }) k

let proving proof k =
  with_checks (fun a -> { a with proofs = a.proofs @ [ proof ] }) k

let expecting expected k =
  with_checks (fun a -> { a with expected = a.expected @ expected }) k

let meets need expected =
  match (need, expected) with
  | Vault _, A_vault | Manages _, An_agent | Revokes _, A_maker -> true
  | (Instance _ | Vault _ | Manages _ | Revokes _), _ -> false

type change = {
  action : string;
  vault_id : string option;
  vault_name : string option;
  target_kind : string;
  target_id : string option;
  target_name : string option;
  changes : (string * Yojson.Safe.t) list;
}

let pending_key : change list ref Lwt.key = Lwt.new_key ()

(* The records written while a proposal is approved carry its ID. *)
let proposal_key : string Lwt.key = Lwt.new_key ()

let record ?vault_id ?vault_name ?target_id ?target_name ?(changes = [])
    ~target_kind action =
  match Lwt.get pending_key with
  | Some l ->
      l :=
        {
          action;
          vault_id;
          vault_name;
          target_kind;
          target_id;
          target_name;
          changes;
        }
        :: !l
  | None -> invalid_arg ("Store.record outside a transaction: " ^ action)

(* A field that a change set from one value to another. *)
let time_json t = `String (Ptime.to_rfc3339 ~tz_offset_s:0 t)
let opt_json f = function None -> `Null | Some x -> f x
let from_to a b = `Assoc [ ("from", a); ("to", b) ]
let audit_src = Logs.Src.create "keystile.audit" ~doc:"administrative changes"

module Audit_log = (val Logs.src_log audit_src : Logs.LOG)

let insert_change (module C : Caqti_lwt.CONNECTION) ~actor ~at ?proposal_id c =
  let*? vault_name =
    match (c.vault_name, c.vault_id) with
    | Some n, _ -> Lwt.return (Ok (Some n))
    | None, Some id ->
        C.find_opt
          ((T.string ->? T.string) "SELECT name FROM vaults WHERE id = ?")
          id
    | None, None -> Lwt.return (Ok None)
  in
  let row =
    ( (at, actor.actor_kind, actor.actor_id, actor.actor_label),
      (actor.auth_kind, actor.auth_id, c.vault_id, vault_name),
      (c.action, c.target_kind, c.target_id, c.target_name),
      (`Assoc c.changes, proposal_id) )
  in
  let opt = T.option T.string in
  let+? () =
    C.exec
      ((T.t4
          (T.t4 time T.string opt T.string)
          (T.t4 T.string opt opt opt)
          (T.t4 T.string T.string opt opt)
          (T.t2 json opt)
       ->. T.unit)
         {|INSERT INTO audit_events (time, actor_kind, actor_id, actor_label,
             auth_kind, auth_id, vault_id, vault_name,
             action, target_kind, target_id, target_name, changes, proposal_id)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)|})
      row
  in
  { c with vault_name }

(* One line in the server's log for each record, once it is committed. The
   record keeps the names as they were given. *)
let log_change actor c =
  Audit_log.info (fun m ->
      m "%s by %s %s (%s)%s on %s %s" c.action actor.actor_kind
        (Request_syntax.printable actor.actor_label)
        actor.auth_kind
        (match c.vault_name with Some v -> " in vault " ^ v | None -> "")
        c.target_kind
        (match (c.target_name, c.target_id) with
        | Some n, _ | None, Some n -> Request_syntax.printable n
        | None, None -> "-"))

let instance_role =
  T.custom T.string
    ~encode:(fun r -> Ok (Role.string_of_instance r))
    ~decode:Role.instance_of_string

let vault_role_t =
  T.custom T.string
    ~encode:(fun r -> Ok (Role.string_of_vault r))
    ~decode:Role.vault_of_string

(* Whether a user with [role] on the instance manages the agent; an agent
   that does not exist, nobody does. *)
let manages (module C : Caqti_lwt.CONNECTION) ~user_id ~role ~agent_id =
  let+? vaults =
    C.collect_list
      ((T.t2 T.string T.string
       ->* T.t2 (T.option T.string) (T.option vault_role_t))
         {|SELECT g.vault_id, m.role FROM agents a
           LEFT JOIN agent_vaults g ON g.agent_id = a.id
           LEFT JOIN vault_members m
             ON m.vault_id = g.vault_id AND m.user_id = ?
           WHERE a.id = ?|})
      (user_id, agent_id)
  in
  match vaults with
  | [] -> false
  | _ when role = Role.Owner -> true
  (* An agent without access is a member's to manage, not a no-access
     user's: else one could take into its own vault an agent that its
     managers left without access. *)
  | [ (None, _) ] -> role <> Role.No_access
  | _ ->
      List.for_all
        (function
          | _, Some r -> Role.vault_at_least Role.Member r | _, None -> false)
        vaults

(* The user whom a proof is for, with the role on the instance: [None] when
   it no longer holds, [Some None] for an agent's. What is valid here is what
   is valid for [find_api_token], [find_ui_session], [find_run_token] and
   [find_usable_session]: a condition is changed in both. *)
let holds (module C : Caqti_lwt.CONNECTION) ~now proof =
  let user from arg_t arg =
    C.find_opt
      ((arg_t ->? T.t2 T.string instance_role)
         ("SELECT u.id, u.instance_role FROM users u " ^ from))
      arg
    |> Lwt_result.map (Option.map Option.some)
  in
  let agent sql arg =
    C.find_opt ((T.t2 T.string time ->? T.string) sql) (arg, now)
    |> Lwt_result.map (Option.map (fun _ -> None))
  in
  match proof with
  | Api_token id ->
      user
        {|JOIN api_tokens t ON t.user_id = u.id
          WHERE t.id = ? AND (t.expires_at IS NULL OR t.expires_at > ?)|}
        (T.t2 T.string time) (id, now)
  | Ui_session token_hash ->
      user
        {|JOIN ui_sessions s ON s.user_id = u.id
          WHERE s.token_hash = ? AND s.expires_at > ?|}
        (T.t2 T.string time) (token_hash, now)
  | Password { user_id; hash } ->
      user "WHERE u.id = ? AND u.password_hash = ?" (T.t2 T.string T.string)
        (user_id, hash)
  | Identity { user_id; issuer; subject } ->
      user
        {|JOIN user_identities i ON i.user_id = u.id
          WHERE u.id = ? AND i.issuer = ? AND i.subject = ?|}
        (T.t3 T.string T.string T.string)
        (user_id, issuer, subject)
  | Run_token id ->
      agent
        {|SELECT id FROM run_tokens
          WHERE id = ? AND (expires_at IS NULL OR expires_at > ?)|}
        id
  | Session id ->
      agent
        {|SELECT s.id FROM sessions s
          JOIN agent_vaults g
            ON g.agent_id = s.agent_id AND g.vault_id = s.vault_id
          WHERE s.id = ? AND s.revoked_at IS NULL AND s.expires_at > ?|}
        id

let may_revoke role ~user_id ~created_by =
  role <> Role.Proxy || created_by = Some user_id

let allows (module C : Caqti_lwt.CONNECTION) (user_id, role) need =
  let vault_role vault_id =
    C.find_opt
      ((T.t2 T.string T.string ->? T.option vault_role_t)
         {|SELECT m.role FROM vaults v
           LEFT JOIN vault_members m ON m.vault_id = v.id AND m.user_id = ?
           WHERE v.id = ?|})
      (user_id, vault_id)
  in
  match need with
  | Instance need -> Lwt.return (Ok (Role.instance_at_least need role))
  | Vault { vault_id; role = need; owners } -> (
      let+? r = vault_role vault_id in
      match r with
      | None -> false
      | Some (Some r) when Role.vault_at_least need r -> true
      | Some _ -> owners && role = Role.Owner)
  | Manages agent_id -> manages (module C) ~user_id ~role ~agent_id
  | Revokes { vault_id; created_by } -> (
      let+? r = vault_role vault_id in
      match Option.join r with
      | None -> false
      | Some role -> may_revoke role ~user_id ~created_by)

(* Whom the write is made for, checked in the transaction that writes, once
   it has the write lock: roles, members, passwords, tokens and sessions
   change only under that lock, so what holds here holds until the commit,
   on any number of servers. *)
let check_access c =
  match Lwt.get access_key with
  | None -> Lwt.return (Ok ())
  | Some { needs; expected; _ }
    when List.exists
           (fun e -> not (List.exists (fun n -> meets n e) needs))
           expected ->
      invalid_arg "Store: a write without a Store.requiring that is expected"
  | Some { proofs; needs; clock; _ } ->
      let now = clock () in
      let refused r = Lwt.return (Error (`Refused r)) in
      let rec prove user = function
        | [] -> Lwt.return (Ok user)
        | p :: rest -> (
            let*? u = holds c ~now p in
            match u with
            | None -> refused (No_proof p)
            | Some u -> prove (if user = None then u else user) rest)
      in
      let*? user = prove None proofs in
      let rec all = function
        | [] -> Lwt.return (Ok ())
        | need :: rest ->
            let*? ok =
              match user with
              | None -> Lwt.return (Ok false)
              | Some u -> allows c u need
            in
            if ok then all rest else refused (Lacks need)
      in
      all needs

(* The key of the advisory lock that PostgreSQL transactions take, and of the
   one that migrations take: any two numbers that are keystile's. *)
let write_lock = 0x6b657973 (* "keys" *)
let migration_lock = 0x6d696772 (* "migr" *)

(* A transaction that takes the write lock when it begins, so that write
   transactions run one at a time, on any number of connections and servers.
   SQLite: BEGIN IMMEDIATE. A deferred one (BEGIN) that reads, then writes,
   fails at once with "database is locked" when another connection writes in
   between: SQLite does not wait there. PostgreSQL: a transaction-level
   advisory lock, which the other transactions wait for, at READ COMMITTED
   whatever the server's default is, so that each statement after the lock
   sees what the transactions before it wrote. caqti's start, commit and
   rollback, unlike a BEGIN of our own, keep caqti from reconnecting in the
   middle, which would run the rest outside the transaction. *)
let transaction (module C : Caqti_lwt.CONNECTION) f =
  let postgres = is_postgres (module C) in
  let exec sql = C.exec ((T.unit ->. T.unit) sql) () in
  (* On a connection that is gone, caqti's rollback may raise: the
     transaction failed either way. *)
  let rollback () =
    Lwt.catch
      (fun () ->
        Lwt.map ignore (if postgres then C.rollback () else exec "ROLLBACK"))
      (fun _ -> Lwt.return_unit)
  in
  let*? () =
    if postgres then
      let*? () = C.start () in
      Lwt.bind
        (let*? () = exec "SET TRANSACTION ISOLATION LEVEL READ COMMITTED" in
         C.find
           ((T.int ->! T.int)
              "SELECT count(*) FROM (SELECT pg_advisory_xact_lock(?)) AS l")
           write_lock)
        (function
          | Ok _ -> Lwt.return (Ok ())
          | Error _ as e -> Lwt.map (fun () -> e) (rollback ()))
    else exec "BEGIN IMMEDIATE"
  in
  let pending = ref [] in
  let in_request = Lwt.get actor_key in
  let actor = Option.value in_request ~default:system in
  let rec insert_all acc = function
    | [] -> Lwt.return (Ok (List.rev acc))
    | c :: rest ->
        let*? c =
          insert_change
            (module C)
            ~actor ~at:(now ()) ?proposal_id:(Lwt.get proposal_key) c
        in
        insert_all (c :: acc) rest
  in
  let f () =
    let*? () = check_access (module C) in
    let*? x = Lwt.with_value pending_key (Some pending) f in
    let+? written = insert_all [] (List.rev !pending) in
    (x, written)
  in
  Lwt.bind
    (Lwt.catch f (fun exn -> Lwt.bind (rollback ()) (fun () -> Lwt.reraise exn)))
    (function
      | Ok (x, written) ->
          Lwt.bind
            (if postgres then C.commit () else exec "COMMIT")
            (function
              | Ok () ->
                  (* Writes outside a request, such as keystile init, are
                     recorded but not logged: the command says what it did. *)
                  if in_request <> None then
                    List.iter (log_change actor) written;
                  Lwt.return (Ok x)
              | Error _ as e -> Lwt.map (fun () -> e) (rollback ()))
      | Error _ as e -> Lwt.map (fun () -> e) (rollback ()))

(* A write in a transaction of its own, so that it is recorded with it. *)
let write pool f =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction (module C) (fun () -> f c))

let in_transaction t f =
  use t (fun c ->
      transaction c (fun () ->
          Lwt.map (Result.map_error (fun e -> (e :> perr))) (f c)))

(* Opening and migrations *)

(* Settings of each connection. busy_timeout is in the URI instead, so that
   caqti sets it before the first statement. *)
let pragmas (module C : Caqti_lwt.CONNECTION) =
  C.exec ((T.unit ->. T.unit) "PRAGMA foreign_keys = ON") ()

(* The journal mode stays in the database file, so it is set once, when the
   store opens. Changing it needs a lock that other connections may hold. *)
let wal (module C : Caqti_lwt.CONNECTION) =
  let+? _ = C.find ((T.unit ->! T.string) "PRAGMA journal_mode = WAL") () in
  ()

let migrate (module C : Caqti_lwt.CONNECTION) =
  let postgres = is_postgres (module C) in
  let*? () =
    C.exec
      ((T.unit ->. T.unit)
         "CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)")
      ()
  in
  let*? current =
    C.find_opt ((T.unit ->? T.int) "SELECT version FROM schema_version") ()
  in
  let*? current =
    match current with
    | Some v -> Lwt.return (Ok v)
    | None ->
        let+? () =
          C.exec
            ((T.unit ->. T.unit) "INSERT INTO schema_version VALUES (0)")
            ()
        in
        0
  in
  if current > Schema.version then
    fail
      (Db
         (Printf.sprintf
            "the database has schema version %d; this keystile knows up to %d"
            current Schema.version))
  else
    let rec apply v = function
      | [] -> Lwt.return (Ok ())
      | (m : Schema.migration) :: rest ->
          if v <= current then apply (v + 1) rest
          else
            let stmts = if postgres then m.postgres else m.sqlite in
            let*? () =
              transaction
                (module C)
                (fun () ->
                  let*? () =
                    List.fold_left
                      (fun acc stmt ->
                        let*? () = acc in
                        C.exec ((T.unit ->. T.unit) ~oneshot:true stmt) ())
                      (Lwt.return (Ok ())) stmts
                  in
                  C.exec
                    ((T.int ->. T.unit) "UPDATE schema_version SET version = ?")
                    v)
            in
            apply (v + 1) rest
    in
    apply 1 Schema.migrations

(* On PostgreSQL, servers that start together migrate one after the other:
   the first applies the migrations, the others find them applied. *)
let migrate_locked (module C : Caqti_lwt.CONNECTION) =
  if not (is_postgres (module C)) then migrate (module C)
  else
    let lock what =
      C.find
        ((T.int ->! T.int)
           (Printf.sprintf "SELECT count(*) FROM (SELECT %s(?)) AS l" what))
        migration_lock
    in
    let*? _ = lock "pg_advisory_lock" in
    Lwt.bind (migrate (module C)) @@ fun r ->
    Lwt.map
      (fun unlocked ->
        match (r, unlocked) with
        | Error e, _ -> Error e
        | Ok (), Error e -> Error e
        | Ok (), Ok _ -> Ok ())
      (lock "pg_advisory_unlock")

let no_redact s = s

let open_file path =
  (try
     if not (Sys.file_exists path) then
       Unix.close (Unix.openfile path [ Unix.O_CREAT; Unix.O_WRONLY ] 0o600)
   with Unix.Unix_error (e, _, _) -> ignore (Unix.error_message e));
  (* A connection waits up to 5 s for a lock that another one holds. *)
  let uri =
    Uri.make ~scheme:"sqlite3" ~path
      ~query:[ ("create", [ "true" ]); ("busy_timeout", [ "5000" ]) ]
      ()
  in
  (* caqti uses one connection at a time for SQLite. It would close that
     connection after 100 uses and open the next one while the old one still
     closes; keep it instead. *)
  let pool_config =
    Caqti_pool_config.create ~max_size:1 ~max_use_count:None ()
  in
  match Caqti_lwt_unix.connect_pool ~pool_config ~post_connect:pragmas uri with
  | Error e -> Lwt.return (Error (of_caqti e))
  | Ok pool ->
      let t = { pool; redact = no_redact } in
      let*? () = use t wal in
      let+? () = use t migrate in
      t

let open_read_only path =
  let uri =
    Uri.make ~scheme:"sqlite3" ~path
      ~query:[ ("write", [ "false" ]); ("busy_timeout", [ "5000" ]) ]
      ()
  in
  let pool_config =
    Caqti_pool_config.create ~max_size:1 ~max_use_count:None ()
  in
  match Caqti_lwt_unix.connect_pool ~pool_config ~post_connect:pragmas uri with
  | Error e -> Lwt.return (Error (of_caqti e))
  | Ok pool -> Lwt.return (Ok { pool; redact = no_redact })

(* PostgreSQL *)

let is_postgres_url uri =
  match Uri.scheme uri with
  | Some ("postgresql" | "postgres") -> true
  | _ -> false

(* The query parameters of a connection string that hold secrets. *)
let secret_params = [ "password"; "sslpassword" ]

(* The secrets of a connection string, in every form that a message may show
   them: the password of the user information, and the secret parameters, as
   given, as decoded, and as encoded again (caqti prints the URL with the
   query encoded again). *)
let url_secrets uri =
  let raw =
    match Uri.userinfo ~pct_encoder:(Uri.pct_encoder ()) uri with
    | Some ui -> (
        match String.index_opt ui ':' with
        | Some i -> [ String.sub ui (i + 1) (String.length ui - i - 1) ]
        | None -> [])
    | None -> []
  in
  let decoded = Option.to_list (Uri.password uri) in
  let params = List.filter_map (Uri.get_query_param uri) secret_params in
  let encoded = List.map (Uri.pct_encode ~component:`Query_value) params in
  let raw_params =
    match Uri.verbatim_query uri with
    | None -> []
    | Some q ->
        List.filter_map
          (fun kv ->
            match String.index_opt kv '=' with
            | Some i when List.mem (String.sub kv 0 i) secret_params ->
                Some (String.sub kv (i + 1) (String.length kv - i - 1))
            | _ -> None)
          (String.split_on_char '&' q)
  in
  List.sort_uniq compare
    (List.filter
       (fun s -> s <> "")
       (raw @ decoded @ params @ encoded @ raw_params))

(* Replaces every occurrence of [secret] in [s] with ***. *)
let replace_all ~secret s =
  let n = String.length secret in
  let b = Buffer.create (String.length s) in
  let rec go i =
    if i > String.length s - n then
      Buffer.add_string b (String.sub s i (String.length s - i))
    else if String.sub s i n = secret then (
      Buffer.add_string b "***";
      go (i + n))
    else (
      Buffer.add_char b s.[i];
      go (i + 1))
  in
  go 0;
  Buffer.contents b

(* Uri would percent-encode ***: put a marker in the URL, then replace it. *)
let redacted_marker = "KEYSTILEREDACTED"

let redacted_url uri =
  let uri =
    match Uri.password uri with
    | Some _ -> Uri.with_password uri (Some redacted_marker)
    | None -> uri
  in
  let uri =
    List.fold_left
      (fun uri p ->
        match Uri.get_query_param uri p with
        | Some _ ->
            Uri.add_query_param'
              (Uri.remove_query_param uri p)
              (p, redacted_marker)
        | None -> uri)
      uri secret_params
  in
  replace_all ~secret:redacted_marker (Uri.to_string uri)

let redactor uri =
  let secrets = url_secrets uri in
  (* Longer secrets first, so that a shorter one inside it does not leave a
     part of it. *)
  let secrets =
    List.sort (fun a b -> compare (String.length b) (String.length a)) secrets
  in
  fun s -> List.fold_left (fun s secret -> replace_all ~secret s) s secrets

let pool_size = 10

let open_postgres ~read_only uri =
  let redact = redactor uri in
  if not (is_postgres_url uri) then
    Lwt.return
      (Error
         (Invalid
            (Printf.sprintf
               "a database URL starts with postgresql:// or postgres://, not \
                %s:"
               (Option.value (Uri.scheme uri) ~default:"(none)"))))
  else
    let uri = Uri.with_scheme uri (Some "postgresql") in
    (* Settings of every connection, in libpq's options rather than SET
       commands: caqti reconnects a lost connection with them, without
       running anything after. Statements see what was committed before them,
       whatever the server's default is (see [transaction]); doctor's
       transactions are read-only. *)
    let settings =
      "-c default_transaction_isolation=read\\ committed"
      :: (if read_only then [ "-c default_transaction_read_only=on" ] else [])
    in
    let uri =
      let given = Option.to_list (Uri.get_query_param uri "options") in
      Uri.add_query_param'
        (Uri.remove_query_param uri "options")
        ("options", String.concat " " (given @ settings))
    in
    let pool_config = Caqti_pool_config.create ~max_size:pool_size () in
    match Caqti_lwt_unix.connect_pool ~pool_config uri with
    | Error e -> Lwt.return (Error (redact_error redact (of_caqti e)))
    | Ok pool ->
        let t = { pool; redact } in
        if read_only then Lwt.return (Ok t)
        else
          let+? () = use t migrate_locked in
          t

let open_url uri = open_postgres ~read_only:false uri
let open_url_read_only uri = open_postgres ~read_only:true uri
let close t = Caqti_lwt_unix.Pool.drain t.pool
let latest_schema_version = Schema.version

let schema_version pool =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find ((T.unit ->! T.int) "SELECT version FROM schema_version") ())

(* Master key and CA *)

type master_key = {
  kdf : string;
  kdf_params : string;
  salt : string;
  wrapped_dek : string;
}

let master_key_t =
  T.product (fun kdf kdf_params salt wrapped_dek ->
      { kdf; kdf_params; salt; wrapped_dek })
  @@ T.proj T.string (fun m -> m.kdf)
  @@ T.proj T.string (fun m -> m.kdf_params)
  @@ T.proj T.octets (fun m -> m.salt)
  @@ T.proj T.octets (fun m -> m.wrapped_dek)
  @@ T.proj_end

let find_master_key (module C : Caqti_lwt.CONNECTION) =
  C.find_opt
    ((T.unit ->? master_key_t)
       "SELECT kdf, kdf_params, salt, wrapped_dek FROM master_key WHERE id = 1")
    ()

let write_master_key (module C : Caqti_lwt.CONNECTION) m =
  record "master_password.set" ~target_kind:"instance";
  C.exec
    ((T.t2 master_key_t time ->. T.unit)
       {|INSERT INTO master_key (id, kdf, kdf_params, salt, wrapped_dek, created_at)
         VALUES (1, ?, ?, ?, ?, ?)
         ON CONFLICT (id) DO UPDATE SET
           kdf = excluded.kdf, kdf_params = excluded.kdf_params,
           salt = excluded.salt, wrapped_dek = excluded.wrapped_dek|})
    (m, now ())

let get_master_key pool = use pool find_master_key
let set_master_key pool m = write pool (fun c -> write_master_key c m)

let replace_master_key pool ~old m =
  write pool (fun c ->
      let*? current = find_master_key c in
      if current <> Some old then Lwt.return (Ok false)
      else
        let+? () = write_master_key c m in
        true)

(* One statement, so that of inits run at once only one writes the key;
   only that one is recorded. *)
let create_master_key pool m =
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let+? id =
        C.find_opt
          ((T.t2 master_key_t time ->? T.int)
             {|INSERT INTO master_key (id, kdf, kdf_params, salt, wrapped_dek, created_at)
               VALUES (1, ?, ?, ?, ?, ?)
               ON CONFLICT (id) DO NOTHING
               RETURNING id|})
          (m, now ())
      in
      if id <> None then record "master_password.set" ~target_kind:"instance";
      id <> None)

type ca = { cert_pem : string; key_ciphertext : string }

let get_ca pool =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.unit ->? T.t2 T.string T.octets)
           "SELECT cert_pem, key_ciphertext FROM ca WHERE id = 1")
        ())
  |> Lwt_result.map
       (Option.map (fun (cert_pem, key_ciphertext) ->
            { cert_pem; key_ciphertext }))

let set_ca pool { cert_pem; key_ciphertext } =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.exec
        ((T.t3 T.string T.octets time ->. T.unit)
           {|INSERT INTO ca (id, cert_pem, key_ciphertext, created_at) VALUES (1, ?, ?, ?)
             ON CONFLICT (id) DO UPDATE SET
               cert_pem = excluded.cert_pem, key_ciphertext = excluded.key_ciphertext|})
        (cert_pem, key_ciphertext, now ()))

(* Users *)

type user = {
  id : string;
  email : string;
  password_hash : string;
  instance_role : Role.instance;
  created_at : Ptime.t;
}

let user_t =
  T.product (fun id email password_hash instance_role created_at ->
      { id; email; password_hash; instance_role; created_at })
  @@ T.proj T.string (fun (u : user) -> u.id)
  @@ T.proj T.string (fun u -> u.email)
  @@ T.proj T.string (fun u -> u.password_hash)
  @@ T.proj instance_role (fun u -> u.instance_role)
  @@ T.proj time (fun (u : user) -> u.created_at)
  @@ T.proj_end

let user_cols = "u.id, u.email, u.password_hash, u.instance_role, u.created_at"

let not_found what = function
  | Some x -> Lwt.return (Ok x)
  | None -> fail (Not_found what)

(* [role] is always 'owner': the role is [instance_role] (migration 9). *)
let create_user pool ~email ~password_hash ~instance_role =
  let u =
    { id = new_id (); email; password_hash; instance_role; created_at = now () }
  in
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      record "user.create" ~target_kind:"user" ~target_id:u.id
        ~target_name:email
        ~changes:
          [
            ("email", `String email);
            ("instance_role", `String (Role.string_of_instance instance_role));
          ];
      C.exec
        ((user_t ->. T.unit)
           "INSERT INTO users (id, email, password_hash, instance_role, \
            created_at, role) VALUES (?, ?, ?, ?, ?, 'owner')")
        u)
  |> Lwt_result.map (fun () -> u)

let find_user (module C : Caqti_lwt.CONNECTION) id =
  let*? u =
    C.find_opt
      ((T.string ->? user_t)
         ("SELECT " ^ user_cols ^ " FROM users u WHERE u.id = ?"))
      id
  in
  not_found "user" u

let get_user pool id = use pool (fun c -> find_user c id)

(* Emails are compared without case, in SQL that does not rely on the
   collation of the column. *)
(* Emails compare with ASCII letters folded, as SQLite's NOCASE does. lower()
   of the column does the same in both databases (on PostgreSQL, the column is
   COLLATE "C"); the parameter is folded here, since PostgreSQL's lower() of
   it would use the database's collation, which may fold more. *)
let find_user_by_email pool email =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.string ->? user_t)
           ("SELECT " ^ user_cols ^ " FROM users u WHERE lower(u.email) = ?"))
        (String.lowercase_ascii email))

let list_users pool =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.unit ->* user_t)
           ("SELECT " ^ user_cols ^ " FROM users u ORDER BY lower(u.email)"))
        ())

let count_owners (module C : Caqti_lwt.CONNECTION) =
  C.find
    ((T.unit ->! T.int)
       "SELECT count(*) FROM users WHERE instance_role = 'owner'")
    ()

(* What a user made on a vault ends when the user is no longer a member:
   [Usable] in spec/Keystile.tla needs the creator of a session to be a
   member. *)
let revoke_made_by (module C : Caqti_lwt.CONNECTION) ?vault_id ~user_id ~now ()
    =
  let*? () =
    C.exec
      ((T.t3 time T.string (T.option T.string) ->. T.unit)
         {|UPDATE sessions SET revoked_at = $1
           WHERE created_by = $2 AND revoked_at IS NULL
             AND (CAST($3 AS TEXT) IS NULL OR vault_id = $3)|})
      (now, user_id, vault_id)
  in
  C.exec
    ((T.t2 T.string (T.option T.string) ->. T.unit)
       {|DELETE FROM run_tokens
         WHERE created_by = $1 AND (CAST($2 AS TEXT) IS NULL OR vault_id = $2)|})
    (user_id, vault_id)

(* An owner's agent tokens end when the user is deleted or is no longer an
   owner. *)
let revoke_agent_tokens_of (module C : Caqti_lwt.CONNECTION) ~user_id ~reason =
  let*? tokens =
    C.collect_list
      ((T.string ->* T.t3 T.string T.string T.string)
         {|SELECT t.id, t.name, a.name FROM agent_tokens t
           JOIN agents a ON a.id = t.agent_id WHERE t.created_by = ?|})
      user_id
  in
  List.iter
    (fun (id, name, agent) ->
      record "agent_token.delete" ~target_kind:"agent_token" ~target_id:id
        ~target_name:name
        ~changes:[ ("agent", `String agent); ("reason", `String reason) ])
    tokens;
  C.exec
    ((T.string ->. T.unit) "DELETE FROM agent_tokens WHERE created_by = ?")
    user_id

(* The link URLs that the user made and nobody has used. When the user is no
   longer an owner, [usable_link_url] refuses them already, and they stay
   refused if the user is an owner again. Those that expired are no loss to
   record or to count. *)
let revoke_link_urls_of (module C : Caqti_lwt.CONNECTION) ~user_id ~reason =
  let*? urls =
    C.collect_list
      ((T.t2 T.string time ->* T.t2 T.string T.string)
         {|SELECT u.id, u.email FROM identity_link_urls l
           JOIN users u ON u.id = l.user_id
           WHERE l.created_by = ? AND l.expires_at > ?
           ORDER BY l.created_at, l.id|})
      (user_id, now ())
  in
  List.iter
    (fun (id, email) ->
      record "user.link_url_delete" ~target_kind:"user" ~target_id:id
        ~target_name:email
        ~changes:[ ("reason", `String reason) ])
    urls;
  let+? () =
    C.exec
      ((T.string ->. T.unit)
         "DELETE FROM identity_link_urls WHERE created_by = ?")
      user_id
  in
  List.length urls

let delete_user pool id =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? u = find_user c id in
          let*? owners = count_owners c in
          if u.instance_role = Role.Owner && owners <= 1 then
            fail (Conflict "the last owner cannot be deleted")
          else (
            record "user.delete" ~target_kind:"user" ~target_id:id
              ~target_name:u.email;
            (* Each of the user's vaults shows that it lost a member. *)
            let*? vaults =
              C.collect_list
                ((T.string ->* T.t2 T.string T.string)
                   "SELECT vault_id, role FROM vault_members WHERE user_id = ?")
                id
            in
            List.iter
              (fun (vault_id, role) ->
                record "member.remove" ~vault_id ~target_kind:"user"
                  ~target_id:id ~target_name:u.email
                  ~changes:
                    [
                      ("role", `String role); ("reason", `String "user.delete");
                    ])
              vaults;
            let*? () = revoke_made_by c ~user_id:id ~now:(now ()) () in
            let*? () =
              revoke_agent_tokens_of c ~user_id:id ~reason:"user.delete"
            in
            let*? (_ : int) =
              revoke_link_urls_of c ~user_id:id ~reason:"user.delete"
            in
            C.exec ((T.string ->. T.unit) "DELETE FROM users WHERE id = ?") id)))

let set_instance_role pool id role =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? u = find_user c id in
          let*? owners = count_owners c in
          if u.instance_role = Role.Owner && role <> Role.Owner && owners <= 1
          then fail (Conflict "the last owner cannot stop being an owner")
          else (
            if role <> u.instance_role then
              record "user.role" ~target_kind:"user" ~target_id:id
                ~target_name:u.email
                ~changes:
                  [
                    ( "instance_role",
                      from_to
                        (`String (Role.string_of_instance u.instance_role))
                        (`String (Role.string_of_instance role)) );
                  ];
            let*? () =
              if u.instance_role = Role.Owner && role <> Role.Owner then
                let*? () =
                  revoke_agent_tokens_of c ~user_id:id ~reason:"user.role"
                in
                let+? (_ : int) =
                  revoke_link_urls_of c ~user_id:id ~reason:"user.role"
                in
                ()
              else Lwt.return (Ok ())
            in
            let+? () =
              C.exec
                ((T.t2 instance_role T.string ->. T.unit)
                   "UPDATE users SET instance_role = ? WHERE id = ?")
                (role, id)
            in
            { u with instance_role = role })))

(* The user's email, for the record. *)
let user_email (module C : Caqti_lwt.CONNECTION) user_id =
  C.find_opt
    ((T.string ->? T.string) "SELECT email FROM users WHERE id = ?")
    user_id

(* The user's other UI sessions and unused link URLs end in the same
   transaction. *)
let change_password pool ~user_id ~keep_hash hash =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let*? email = user_email c user_id in
      record "user.password" ~target_kind:"user" ~target_id:user_id
        ?target_name:email;
      let*? () =
        C.exec
          ((T.t2 T.string T.string ->. T.unit)
             "UPDATE users SET password_hash = ? WHERE id = ?")
          (hash, user_id)
      in
      let*? link_urls =
        revoke_link_urls_of c ~user_id ~reason:"user.password"
      in
      let+? () =
        C.exec
          ((T.t2 T.string T.string ->. T.unit)
             "DELETE FROM ui_sessions WHERE user_id = ? AND token_hash <> ?")
          (user_id, Option.value keep_hash ~default:"")
      in
      link_urls)

(* A failed attempt to confirm an action: only a record, which says why, and
   which is kept whatever became of the user's access meanwhile. *)
let record_failed_reauth pool ~user_id ~reason =
  Lwt.with_value access_key None @@ fun () ->
  write pool (fun c ->
      let+? email = user_email c user_id in
      record "user.reauth_fail" ~target_kind:"user" ~target_id:user_id
        ?target_name:email
        ~changes:[ ("reason", `String reason) ])

let create_ui_session pool ~user_id ~token_hash ~expires_at =
  let n = now () in
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let*? email = user_email c user_id in
      record "user.log_in" ~target_kind:"user" ~target_id:user_id
        ?target_name:email;
      C.exec
        ((T.t6 T.string T.string T.string time time time ->. T.unit)
           {|INSERT INTO ui_sessions (id, user_id, token_hash, created_at, last_seen_at, expires_at)
             VALUES (?, ?, ?, ?, ?, ?)|})
        (new_id (), user_id, token_hash, n, n, expires_at))

let find_ui_session ?idle_since ?(touch = true) pool ~token_hash ~now =
  let idle_since = Option.value idle_since ~default:Ptime.epoch in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? u =
        C.find_opt
          ((T.t3 T.string time time ->? user_t)
             ("SELECT " ^ user_cols
            ^ " FROM ui_sessions s JOIN users u ON u.id = s.user_id WHERE \
               s.token_hash = ? AND s.expires_at > ? AND s.last_seen_at > ?"))
          (token_hash, now, idle_since)
      in
      match u with
      | None -> Lwt.return (Ok None)
      | Some u when not touch -> Lwt.return (Ok (Some u))
      | Some u ->
          let+? () =
            C.exec
              ((T.t2 time T.string ->. T.unit)
                 "UPDATE ui_sessions SET last_seen_at = ? WHERE token_hash = ?")
              (now, token_hash)
          in
          Some u)

let delete_ui_session pool ~token_hash =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let user_id =
        Option.map (fun a -> a.actor_id) (Lwt.get actor_key) |> Option.join
      in
      let*? email =
        match user_id with
        | Some id -> user_email c id
        | None -> Lwt.return (Ok None)
      in
      record "user.log_out" ~target_kind:"user" ?target_id:user_id
        ?target_name:email;
      C.exec
        ((T.string ->. T.unit) "DELETE FROM ui_sessions WHERE token_hash = ?")
        token_hash)

(* Identities at an OpenID Connect provider *)

type identity = {
  id : string;
  user_id : string;
  issuer : string;
  subject : string;
  email : string option;
  created_at : Ptime.t;
  last_login_at : Ptime.t option;
}

let identity_t =
  T.product (fun id user_id issuer subject email created_at last_login_at ->
      { id; user_id; issuer; subject; email; created_at; last_login_at })
  @@ T.proj T.string (fun (i : identity) -> i.id)
  @@ T.proj T.string (fun (i : identity) -> i.user_id)
  @@ T.proj T.string (fun (i : identity) -> i.issuer)
  @@ T.proj T.string (fun (i : identity) -> i.subject)
  @@ T.proj (T.option T.string) (fun (i : identity) -> i.email)
  @@ T.proj time (fun (i : identity) -> i.created_at)
  @@ T.proj (T.option time) (fun (i : identity) -> i.last_login_at)
  @@ T.proj_end

let identity_cols =
  "id, user_id, issuer, subject, email, created_at, last_login_at"

let record_identity action (i : identity) =
  record action ~target_kind:"identity" ~target_id:i.id
    ~changes:[ ("user_id", `String i.user_id); ("issuer", `String i.issuer) ]

let link_identity pool ~user_id ~issuer ~subject ~email =
  let i =
    {
      id = new_id ();
      user_id;
      issuer;
      subject;
      email;
      created_at = now ();
      last_login_at = None;
    }
  in
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      record_identity "identity.link" i;
      C.exec
        ((identity_t ->. T.unit)
           ("INSERT INTO user_identities (" ^ identity_cols
          ^ ") VALUES (?, ?, ?, ?, ?, ?, ?)"))
        i)
  |> Lwt_result.map (fun () -> i)

let login_identity pool ~issuer ~subject ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? u =
        C.find_opt
          ((T.t2 T.string T.string ->? user_t)
             ("SELECT " ^ user_cols
            ^ " FROM user_identities i JOIN users u ON u.id = i.user_id WHERE \
               i.issuer = ? AND i.subject = ?"))
          (issuer, subject)
      in
      match u with
      | None -> Lwt.return (Ok None)
      | Some u ->
          let+? () =
            C.exec
              ((T.t3 time T.string T.string ->. T.unit)
                 "UPDATE user_identities SET last_login_at = ? WHERE issuer = \
                  ? AND subject = ?")
              (now, issuer, subject)
          in
          Some u)

(* A user made at the first login of an identity: in one transaction that
   takes the write lock, so that two logins of the same identity at once, on
   one server or several, make one user; the unique (issuer, subject) of
   user_identities stops a second one too. The role is always no-access. The
   email is never used to find a user: one that another user has already is
   a conflict. *)
let create_oidc_user pool ~id ~email ~password_hash ~issuer ~subject
    ~identity_email ~now:at =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? linked =
            C.find_opt
              ((T.t2 T.string T.string ->? user_t)
                 ("SELECT " ^ user_cols
                ^ " FROM user_identities i JOIN users u ON u.id = i.user_id \
                   WHERE i.issuer = ? AND i.subject = ?"))
              (issuer, subject)
          in
          match linked with
          | Some u ->
              let+? () =
                C.exec
                  ((T.t3 time T.string T.string ->. T.unit)
                     "UPDATE user_identities SET last_login_at = ? WHERE \
                      issuer = ? AND subject = ?")
                  (at, issuer, subject)
              in
              `Existing u
          | None -> (
              let*? taken =
                C.find_opt
                  ((T.string ->? T.string)
                     "SELECT id FROM users WHERE lower(email) = ?")
                  (String.lowercase_ascii email)
              in
              match taken with
              | Some _ -> fail (Conflict "the email belongs to another user")
              | None ->
                  let u : user =
                    {
                      id;
                      email;
                      password_hash;
                      instance_role = Role.No_access;
                      created_at = at;
                    }
                  in
                  let i : identity =
                    {
                      id = new_id ();
                      user_id = id;
                      issuer;
                      subject;
                      email = identity_email;
                      created_at = at;
                      last_login_at = Some at;
                    }
                  in
                  record "user.create" ~target_kind:"user" ~target_id:id
                    ~target_name:email
                    ~changes:
                      [
                        ("email", `String email);
                        ( "instance_role",
                          `String (Role.string_of_instance Role.No_access) );
                        ("via", `String "oidc");
                        ("issuer", `String issuer);
                      ];
                  record_identity "identity.link" i;
                  let*? () =
                    C.exec
                      ((user_t ->. T.unit)
                         "INSERT INTO users (id, email, password_hash, \
                          instance_role, created_at, role) VALUES (?, ?, ?, ?, \
                          ?, 'owner')")
                      u
                  in
                  let+? () =
                    C.exec
                      ((identity_t ->. T.unit)
                         ("INSERT INTO user_identities (" ^ identity_cols
                        ^ ") VALUES (?, ?, ?, ?, ?, ?, ?)"))
                      i
                  in
                  `Created u)))

let list_identities ?user_id pool =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      match user_id with
      | Some u ->
          C.collect_list
            ((T.string ->* identity_t)
               ("SELECT " ^ identity_cols
              ^ " FROM user_identities WHERE user_id = ? ORDER BY created_at"))
            u
      | None ->
          C.collect_list
            ((T.unit ->* identity_t)
               ("SELECT " ^ identity_cols
              ^ " FROM user_identities ORDER BY created_at"))
            ())

let affected (p : (int, [< Caqti_error.t | `Unsupported ]) result Lwt.t) =
  Lwt.map
    (Result.map_error (function
      | `Unsupported -> `K (Db "unsupported")
      | #Caqti_error.t as e -> (e :> perr)))
    p

let delete_identity ?(keep_hash = "") pool ~user_id id =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? n =
            affected
              (C.exec_with_affected_count
                 ((T.t2 T.string T.string ->. T.unit)
                    "DELETE FROM user_identities WHERE id = ? AND user_id = ?")
                 (id, user_id))
          in
          if n = 0 then fail (Not_found "identity")
          else (
            record "identity.delete" ~target_kind:"identity" ~target_id:id
              ~changes:[ ("user_id", `String user_id) ];
            let*? (_ : int) =
              revoke_link_urls_of c ~user_id ~reason:"identity.delete"
            in
            C.exec
              ((T.t2 T.string T.string ->. T.unit)
                 "DELETE FROM ui_sessions WHERE user_id = ? AND token_hash <> ?")
              (user_id, keep_hash))))

type link_url = {
  id : string;
  user_id : string;
  email : string;
  created_by_email : string;
  created_at : Ptime.t;
  expires_at : Ptime.t;
}

let link_url_t =
  T.product (fun id user_id email created_by_email created_at expires_at ->
      { id; user_id; email; created_by_email; created_at; expires_at })
  @@ T.proj T.string (fun (l : link_url) -> l.id)
  @@ T.proj T.string (fun (l : link_url) -> l.user_id)
  @@ T.proj T.string (fun (l : link_url) -> l.email)
  @@ T.proj T.string (fun (l : link_url) -> l.created_by_email)
  @@ T.proj time (fun (l : link_url) -> l.created_at)
  @@ T.proj time (fun (l : link_url) -> l.expires_at)
  @@ T.proj_end

let link_url_select =
  {|SELECT l.id, l.user_id, u.email, c.email, l.created_at, l.expires_at
     FROM identity_link_urls l
     JOIN users u ON u.id = l.user_id
     JOIN users c ON c.id = l.created_by|}

let create_link_url pool ~user_id ~token_hash ~created_by ~expires_at =
  let id = new_id () in
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? () =
        C.exec
          ((T.t6 T.string T.string T.string T.string time time ->. T.unit)
             {|INSERT INTO identity_link_urls (id, user_id, token_hash, created_by, created_at, expires_at)
               VALUES (?, ?, ?, ?, ?, ?)|})
          (id, user_id, token_hash, created_by, now (), expires_at)
      in
      let+? l =
        C.find
          ((T.string ->! link_url_t) (link_url_select ^ " WHERE l.id = ?"))
          id
      in
      record "user.link_url" ~target_kind:"user" ~target_id:user_id
        ~target_name:l.email
        ~changes:[ ("expires_at", time_json expires_at) ];
      l)

(* Those that work at $1: not expired, and made by a user who is still an
   owner, so not by one who was deleted, which leaves no [created_by]. *)
let usable_link_urls =
  link_url_select ^ " WHERE c.instance_role = 'owner' AND l.expires_at > $1"

let usable_link_url (module C : Caqti_lwt.CONNECTION) ~by value ~now =
  let column = match by with `Id -> "l.id" | `Hash -> "l.token_hash" in
  C.find_opt
    ((T.t2 time T.string ->? link_url_t)
       (usable_link_urls ^ " AND " ^ column ^ " = $2"))
    (now, value)

let find_link_url pool ~token_hash ~now =
  use pool (fun c -> usable_link_url c ~by:`Hash token_hash ~now)

let list_link_urls ?user_id pool ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.t2 time (T.option T.string) ->* link_url_t)
           (usable_link_urls
          ^ " AND (CAST($2 AS TEXT) IS NULL OR l.user_id = $2) ORDER BY \
             l.created_at, l.id"))
        (now, user_id))

let delete_link_url ?user_id pool ~now id =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let*? found = usable_link_url c ~by:`Id id ~now in
      match found with
      | Some l when Option.value user_id ~default:l.user_id = l.user_id ->
          record "user.link_url_delete" ~target_kind:"user" ~target_id:l.user_id
            ~target_name:l.email
            ~changes:[ ("expires_at", time_json l.expires_at) ];
          C.exec
            ((T.string ->. T.unit) "DELETE FROM identity_link_urls WHERE id = ?")
            id
      | _ -> fail (Not_found "link URL"))

let count_link_urls pool ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((time ->* T.t2 T.string T.int)
           {|SELECT created_by, count(*) FROM identity_link_urls
             WHERE created_by IS NOT NULL AND expires_at > ?
             GROUP BY created_by|})
        now)

let redeem_link_url pool ~id ~now ~issuer ~subject ~email =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? l = usable_link_url (module C) ~by:`Id id ~now in
          match l with
          | None -> fail (Not_found "link URL")
          | Some l ->
              let*? () =
                C.exec
                  ((T.string ->. T.unit)
                     "DELETE FROM identity_link_urls WHERE id = ?")
                  id
              in
              let i =
                {
                  id = new_id ();
                  user_id = l.user_id;
                  issuer;
                  subject;
                  email;
                  created_at = now;
                  last_login_at = None;
                }
              in
              record_identity "identity.link" i;
              let+? () =
                C.exec
                  ((identity_t ->. T.unit)
                     ("INSERT INTO user_identities (" ^ identity_cols
                    ^ ") VALUES (?, ?, ?, ?, ?, ?, ?)"))
                  i
              in
              i))

type api_token = {
  id : string;
  user_id : string;
  name : string;
  created_at : Ptime.t;
  last_used_at : Ptime.t option;
  expires_at : Ptime.t option;
}

let api_token_t =
  T.product (fun id user_id name created_at last_used_at expires_at ->
      { id; user_id; name; created_at; last_used_at; expires_at })
  @@ T.proj T.string (fun (t : api_token) -> t.id)
  @@ T.proj T.string (fun (t : api_token) -> t.user_id)
  @@ T.proj T.string (fun (t : api_token) -> t.name)
  @@ T.proj time (fun (t : api_token) -> t.created_at)
  @@ T.proj (T.option time) (fun (t : api_token) -> t.last_used_at)
  @@ T.proj (T.option time) (fun (t : api_token) -> t.expires_at)
  @@ T.proj_end

let create_api_token pool ~user_id ~name ~token_hash ~expires_at =
  let tok =
    {
      id = new_id ();
      user_id;
      name;
      created_at = now ();
      last_used_at = None;
      expires_at;
    }
  in
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      record "token.create" ~target_kind:"api_token" ~target_id:tok.id
        ~target_name:name
        ~changes:
          [
            ("user_id", `String user_id);
            ("name", `String name);
            ("expires_at", opt_json time_json expires_at);
          ];
      C.exec
        ((T.t2 api_token_t T.string ->. T.unit)
           {|INSERT INTO api_tokens (id, user_id, name, created_at, last_used_at, expires_at, token_hash)
             VALUES (?, ?, ?, ?, ?, ?, ?)|})
        (tok, token_hash))
  |> Lwt_result.map (fun () -> tok)

let list_api_tokens pool ~user_id =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.string ->* api_token_t)
           {|SELECT id, user_id, name, created_at, last_used_at, expires_at
             FROM api_tokens WHERE user_id = ? ORDER BY created_at|})
        user_id)

let delete_api_token pool ~user_id id =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      record "token.delete" ~target_kind:"api_token" ~target_id:id
        ~changes:[ ("user_id", `String user_id) ];
      let*? n =
        C.exec_with_affected_count
          ((T.t2 T.string T.string ->. T.unit)
             "DELETE FROM api_tokens WHERE id = ? AND user_id = ?")
          (id, user_id)
        |> Lwt.map
             (Result.map_error (function
               | `Unsupported -> `K (Db "unsupported")
               | #Caqti_error.t as e -> (e :> perr)))
      in
      if n = 0 then fail (Not_found "API token")
      else
        let+? (_ : int) =
          revoke_link_urls_of c ~user_id ~reason:"token.delete"
        in
        ())

let find_api_token pool ~token_hash ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? u =
        C.find_opt
          ((T.t2 T.string time ->? T.t2 user_t T.string)
             ("SELECT " ^ user_cols
            ^ ", t.id FROM api_tokens t JOIN users u ON u.id = t.user_id WHERE \
               t.token_hash = ? AND (t.expires_at IS NULL OR t.expires_at > ?)"
             ))
          (token_hash, now)
      in
      match u with
      | None -> Lwt.return (Ok None)
      | Some u ->
          let+? () =
            C.exec
              ((T.t2 time T.string ->. T.unit)
                 "UPDATE api_tokens SET last_used_at = ? WHERE token_hash = ?")
              (now, token_hash)
          in
          Some u)

(* Vaults *)

type vault = {
  id : string;
  name : string;
  policy : Decision.policy;
  created_at : Ptime.t;
  updated_at : Ptime.t;
  proposals_enabled : bool;
}

let vault_t =
  T.product (fun id name policy created_at updated_at proposals_enabled ->
      { id; name; policy; created_at; updated_at; proposals_enabled })
  @@ T.proj T.string (fun (v : vault) -> v.id)
  @@ T.proj T.string (fun (v : vault) -> v.name)
  @@ T.proj policy (fun v -> v.policy)
  @@ T.proj time (fun (v : vault) -> v.created_at)
  @@ T.proj time (fun (v : vault) -> v.updated_at)
  @@ T.proj T.bool (fun (v : vault) -> v.proposals_enabled)
  @@ T.proj_end

let vault_cols =
  "v.id, v.name, v.unmatched_host_policy, v.created_at, v.updated_at, \
   v.proposals_enabled"

let valid_slug what name =
  match Name.validate_slug name with
  | Ok _ -> Lwt.return (Ok ())
  | Error e -> fail (Invalid (what ^ " name " ^ e))

let conflict_as what r =
  Lwt.map (function Error (Conflict _) -> Error (Conflict what) | r -> r) r

(* The user who creates a vault becomes its admin. *)
let create_vault ?created_by ?(proposals_enabled = true) pool ~name ~policy =
  let n = now () in
  let v =
    {
      id = new_id ();
      name;
      policy;
      created_at = n;
      updated_at = n;
      proposals_enabled;
    }
  in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? () = valid_slug "vault" name in
      transaction
        (module C)
        (fun () ->
          record "vault.create" ~vault_id:v.id ~vault_name:name
            ~target_kind:"vault" ~target_id:v.id ~target_name:name
            ~changes:
              [
                ("name", `String name);
                ( "unmatched_host_policy",
                  `String (Decision.string_of_policy policy) );
                ("proposals_enabled", `Bool proposals_enabled);
              ];
          let*? () =
            C.exec
              ((vault_t ->. T.unit)
                 "INSERT INTO vaults (id, name, unmatched_host_policy, \
                  created_at, updated_at, proposals_enabled) VALUES (?, ?, ?, \
                  ?, ?, ?)")
              v
          in
          match created_by with
          | None -> Lwt.return (Ok ())
          | Some user_id ->
              C.exec
                ((T.t4 T.string T.string T.string time ->. T.unit)
                   "INSERT INTO vault_members (vault_id, user_id, role, \
                    created_by, created_at) VALUES (?, ?, 'admin', ?, ?)")
                (v.id, user_id, user_id, n)))
  |> conflict_as ("a vault named " ^ name ^ " already exists")
  |> Lwt_result.map (fun () -> v)

let list_vaults ?member pool =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      match member with
      | None ->
          C.collect_list
            ((T.unit ->* vault_t)
               ("SELECT " ^ vault_cols ^ " FROM vaults v ORDER BY v.name"))
            ()
      | Some user_id ->
          C.collect_list
            ((T.string ->* vault_t)
               ("SELECT " ^ vault_cols
              ^ " FROM vaults v JOIN vault_members m ON m.vault_id = v.id \
                 WHERE m.user_id = ? ORDER BY v.name"))
            user_id)

(* Members of vaults *)

type member = {
  user_id : string;
  email : string;
  role : Role.vault;
  created_at : Ptime.t;
}

let member_t =
  T.product (fun user_id email role created_at ->
      { user_id; email; role; created_at })
  @@ T.proj T.string (fun (m : member) -> m.user_id)
  @@ T.proj T.string (fun (m : member) -> m.email)
  @@ T.proj vault_role_t (fun (m : member) -> m.role)
  @@ T.proj time (fun (m : member) -> m.created_at)
  @@ T.proj_end

let member_cols = "m.user_id, u.email, m.role, m.created_at"

let vault_role pool ~vault_id ~user_id =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.t2 T.string T.string ->? vault_role_t)
           "SELECT role FROM vault_members WHERE vault_id = ? AND user_id = ?")
        (vault_id, user_id))

let vault_roles pool ~user_id =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.string ->* T.t2 T.string vault_role_t)
           "SELECT vault_id, role FROM vault_members WHERE user_id = ?")
        user_id)

let list_members pool ~vault_id =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.string ->* member_t)
           ("SELECT " ^ member_cols
          ^ " FROM vault_members m JOIN users u ON u.id = m.user_id WHERE \
             m.vault_id = ? ORDER BY lower(u.email)"))
        vault_id)

let find_member (module C : Caqti_lwt.CONNECTION) ~vault_id ~user_id =
  C.find_opt
    ((T.t2 T.string T.string ->? member_t)
       ("SELECT " ^ member_cols
      ^ " FROM vault_members m JOIN users u ON u.id = m.user_id WHERE \
         m.vault_id = ? AND m.user_id = ?"))
    (vault_id, user_id)

let set_member pool ~vault_id ~user_id ~role ~created_by =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? u = find_user c user_id in
          let*? before = find_member c ~vault_id ~user_id in
          let role_json r = `String (Role.string_of_vault r) in
          let self =
            match Lwt.get actor_key with
            | Some a -> a.actor_id = Some user_id
            | None -> false
          in
          (match before with
          | Some b when b.role = role -> ()
          | Some b ->
              record "member.role" ~vault_id ~target_kind:"user"
                ~target_id:user_id ~target_name:u.email
                ~changes:
                  [ ("role", from_to (role_json b.role) (role_json role)) ]
          | None ->
              record
                (if self then "vault.join" else "member.add")
                ~vault_id ~target_kind:"user" ~target_id:user_id
                ~target_name:u.email
                ~changes:[ ("role", role_json role) ]);
          let*? () =
            C.exec
              ((T.t5 T.string T.string vault_role_t (T.option T.string) time
               ->. T.unit)
                 {|INSERT INTO vault_members (vault_id, user_id, role, created_by, created_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT (vault_id, user_id) DO UPDATE SET role = excluded.role|})
              (vault_id, user_id, role, created_by, now ())
          in
          let*? m = find_member c ~vault_id ~user_id in
          not_found "member" m))

let remove_member pool ~vault_id ~user_id ~now =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? m = find_member c ~vault_id ~user_id in
          let*? m = not_found "member" m in
          let self =
            match Lwt.get actor_key with
            | Some a -> a.actor_id = Some user_id
            | None -> false
          in
          record
            (if self then "vault.leave" else "member.remove")
            ~vault_id ~target_kind:"user" ~target_id:user_id
            ~target_name:m.email
            ~changes:[ ("role", `String (Role.string_of_vault m.role)) ];
          let*? () = revoke_made_by c ~vault_id ~user_id ~now () in
          C.exec
            ((T.t2 T.string T.string ->. T.unit)
               "DELETE FROM vault_members WHERE vault_id = ? AND user_id = ?")
            (vault_id, user_id)))

let find_vault (module C : Caqti_lwt.CONNECTION) name =
  let*? v =
    C.find_opt
      ((T.string ->? vault_t)
         ("SELECT " ^ vault_cols ^ " FROM vaults v WHERE v.name = ?"))
      name
  in
  not_found ("vault " ^ name) v

let get_vault pool name = use pool (fun c -> find_vault c name)

let find_vault_by_id (module C : Caqti_lwt.CONNECTION) id =
  let*? v =
    C.find_opt
      ((T.string ->? vault_t)
         ("SELECT " ^ vault_cols ^ " FROM vaults v WHERE v.id = ?"))
      id
  in
  not_found "vault" v

let update_vault pool ~vault_id ?name:new_name ?policy:new_policy
    ?proposals_enabled () =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? v = find_vault_by_id c vault_id in
          let v' =
            {
              v with
              name = Option.value ~default:v.name new_name;
              policy = Option.value ~default:v.policy new_policy;
              proposals_enabled =
                Option.value ~default:v.proposals_enabled proposals_enabled;
              updated_at = now ();
            }
          in
          let*? () = valid_slug "vault" v'.name in
          let changes =
            (if v'.name <> v.name then
               [ ("name", from_to (`String v.name) (`String v'.name)) ]
             else [])
            @ (if v'.policy <> v.policy then
                 [
                   ( "unmatched_host_policy",
                     from_to
                       (`String (Decision.string_of_policy v.policy))
                       (`String (Decision.string_of_policy v'.policy)) );
                 ]
               else [])
            @
            if v'.proposals_enabled <> v.proposals_enabled then
              [
                ( "proposals_enabled",
                  from_to (`Bool v.proposals_enabled)
                    (`Bool v'.proposals_enabled) );
              ]
            else []
          in
          record "vault.update" ~vault_id:v.id ~vault_name:v'.name
            ~target_kind:"vault" ~target_id:v.id ~target_name:v'.name ~changes;
          let+? () =
            C.exec
              ((vault_t ->. T.unit)
                 {|UPDATE vaults SET name = $2, unmatched_host_policy = $3, updated_at = $5,
                     proposals_enabled = $6
                   WHERE id = $1 AND created_at = $4|})
              v'
          in
          v'))
  |> conflict_as "a vault with that name already exists"

let delete_vault pool ~vault_id =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let*? v = find_vault_by_id c vault_id in
      record "vault.delete" ~vault_id:v.id ~vault_name:v.name
        ~target_kind:"vault" ~target_id:v.id ~target_name:v.name;
      (* The services first: PostgreSQL checks the reference of a service to
         a credential (ON DELETE RESTRICT) before the cascade removes the
         service, and would refuse a vault whose services use credentials. *)
      let*? () =
        C.exec
          ((T.string ->. T.unit) "DELETE FROM services WHERE vault_id = ?")
          v.id
      in
      C.exec ((T.string ->. T.unit) "DELETE FROM vaults WHERE id = ?") v.id)

(* Credentials *)

type token_auth = [ `None | `Basic | `Post ]

let token_auth =
  T.custom
    ~encode:(function
      | `None -> Ok "none" | `Basic -> Ok "basic" | `Post -> Ok "post")
    ~decode:(function
      | "none" -> Ok `None
      | "basic" -> Ok `Basic
      | "post" -> Ok `Post
      | s -> Error ("invalid token_auth: " ^ s))
    T.string

type oauth_client = {
  token_url : string;
  client_id : string;
  token_auth : token_auth;
  scopes : string option;
}

type oauth_info = {
  client : oauth_client;
  expires_at : Ptime.t option;
  last_refreshed_at : Ptime.t option;
  last_error : string option;
  last_error_at : Ptime.t option;
  stopped : bool;
  authorize_url : string option;
}

type credential = {
  key : string;
  oauth : oauth_info option;
  created_at : Ptime.t;
  updated_at : Ptime.t;
}

let credential_context ~vault_id ~key =
  "keystile:credential:" ^ vault_id ^ ":" ^ key

let refresh_token_context ~vault_id ~key =
  "keystile:oauth-refresh:" ^ vault_id ^ ":" ^ key

let client_secret_context ~vault_id ~key =
  "keystile:oauth-client-secret:" ^ vault_id ^ ":" ^ key

let oauth_client_t =
  T.product (fun token_url client_id token_auth scopes ->
      { token_url; client_id; token_auth; scopes })
  @@ T.proj T.string (fun c -> c.token_url)
  @@ T.proj T.string (fun c -> c.client_id)
  @@ T.proj token_auth (fun c -> c.token_auth)
  @@ T.proj (T.option T.string) (fun c -> c.scopes)
  @@ T.proj_end

let list_credentials pool ~vault_id =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.string
         ->* T.t4 (T.t3 T.string time time) (T.option oauth_client_t)
               (T.t3 (T.option time) (T.option time) (T.option T.string))
               (T.t3 (T.option time) (T.option T.bool) (T.option T.string)))
           {|SELECT c.key, c.created_at, c.updated_at,
               o.token_url, o.client_id, o.token_auth, o.scopes,
               o.expires_at, o.last_refreshed_at, o.last_error,
               o.last_error_at, o.stopped, o.authorize_url
             FROM credentials c
             LEFT JOIN oauth_credentials o ON o.credential_id = c.id
             WHERE c.vault_id = ? ORDER BY c.key|})
        vault_id)
  |> Lwt_result.map
       (List.map
          (fun
            ( (key, created_at, updated_at),
              client,
              (expires_at, last_refreshed_at, last_error),
              (last_error_at, stopped, authorize_url) )
          ->
            let oauth =
              Option.map
                (fun client ->
                  {
                    client;
                    expires_at;
                    last_refreshed_at;
                    last_error;
                    last_error_at;
                    stopped = Option.value stopped ~default:false;
                    authorize_url;
                  })
                client
            in
            { key; oauth; created_at; updated_at }))

(* Writes the credential's row with its kind, and gives its ID. *)
let upsert_credential (module C : Caqti_lwt.CONNECTION) ~vault_id ~key ~kind
    ~ciphertext ~now =
  C.find
    ((T.t7 T.string T.string T.string T.string T.octets time time ->! T.string)
       {|INSERT INTO credentials (id, vault_id, key, kind, ciphertext, created_at, updated_at)
         VALUES (?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT (vault_id, key) DO UPDATE SET
           kind = excluded.kind, ciphertext = excluded.ciphertext,
           updated_at = excluded.updated_at
         RETURNING id|})
    (new_id (), vault_id, key, kind, ciphertext, now, now)

(* Records setting a credential: its key, its kind when it changes, and the
   fields of [changes], never a value. *)
let record_credential_set (module C : Caqti_lwt.CONNECTION) ~vault_id ~key ~kind
    changes =
  let+? old =
    C.find_opt
      ((T.t2 T.string T.string ->? T.string)
         "SELECT kind FROM credentials WHERE vault_id = ? AND key = ?")
      (vault_id, key)
  in
  let kind_change =
    match old with
    | Some o when o <> kind -> [ ("kind", from_to (`String o) (`String kind)) ]
    | _ when kind = "oauth" -> [ ("kind", `String kind) ]
    | _ -> []
  in
  record "credential.set" ~vault_id ~target_kind:"credential" ~target_name:key
    ~changes:((("key", `String key) :: kind_change) @ changes)

(* Records what the proxy's refresh did to an OAuth credential, as [system]
   unless a request runs it. *)
let record_refresh (module C : Caqti_lwt.CONNECTION) ~credential_id action
    changes =
  let+? row =
    C.find_opt
      ((T.string ->? T.t2 T.string T.string)
         "SELECT vault_id, key FROM credentials WHERE id = ?")
      credential_id
  in
  Option.iter
    (fun (vault_id, key) ->
      record action ~vault_id ~target_kind:"credential" ~target_name:key
        ~changes:(("key", `String key) :: changes))
    row

let set_credential pool ~vault_id ~key ~ciphertext =
  let n = now () in
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      match Name.validate_credential_key key with
      | Error e -> fail (Invalid ("credential key " ^ e))
      | Ok _ ->
          let*? () =
            record_credential_set
              (module C)
              ~vault_id ~key ~kind:"static"
              [ ("value_set", `Bool true) ]
          in
          let*? id =
            upsert_credential
              (module C)
              ~vault_id ~key ~kind:"static" ~ciphertext ~now:n
          in
          (* The generation goes on from where the OAuth credential was,
             should it become one again. *)
          let*? () =
            C.exec
              ((T.t2 T.string T.string ->. T.unit)
                 {|UPDATE credentials SET oauth_generation = COALESCE(
                     (SELECT generation + 1 FROM oauth_credentials
                      WHERE credential_id = ?), oauth_generation)
                   WHERE id = ?|})
              (id, id)
          in
          C.exec
            ((T.string ->. T.unit)
               "DELETE FROM oauth_credentials WHERE credential_id = ?")
            id)

type oauth_secrets = { client_secret : string option; refresh_token : string }

(* Writes an OAuth credential inside a transaction: see
   [set_oauth_credential]. *)
let write_oauth_credential (module C : Caqti_lwt.CONNECTION) ~refreshed_at
    ~authorize_url ~now:n ~vault_id ~key ~ciphertext ~client
    ~(secrets : oauth_secrets) ~expires_at =
  let*? () =
    record_credential_set
      (module C)
      ~vault_id ~key ~kind:"oauth"
      [
        ("token_url", `String client.token_url);
        ("client_id", `String client.client_id);
        ( "token_auth",
          `String
            (match client.token_auth with
            | `None -> "none"
            | `Basic -> "basic"
            | `Post -> "post") );
        ("scopes", opt_json (fun s -> `String s) client.scopes);
        ("client_secret_set", `Bool (secrets.client_secret <> None));
        ("refresh_token_set", `Bool true);
        ("connected", `Bool (authorize_url <> None));
      ]
  in
  let*? id =
    upsert_credential (module C) ~vault_id ~key ~kind:"oauth" ~ciphertext ~now:n
  in
  (* A new generation: a refresh that began with the old tokens
       can no longer write. *)
  let*? () =
    C.exec
      ((T.t9 T.string oauth_client_t (T.option T.octets) T.octets
          (T.option time) T.string time time time
       ->. T.unit)
         {|INSERT INTO oauth_credentials (credential_id, token_url,
             client_id, token_auth, scopes, client_secret,
             refresh_token, expires_at, generation, lease_until,
             stopped, last_refreshed_at, last_error, last_error_at,
             created_at, updated_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?,
             (SELECT oauth_generation FROM credentials WHERE id = ?),
             NULL, FALSE, ?, NULL, NULL, ?, ?)
           ON CONFLICT (credential_id) DO UPDATE SET
             token_url = excluded.token_url,
             client_id = excluded.client_id,
             token_auth = excluded.token_auth,
             scopes = excluded.scopes,
             client_secret = excluded.client_secret,
             refresh_token = excluded.refresh_token,
             expires_at = excluded.expires_at,
             generation = oauth_credentials.generation + 1,
             lease_until = NULL, stopped = FALSE,
             last_refreshed_at = excluded.last_refreshed_at,
             last_error = NULL, last_error_at = NULL,
             updated_at = excluded.updated_at|})
      ( id,
        client,
        secrets.client_secret,
        secrets.refresh_token,
        expires_at,
        id,
        refreshed_at,
        n,
        n )
  in
  C.exec
    ((T.t2 (T.option T.string) T.string ->. T.unit)
       "UPDATE oauth_credentials SET authorize_url = ? WHERE credential_id = ?")
    (authorize_url, id)

let set_oauth_credential ?refreshed_at ?authorize_url pool ~vault_id ~key
    ~ciphertext ~client ~secrets ~expires_at =
  let n = now () in
  let refreshed_at = Option.value refreshed_at ~default:n in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      match Name.validate_credential_key key with
      | Error e -> fail (Invalid ("credential key " ^ e))
      | Ok _ ->
          transaction
            (module C)
            (fun () ->
              write_oauth_credential
                (module C)
                ~refreshed_at ~authorize_url ~now:n ~vault_id ~key ~ciphertext
                ~client ~secrets ~expires_at))

type oauth_refresh = {
  credential_id : string;
  client : oauth_client;
  secrets : oauth_secrets;
  expires_at : Ptime.t option;
  last_refreshed_at : Ptime.t option;
  generation : int;
  lease_until : Ptime.t option;
  stopped : bool;
  last_error_at : Ptime.t option;
}

let get_oauth_refresh pool ~vault_id ~key =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.t2 T.string T.string
         ->? T.t4 T.string oauth_client_t
               (T.t2 (T.option T.octets) T.octets)
               (T.t6 (T.option time) T.int (T.option time) T.bool
                  (T.option time) (T.option time)))
           {|SELECT o.credential_id, o.token_url, o.client_id, o.token_auth,
               o.scopes, o.client_secret, o.refresh_token, o.expires_at,
               o.generation, o.lease_until, o.stopped, o.last_error_at,
               o.last_refreshed_at
             FROM oauth_credentials o
             JOIN credentials c ON c.id = o.credential_id
             WHERE c.vault_id = ? AND c.key = ?|})
        (vault_id, key))
  |> Lwt_result.map
       (Option.map
          (fun
            ( credential_id,
              client,
              (client_secret, refresh_token),
              ( expires_at,
                generation,
                lease_until,
                stopped,
                last_error_at,
                last_refreshed_at ) )
          ->
            {
              credential_id;
              client;
              secrets = { client_secret; refresh_token };
              expires_at;
              last_refreshed_at;
              generation;
              lease_until;
              stopped;
              last_error_at;
            }))

let take_refresh_lease pool ~credential_id ~generation ~now ~until =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let+? n =
        affected
          (C.exec_with_affected_count
             ((T.t4 time T.string T.int time ->. T.unit)
                {|UPDATE oauth_credentials SET lease_until = ?
                  WHERE credential_id = ? AND generation = ? AND NOT stopped
                    AND (lease_until IS NULL OR lease_until <= ?)|})
             (until, credential_id, generation, now))
      in
      n = 1)

let finish_refresh pool ~credential_id ~generation ~ciphertext ~refresh_token
    ~expires_at ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          (* The refresh token stays when the endpoint gave no new one. *)
          let*? n =
            affected
              (C.exec_with_affected_count
                 ((T.t5 (T.option T.octets) (T.option time) time T.string T.int
                  ->. T.unit)
                    {|UPDATE oauth_credentials SET
                        refresh_token = COALESCE(?, refresh_token),
                        expires_at = ?, last_refreshed_at = ?,
                        generation = generation + 1, lease_until = NULL,
                        last_error = NULL, last_error_at = NULL
                      WHERE credential_id = ? AND generation = ?|})
                 (refresh_token, expires_at, now, credential_id, generation))
          in
          if n = 0 then Lwt.return (Ok false)
          else
            (* Not updated_at: that is when the owner last wrote the
               credential, which Terraform compares. *)
            let*? () =
              C.exec
                ((T.t2 T.octets T.string ->. T.unit)
                   "UPDATE credentials SET ciphertext = ? WHERE id = ?")
                (ciphertext, credential_id)
            in
            let+? () =
              record_refresh
                (module C)
                ~credential_id "credential.refresh"
                [
                  ("expires_at", opt_json time_json expires_at);
                  ("refresh_token_rotated", `Bool (refresh_token <> None));
                ]
            in
            true))

let fail_refresh pool ~credential_id ~generation ~error ~stop ~retry_at ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? n =
            affected
              (C.exec_with_affected_count
                 ((T.t6 (T.option time) T.bool T.string time T.string T.int
                  ->. T.unit)
                    {|UPDATE oauth_credentials SET
                        lease_until = ?, stopped = ?, last_error = ?,
                        last_error_at = ?, generation = generation + 1
                      WHERE credential_id = ? AND generation = ?|})
                 (retry_at, stop, error, now, credential_id, generation))
          in
          (* A failure that may pass is not recorded: it pauses refreshing
             for a while, and the next request tries again. *)
          let+? () =
            if n = 1 && stop then
              record_refresh
                (module C)
                ~credential_id "credential.refresh_stop"
                [ ("error", `String error) ]
            else Lwt.return (Ok ())
          in
          n = 1))

let get_credential_ciphertext pool ~vault_id ~key =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.t2 T.string T.string ->? T.octets)
           "SELECT ciphertext FROM credentials WHERE vault_id = ? AND key = ?")
        (vault_id, key))

let delete_credential pool ~vault_id ~key =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? users =
            C.collect_list
              ((T.t2 T.string T.string ->* T.string)
                 {|SELECT s.name FROM service_credentials sc JOIN services s ON s.id = sc.service_id
                   WHERE sc.vault_id = ? AND sc.key = ? ORDER BY s.name|})
              (vault_id, key)
          in
          if users <> [] then
            fail
              (Conflict
                 (Printf.sprintf "credential %s is used by %s" key
                    (String.concat ", " users)))
          else
            let*? found =
              C.find_opt
                ((T.t2 T.string T.string ->? T.string)
                   "SELECT id FROM credentials WHERE vault_id = ? AND key = ?")
                (vault_id, key)
            in
            match found with
            | None -> fail (Not_found ("credential " ^ key))
            | Some id ->
                record "credential.delete" ~vault_id ~target_kind:"credential"
                  ~target_id:id ~target_name:key
                  ~changes:[ ("key", `String key) ];
                C.exec
                  ((T.string ->. T.unit) "DELETE FROM credentials WHERE id = ?")
                  id))

(* Services *)

type service = {
  id : string;
  vault_id : string;
  service : Service.t;
  created_at : Ptime.t;
  updated_at : Ptime.t;
}

let service_row =
  T.t10 T.string T.string T.string T.string (T.option T.int) (T.option T.string)
    json (T.t3 json json json) T.bool (T.t2 time time)

(* For reading: a JSON column that does not parse is the error of its row,
   not of the whole query. *)
let json_read =
  T.custom
    ~encode:(fun _ -> Error "json_read is only for reading")
    ~decode:(fun s ->
      Ok
        (try Ok (Yojson.Safe.from_string s)
         with Yojson.Json_error e -> Error e))
    T.string

let service_read_row =
  T.t10 T.string T.string T.string T.string (T.option T.int) (T.option T.string)
    json_read
    (T.t3 json_read json_read json_read)
    T.bool (T.t2 time time)

let decode_service
    ( id,
      vault_id,
      name,
      host,
      port,
      path_prefix,
      auth,
      (subs, sub_headers, sub_query),
      enabled,
      (created_at, updated_at) ) =
  let ( let* ) = Result.bind in
  let* auth = Result.bind auth Json.auth_of_json in
  let* substitutions = Result.bind subs Json.substitutions_of_json in
  let* substitution_headers =
    Result.bind sub_headers (Json.names_of_json "substitution_headers")
  in
  let* substitution_query_params =
    Result.bind sub_query (Json.names_of_json "substitution_query_params")
  in
  let* service =
    Service.of_stored ~name ~host ?port ?path_prefix ~auth ~substitutions
      ~substitution_headers ~substitution_query_params ~enabled ()
  in
  Ok { id; vault_id; service; created_at; updated_at }

let service_cols =
  "id, vault_id, name, host, port, path_prefix, auth, substitutions, \
   substitution_headers, substitution_query_params, enabled, created_at, \
   updated_at"

(* A row that does not decode is logged and left out, so that one row does
   not hide the others (ADR 042). The proxy matches a disabled stand-in for
   it instead, with the row's host, port and path prefix: a request that it
   would have taken is refused, and does not fall back to a less specific
   service. *)
let decode_services rows =
  List.fold_right
    (fun row (ok, stand_ins) ->
      match decode_service row with
      | Ok s -> (s :: ok, stand_ins)
      | Error e ->
          let id, vault_id, name, host, port, path_prefix, _, _, _, _ = row in
          Log.err (fun m ->
              m
                "service %s (%s) of vault %s cannot be read, and is left out: \
                 %s; run keystile doctor"
                name id vault_id e);
          let stand_in =
            Service.of_stored ~name ~host ?port ?path_prefix ~auth:No_auth
              ~enabled:false ()
          in
          (ok, Result.to_option stand_in :: stand_ins))
    rows ([], [])

let select_services (module C : Caqti_lwt.CONNECTION) ~vault_id =
  let*? rows =
    C.collect_list
      ((T.string ->* service_read_row)
         ("SELECT " ^ service_cols
        ^ " FROM services WHERE vault_id = ? ORDER BY name"))
      vault_id
  in
  Lwt.return (Ok (decode_services rows))

let list_services pool ~vault_id =
  use pool (fun c ->
      let+? services, _ = select_services c ~vault_id in
      services)

let proxy_services pool ~vault_id =
  use pool (fun c ->
      let+? services, stand_ins = select_services c ~vault_id in
      List.map (fun s -> s.service) services @ List.filter_map Fun.id stand_ins)

let find_service (module C : Caqti_lwt.CONNECTION) ~vault_id name =
  let*? row =
    C.find_opt
      ((T.t2 T.string T.string ->? service_read_row)
         ("SELECT " ^ service_cols
        ^ " FROM services WHERE vault_id = ? AND name = ?"))
      (vault_id, name)
  in
  match row with
  | None -> fail (Not_found ("service " ^ name))
  | Some row ->
      Lwt.return (Result.map_error (fun e -> `K (Db e)) (decode_service row))

let get_service pool ~vault_id name =
  use pool (fun c -> find_service c ~vault_id name)

let encode_service id vault_id (s : Service.t) created_at updated_at =
  ( id,
    vault_id,
    s.name,
    Host_pattern.to_string s.rule.host,
    s.rule.port,
    s.rule.path_prefix,
    Json.auth_to_json s.auth,
    ( Json.substitutions_to_json s.substitutions,
      Json.names_to_json s.substitution_headers,
      Json.names_to_json s.substitution_query_params ),
    s.enabled,
    (created_at, updated_at) )

(* Writes the service's row and its credential references, checking that
   every credential exists (422) and that no other service has the rule
   (409). *)
let write_service (module C : Caqti_lwt.CONNECTION) ~insert row (s : Service.t)
    =
  let id, vault_id, _, _, _, _, _, _, _, _ = row in
  let keys = Service.keys s in
  let*? existing =
    C.collect_list
      ((T.string ->* T.string) "SELECT key FROM credentials WHERE vault_id = ?")
      vault_id
  in
  match List.filter (fun k -> not (List.mem k existing)) keys with
  | _ :: _ as missing ->
      fail (Invalid ("credentials do not exist: " ^ String.concat ", " missing))
  | [] ->
      let*? () =
        if insert then
          C.exec
            ((service_row ->. T.unit)
               ("INSERT INTO services (" ^ service_cols
              ^ ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"))
            row
        else
          C.exec
            ((service_row ->. T.unit)
               {|UPDATE services SET name = $3, host = $4, port = $5, path_prefix = $6, auth = $7,
                   substitutions = $8, substitution_headers = $9,
                   substitution_query_params = $10, enabled = $11, updated_at = $13
                 WHERE id = $1 AND vault_id = $2 AND created_at = $12|})
            row
      in
      let*? () =
        C.exec
          ((T.string ->. T.unit)
             "DELETE FROM service_credentials WHERE service_id = ?")
          id
      in
      List.fold_left
        (fun acc k ->
          let*? () = acc in
          C.exec
            ((T.t3 T.string T.string T.string ->. T.unit)
               "INSERT INTO service_credentials (service_id, vault_id, key) \
                VALUES (?, ?, ?)")
            (id, vault_id, k))
        (Lwt.return (Ok ())) keys

(* What the record of a service keeps: where it sends which credential keys,
   never the values. *)
let service_fields (s : Service.t) =
  let strs l = `List (List.map (fun x -> `String x) l) in
  [
    ("name", `String s.name);
    ("host", `String (Host_pattern.to_string s.rule.host));
    ("port", opt_json (fun p -> `Int p) s.rule.port);
    ("path_prefix", opt_json (fun p -> `String p) s.rule.path_prefix);
    ( "auth",
      `String
        (match s.auth with
        | Auth.Bearer _ -> "bearer"
        | Basic _ -> "basic"
        | Api_key _ -> "api_key"
        | Headers _ -> "headers"
        | No_auth -> "none") );
    ("credential_keys", strs (Service.keys s));
    ( "substitutions",
      `List
        (List.map
           (fun (x : Substitution.t) ->
             `Assoc
               [
                 ("key", `String x.key);
                 ( "surfaces",
                   strs (List.map Substitution.string_of_surface x.surfaces) );
               ])
           s.substitutions) );
    ("substitution_headers", strs s.substitution_headers);
    ("substitution_query_params", strs s.substitution_query_params);
    ("enabled", `Bool s.enabled);
  ]

let changed_fields before after =
  List.filter_map
    (fun (k, a) ->
      match List.assoc_opt k before with
      | Some b when b = a -> None
      | Some b -> Some (k, from_to b a)
      | None -> Some (k, a))
    after

let create_service pool ~vault_id (s : Service.t) =
  let n = now () in
  let id = new_id () in
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          record "service.create" ~vault_id ~target_kind:"service" ~target_id:id
            ~target_name:s.name ~changes:(service_fields s);
          write_service c ~insert:true (encode_service id vault_id s n n) s))
  |> conflict_as
       "a service with that name or the same host, port and path prefix exists"
  |> Lwt_result.map (fun () ->
      { id; vault_id; service = s; created_at = n; updated_at = n })

let replace_service pool ~vault_id name (s : Service.t) =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? old = find_service c ~vault_id name in
          let n = now () in
          record "service.update" ~vault_id ~target_kind:"service"
            ~target_id:old.id ~target_name:s.name
            ~changes:
              (changed_fields (service_fields old.service) (service_fields s));
          let+? () =
            write_service c ~insert:false
              (encode_service old.id vault_id s old.created_at n)
              s
          in
          { old with service = s; updated_at = n }))
  |> conflict_as
       "a service with that name or the same host, port and path prefix exists"

let delete_service pool ~vault_id name =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let*? s = find_service c ~vault_id name in
      record "service.delete" ~vault_id ~target_kind:"service" ~target_id:s.id
        ~target_name:s.service.name ~changes:(service_fields s.service);
      C.exec ((T.string ->. T.unit) "DELETE FROM services WHERE id = ?") s.id)

(* Agents *)

(* Proposals *)

type slot_oauth = {
  authorize_url : string;
  token_url : string;
  client_id : string;
  token_auth : token_auth;
  scopes : string list;
}

type slot = {
  key : string;
  description : string option;
  obtain_url : string option;
  obtain_instructions : string option;
  oauth : slot_oauth option;
}

let slot_client (o : slot_oauth) =
  {
    token_url = o.token_url;
    client_id = o.client_id;
    token_auth = o.token_auth;
    scopes =
      (match o.scopes with [] -> None | l -> Some (String.concat " " l));
  }

type proposal_status = Pending | Approved | Rejected | Expired

let string_of_proposal_status = function
  | Pending -> "pending"
  | Approved -> "approved"
  | Rejected -> "rejected"
  | Expired -> "expired"

let proposal_status_of_string = function
  | "pending" -> Ok Pending
  | "approved" -> Ok Approved
  | "rejected" -> Ok Rejected
  | "expired" -> Ok Expired
  | s -> Error ("unknown proposal status: " ^ s)

type proposal = {
  id : string;
  vault_id : string;
  agent_id : string option;
  agent_name : string;
  session_id : string option;
  session_label : string option;
  status : proposal_status;
  services : Service.t list;
  credentials : slot list;
  message : string option;
  created_at : Ptime.t;
  expires_at : Ptime.t;
  decided_by : string option;
  decided_at : Ptime.t option;
  reason : string option;
}

let proposal_lifetime = Ptime.Span.of_int_s (24 * 3600)
let max_proposal_services = 10
let max_proposal_slots = 10
let max_pending_per_vault = 20
let max_pending_per_agent = 5

let string_of_token_auth = function
  | `None -> "none"
  | `Basic -> "basic"
  | `Post -> "post"

let slot_oauth_to_json (o : slot_oauth) =
  `Assoc
    [
      ("authorize_url", `String o.authorize_url);
      ("token_url", `String o.token_url);
      ("client_id", `String o.client_id);
      ("token_auth", `String (string_of_token_auth o.token_auth));
      ("scopes", `List (List.map (fun s -> `String s) o.scopes));
    ]

let slot_to_json s =
  let opt = function None -> `Null | Some v -> `String v in
  `Assoc
    ([
       ("key", `String s.key);
       ("description", opt s.description);
       ("obtain_url", opt s.obtain_url);
       ("obtain_instructions", opt s.obtain_instructions);
     ]
    @
    match s.oauth with
    | None -> []
    | Some o -> [ ("oauth", slot_oauth_to_json o) ])

let slot_of_json j =
  let str k =
    match Yojson.Safe.Util.member k j with `String v -> Some v | _ -> None
  in
  let oauth =
    match Yojson.Safe.Util.member "oauth" j with
    | `Null -> Ok None
    | o -> (
        let str k =
          match Yojson.Safe.Util.member k o with
          | `String v -> Ok v
          | _ -> Error ("an OAuth slot without " ^ k)
        in
        let ( let* ) = Result.bind in
        let* authorize_url = str "authorize_url" in
        let* token_url = str "token_url" in
        let* client_id = str "client_id" in
        let* token_auth = str "token_auth" in
        let* token_auth =
          match token_auth with
          | "none" -> Ok `None
          | "basic" -> Ok `Basic
          | "post" -> Ok `Post
          | s -> Error ("an OAuth slot with token_auth " ^ s)
        in
        match Yojson.Safe.Util.member "scopes" o with
        | `List l
          when List.for_all (function `String _ -> true | _ -> false) l ->
            Ok
              (Some
                 {
                   authorize_url;
                   token_url;
                   client_id;
                   token_auth;
                   scopes =
                     List.map (function `String s -> s | _ -> assert false) l;
                 })
        | _ -> Error "an OAuth slot without scopes")
  in
  match (str "key", oauth) with
  | Some key, Ok oauth ->
      Ok
        {
          key;
          description = str "description";
          obtain_url = str "obtain_url";
          obtain_instructions = str "obtain_instructions";
          oauth;
        }
  | None, _ -> Error "a slot without a key"
  | _, Error e -> Error e

let decode_list f s =
  match Yojson.Safe.from_string s with
  | `List l ->
      List.fold_right
        (fun j acc ->
          match (acc, f j) with
          | Ok acc, Ok x -> Ok (x :: acc)
          | (Error _ as e), _ -> e
          | _, Error e -> Error e)
        l (Ok [])
  | _ -> Error "expected a JSON list"
  | exception Yojson.Json_error e -> Error e

let list_of f encode =
  T.custom
    ~encode:(fun l -> Ok (Yojson.Safe.to_string (`List (List.map encode l))))
    ~decode:(decode_list f) T.string

let services_json = list_of Json.service_of_stored_json Json.service_to_json
let slots_json = list_of slot_of_json slot_to_json

let proposal_status_t =
  T.custom
    ~encode:(fun s -> Ok (string_of_proposal_status s))
    ~decode:proposal_status_of_string T.string

let proposal_t =
  let opt = T.option T.string in
  T.product
    (fun
      id
      vault_id
      agent_id
      agent_name
      session_id
      session_label
      status
      services
      credentials
      message
      created_at
      expires_at
      decided_by
      decided_at
      reason
    ->
      {
        id;
        vault_id;
        agent_id;
        agent_name;
        session_id;
        session_label;
        status;
        services;
        credentials;
        message;
        created_at;
        expires_at;
        decided_by;
        decided_at;
        reason;
      })
  @@ T.proj T.string (fun (p : proposal) -> p.id)
  @@ T.proj T.string (fun (p : proposal) -> p.vault_id)
  @@ T.proj opt (fun (p : proposal) -> p.agent_id)
  @@ T.proj T.string (fun (p : proposal) -> p.agent_name)
  @@ T.proj opt (fun (p : proposal) -> p.session_id)
  @@ T.proj opt (fun (p : proposal) -> p.session_label)
  @@ T.proj proposal_status_t (fun (p : proposal) -> p.status)
  @@ T.proj services_json (fun (p : proposal) -> p.services)
  @@ T.proj slots_json (fun (p : proposal) -> p.credentials)
  @@ T.proj opt (fun (p : proposal) -> p.message)
  @@ T.proj time (fun (p : proposal) -> p.created_at)
  @@ T.proj time (fun (p : proposal) -> p.expires_at)
  @@ T.proj opt (fun (p : proposal) -> p.decided_by)
  @@ T.proj (T.option time) (fun (p : proposal) -> p.decided_at)
  @@ T.proj opt (fun (p : proposal) -> p.reason)
  @@ T.proj_end

(* A proposal read back, or the error of its row: the services and the
   credentials are decoded here rather than by caqti, so that a row that does
   not decode does not fail a whole list (ADR 042). Only for reading. *)
let proposal_read_t =
  let opt = T.option T.string in
  let decode
      ( (id, vault_id, agent_id, agent_name, session_id, session_label, status),
        (services, credentials, message, created_at, expires_at),
        (decided_by, decided_at, reason) ) =
    let row =
      let ( let* ) = Result.bind in
      let* services = decode_list Json.service_of_stored_json services in
      let* credentials = decode_list slot_of_json credentials in
      Ok
        {
          id;
          vault_id;
          agent_id;
          agent_name;
          session_id;
          session_label;
          status;
          services;
          credentials;
          message;
          created_at;
          expires_at;
          decided_by;
          decided_at;
          reason;
        }
    in
    Ok (Result.map_error (fun e -> (id, vault_id, e)) row)
  in
  T.custom
    ~encode:(fun _ -> Error "proposal_read_t is only for reading")
    ~decode
    (T.t3
       (T.t7 T.string T.string opt T.string opt opt proposal_status_t)
       (T.t5 T.string T.string opt time time)
       (T.t3 opt (T.option time) opt))

let proposal_row = function
  | Ok p -> Ok p
  | Error (id, vault_id, e) ->
      Log.err (fun m ->
          m "proposal %s of vault %s cannot be read: %s; run keystile doctor" id
            vault_id e);
      Error (`K (Db ("proposal " ^ id ^ " cannot be read: " ^ e)))

(* decided_by is the email of the user who decided, for reading. *)
let proposal_cols =
  {|p.id, p.vault_id, p.agent_id, p.agent_name, p.session_id, p.session_label,
    p.status, p.services, p.credentials, p.message, p.created_at, p.expires_at,
    u.email, p.decided_at, p.reason|}

let proposal_from =
  " FROM proposals p LEFT JOIN users u ON u.id = p.decided_by "

(* A pending proposal past its time is expired, also before the server's
   job has marked it. *)
let as_of ~now (p : proposal) =
  if p.status = Pending && not (Ptime.is_later p.expires_at ~than:now) then
    { p with status = Expired }
  else p

(* What the record keeps of a proposal: the rule and the keys of each
   service, and the keys of the slots. Never a note of the agent. *)
let proposal_changes services credentials =
  [
    ( "services",
      `List
        (List.map
           (fun (s : Service.t) ->
             `Assoc
               [
                 ("name", `String s.name);
                 ("host", `String (Host_pattern.to_string s.rule.host));
                 ("port", opt_json (fun p -> `Int p) s.rule.port);
                 ( "path_prefix",
                   opt_json (fun p -> `String p) s.rule.path_prefix );
                 ( "credential_keys",
                   `List (List.map (fun k -> `String k) (Service.keys s)) );
               ])
           services) );
    ("credentials", `List (List.map (fun s -> `String s.key) credentials));
  ]
  @
  (* The OAuth slot's client, never a secret: there is none. *)
  match
    List.filter_map
      (fun s ->
        Option.map
          (fun (o : slot_oauth) ->
            `Assoc
              [
                ("key", `String s.key);
                ("authorize_url", `String o.authorize_url);
                ("token_url", `String o.token_url);
                ("client_id", `String o.client_id);
              ])
          s.oauth)
      credentials
  with
  | [] -> []
  | l -> [ ("oauth", `List l) ]

(* Marks pending proposals expired, with a record of each, in the
   transaction of the caller. *)
let expire_where (module C : Caqti_lwt.CONNECTION) ~now ~reason ~where args
    args_t =
  let*? found =
    C.collect_list
      ((args_t ->* T.t2 T.string T.string)
         ("SELECT id, vault_id FROM proposals WHERE status = 'pending' AND "
        ^ where))
      args
  in
  let*? () =
    List.fold_left
      (fun acc (id, vault_id) ->
        let*? () = acc in
        record "proposal.expire" ~vault_id ~target_kind:"proposal" ~target_id:id
          ~changes:[ ("reason", `String reason) ];
        C.exec
          ((T.t3 time T.string T.string ->. T.unit)
             "UPDATE proposals SET status = 'expired', decided_at = ?, reason \
              = ? WHERE id = ?")
          (now, reason, id))
      (Lwt.return (Ok ())) found
  in
  Lwt.return (Ok ())

let expire_proposals pool ~now =
  write pool (fun c ->
      expire_where c ~now ~reason:"expired" ~where:"expires_at <= ?" now time)

type agent = {
  id : string;
  name : string;
  description : string;
  created_at : Ptime.t;
  updated_at : Ptime.t;
}

let agent_t =
  T.product (fun id name description created_at updated_at ->
      { id; name; description; created_at; updated_at })
  @@ T.proj T.string (fun (a : agent) -> a.id)
  @@ T.proj T.string (fun (a : agent) -> a.name)
  @@ T.proj T.string (fun (a : agent) -> a.description)
  @@ T.proj time (fun (a : agent) -> a.created_at)
  @@ T.proj time (fun (a : agent) -> a.updated_at)
  @@ T.proj_end

let agent_cols = "id, name, description, created_at, updated_at"

let create_agent pool ~name ~description =
  let n = now () in
  let a =
    { id = new_id (); name; description; created_at = n; updated_at = n }
  in
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? () = valid_slug "agent" name in
      record "agent.create" ~target_kind:"agent" ~target_id:a.id
        ~target_name:name
        ~changes:
          [ ("name", `String name); ("description", `String description) ];
      C.exec
        ((agent_t ->. T.unit)
           ("INSERT INTO agents (" ^ agent_cols ^ ") VALUES (?, ?, ?, ?, ?)"))
        a)
  |> conflict_as ("an agent named " ^ name ^ " already exists")
  |> Lwt_result.map (fun () -> a)

let list_agents pool =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.unit ->* agent_t)
           ("SELECT " ^ agent_cols ^ " FROM agents ORDER BY name"))
        ())

let find_agent (module C : Caqti_lwt.CONNECTION) name =
  let*? a =
    C.find_opt
      ((T.string ->? agent_t)
         ("SELECT " ^ agent_cols ^ " FROM agents WHERE name = ?"))
      name
  in
  not_found ("agent " ^ name) a

let get_agent pool name = use pool (fun c -> find_agent c name)

let find_agent_by_id (module C : Caqti_lwt.CONNECTION) id =
  let*? a =
    C.find_opt
      ((T.string ->? agent_t)
         ("SELECT " ^ agent_cols ^ " FROM agents WHERE id = ?"))
      id
  in
  not_found "agent" a

let update_agent pool ~agent_id ?name:new_name ?description () =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      transaction
        (module C)
        (fun () ->
          let*? a = find_agent_by_id c agent_id in
          let a' =
            {
              a with
              name = Option.value ~default:a.name new_name;
              description = Option.value ~default:a.description description;
              updated_at = now ();
            }
          in
          let*? () = valid_slug "agent" a'.name in
          record "agent.update" ~target_kind:"agent" ~target_id:a.id
            ~target_name:a'.name
            ~changes:
              (changed_fields
                 [
                   ("name", `String a.name);
                   ("description", `String a.description);
                 ]
                 [
                   ("name", `String a'.name);
                   ("description", `String a'.description);
                 ]);
          let+? () =
            C.exec
              ((agent_t ->. T.unit)
                 "UPDATE agents SET name = $2, description = $3, updated_at = \
                  $5 WHERE id = $1 AND created_at = $4")
              a'
          in
          a'))
  |> conflict_as "an agent with that name already exists"

let delete_agent pool ~agent_id =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let*? a = find_agent_by_id c agent_id in
      record "agent.delete" ~target_kind:"agent" ~target_id:a.id
        ~target_name:a.name;
      (* Each vault the agent had access to shows that it lost it. *)
      let*? vaults =
        C.collect_list
          ((T.string ->* T.string)
             "SELECT vault_id FROM agent_vaults WHERE agent_id = ?")
          a.id
      in
      List.iter
        (fun vault_id ->
          record "agent.revoke" ~vault_id ~target_kind:"agent" ~target_id:a.id
            ~target_name:a.name
            ~changes:[ ("reason", `String "agent.delete") ])
        vaults;
      let*? () =
        expire_where c ~now:(now ()) ~reason:"agent.delete"
          ~where:"agent_id = ?" a.id T.string
      in
      C.exec ((T.string ->. T.unit) "DELETE FROM agents WHERE id = ?") a.id)

let agent_name (module C : Caqti_lwt.CONNECTION) agent_id =
  C.find_opt
    ((T.string ->? T.string) "SELECT name FROM agents WHERE id = ?")
    agent_id

let grant pool ~agent_id ~vault_id =
  write pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      let*? name = agent_name c agent_id in
      record "agent.grant" ~vault_id ~target_kind:"agent" ~target_id:agent_id
        ?target_name:name;
      C.exec
        ((T.t3 T.string T.string time ->. T.unit)
           {|INSERT INTO agent_vaults (agent_id, vault_id, created_at) VALUES (?, ?, ?)
             ON CONFLICT DO NOTHING|})
        (agent_id, vault_id, now ()))

(* The run tokens and the active sessions of the pair go with the access:
   otherwise giving it back would bring them back to life. *)
let revoke_grant pool ~agent_id ~vault_id ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? name = agent_name (module C) agent_id in
          record "agent.revoke" ~vault_id ~target_kind:"agent"
            ~target_id:agent_id ?target_name:name;
          let*? () =
            expire_where
              (module C)
              ~now ~reason:"agent.revoke" ~where:"agent_id = ? AND vault_id = ?"
              (agent_id, vault_id) (T.t2 T.string T.string)
          in
          let*? () =
            C.exec
              ((T.t3 time T.string T.string ->. T.unit)
                 "UPDATE sessions SET revoked_at = ? WHERE agent_id = ? AND \
                  vault_id = ? AND revoked_at IS NULL")
              (now, agent_id, vault_id)
          in
          let*? () =
            C.exec
              ((T.t2 T.string T.string ->. T.unit)
                 "DELETE FROM run_tokens WHERE agent_id = ? AND vault_id = ?")
              (agent_id, vault_id)
          in
          C.exec
            ((T.t2 T.string T.string ->. T.unit)
               "DELETE FROM agent_vaults WHERE agent_id = ? AND vault_id = ?")
            (agent_id, vault_id)))

let agent_vaults pool ~agent_id =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.string ->* vault_t)
           ("SELECT " ^ vault_cols
          ^ " FROM agent_vaults g JOIN vaults v ON v.id = g.vault_id WHERE \
             g.agent_id = ? ORDER BY v.name"))
        agent_id)

let manages_agent pool ~(user : user) ~agent_id =
  use pool (fun c ->
      manages c ~user_id:user.id ~role:user.instance_role ~agent_id)

(* Sessions *)

type session = {
  id : string;
  agent_id : string;
  vault_id : string;
  created_by : string option;
  created_at : Ptime.t;
  expires_at : Ptime.t;
  revoked_at : Ptime.t option;
  label : string option;
}

let session_t =
  T.product
    (fun
      id agent_id vault_id created_by created_at expires_at revoked_at label ->
      {
        id;
        agent_id;
        vault_id;
        created_by;
        created_at;
        expires_at;
        revoked_at;
        label;
      })
  @@ T.proj T.string (fun (s : session) -> s.id)
  @@ T.proj T.string (fun (s : session) -> s.agent_id)
  @@ T.proj T.string (fun (s : session) -> s.vault_id)
  @@ T.proj (T.option T.string) (fun s -> s.created_by)
  @@ T.proj time (fun (s : session) -> s.created_at)
  @@ T.proj time (fun (s : session) -> s.expires_at)
  @@ T.proj (T.option time) (fun s -> s.revoked_at)
  @@ T.proj (T.option T.string) (fun (s : session) -> s.label)
  @@ T.proj_end

let session_cols =
  "id, agent_id, vault_id, created_by, created_at, expires_at, revoked_at, \
   label"

let max_active_sessions = 10

(* A session or a run token is used in the name of the user who made it, who
   must still be a member of the vault ([Usable] in spec/Keystile.tla): checked
   in the transaction that writes it, after the API's and the UI's checks,
   which read the role on another connection before. *)
let check_maker (module C : Caqti_lwt.CONNECTION) ~vault_id ~created_by ~what =
  let*? member =
    match created_by with
    | None -> Lwt.return (Ok false)
    | Some user_id ->
        C.find
          ((T.t2 T.string T.string ->! T.int)
             "SELECT count(*) FROM vault_members WHERE vault_id = ? AND \
              user_id = ?")
          (vault_id, user_id)
        |> Lwt_result.map (fun n -> n > 0)
  in
  if member then Lwt.return (Ok ())
  else
    let*? name =
      C.find_opt
        ((T.string ->? T.string) "SELECT name FROM vaults WHERE id = ?")
        vault_id
    in
    fail
      (Forbidden
         (Printf.sprintf "the user who made %s is not a member of vault %s" what
            (Option.value name ~default:vault_id)))

let create_session ?run_token_id ?label ?(max_active = max_active_sessions) pool
    ~agent_id ~vault_id ~token_hash ~created_by ~now ~expires_at =
  let s =
    {
      id = new_id ();
      agent_id;
      vault_id;
      created_by;
      created_at = now;
      expires_at;
      revoked_at = None;
      label;
    }
  in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? granted =
            C.find
              ((T.t2 T.string T.string ->! T.int)
                 "SELECT count(*) FROM agent_vaults WHERE agent_id = ? AND \
                  vault_id = ?")
              (agent_id, vault_id)
          in
          let*? active =
            C.find
              ((T.t2 T.string time ->! T.int)
                 "SELECT count(*) FROM sessions WHERE agent_id = ? AND \
                  revoked_at IS NULL AND expires_at > ?")
              (agent_id, now)
          in
          let*? () =
            if granted = 0 then Lwt.return (Ok ())
            else
              check_maker
                (module C)
                ~vault_id ~created_by
                ~what:
                  (if run_token_id = None then "the session"
                   else "this run token")
          in
          if granted = 0 then
            fail (Invalid "the agent has no access to the vault")
          else if active >= max_active then
            fail
              (Conflict
                 (Printf.sprintf
                    "the agent has %d active sessions and \
                     --max-sessions-per-agent allows %d; revoke one or wait \
                     for one to expire"
                    active max_active))
          else (
            record "session.create" ~vault_id ~target_kind:"session"
              ~target_id:s.id
              ~changes:
                [
                  ("agent_id", `String agent_id);
                  ("label", opt_json (fun l -> `String l) label);
                  ("run_token_id", opt_json (fun l -> `String l) run_token_id);
                  ("expires_at", time_json expires_at);
                ];
            C.exec
              ((T.t3 session_t T.string (T.option T.string) ->. T.unit)
                 ("INSERT INTO sessions (" ^ session_cols
                ^ ", token_hash, run_token_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, \
                   ?, ?)"))
              (s, token_hash, run_token_id))))
  |> Lwt_result.map (fun () -> s)

(* caqti sends a string parameter to PostgreSQL without a type, and
   "$2 IS NULL" alone does not give it one: CAST($2 AS TEXT) does, in both
   databases. *)
let list_sessions pool ?agent_id ?vault_id ~now () =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.t3 time (T.option T.string) (T.option T.string) ->* session_t)
           ("SELECT " ^ session_cols
          ^ {| FROM sessions WHERE revoked_at IS NULL AND expires_at > $1
               AND (CAST($2 AS TEXT) IS NULL OR agent_id = $2) AND (CAST($3 AS TEXT) IS NULL OR vault_id = $3)
               ORDER BY created_at|}
           ))
        (now, agent_id, vault_id))

let get_session pool id =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? s =
        C.find_opt
          ((T.string ->? session_t)
             ("SELECT " ^ session_cols ^ " FROM sessions WHERE id = ?"))
          id
      in
      not_found "session" s)

let revoke_session ?run_token_id pool id ~now =
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? found =
        C.find_opt
          ((T.t2 T.string (T.option T.string) ->? T.t2 T.string T.string)
             "SELECT vault_id, agent_id FROM sessions WHERE id = $1 AND \
              (CAST($2 AS TEXT) IS NULL OR run_token_id = $2)")
          (id, run_token_id)
      in
      match found with
      | None -> fail (Not_found "session")
      | Some (vault_id, agent_id) ->
          record "session.revoke" ~vault_id ~target_kind:"session" ~target_id:id
            ~changes:[ ("agent_id", `String agent_id) ];
          C.exec
            ((T.t2 time T.string ->. T.unit)
               "UPDATE sessions SET revoked_at = ? WHERE id = ? AND revoked_at \
                IS NULL")
            (now, id))

type usable = {
  session_id : string;
  agent_id : string;
  agent_name : string;
  vault : vault;
  expires_at : Ptime.t;
  label : string option;
}

let find_usable_session pool ~token_hash ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.t2 T.string time
         ->? T.t6 T.string T.string T.string vault_t time (T.option T.string))
           ("SELECT s.id, s.agent_id, a.name, " ^ vault_cols
          ^ {|, s.expires_at, s.label
               FROM sessions s
               JOIN agents a ON a.id = s.agent_id
               JOIN vaults v ON v.id = s.vault_id
               JOIN agent_vaults g ON g.agent_id = s.agent_id AND g.vault_id = s.vault_id
               WHERE s.token_hash = $1 AND s.revoked_at IS NULL AND s.expires_at > $2|}
           ))
        (token_hash, now))
  |> Lwt_result.map
       (Option.map
          (fun (session_id, agent_id, agent_name, vault, expires_at, label) ->
            { session_id; agent_id; agent_name; vault; expires_at; label }))

(* Run tokens *)

type run_token = {
  id : string;
  name : string;
  agent_id : string;
  agent_name : string;
  vault_id : string;
  vault_name : string;
  created_by : string option;
  created_at : Ptime.t;
  last_used_at : Ptime.t option;
  expires_at : Ptime.t option;
}

let run_token_t =
  T.product
    (fun
      id
      name
      agent_id
      agent_name
      vault_id
      vault_name
      created_by
      created_at
      last_used_at
      expires_at
    ->
      {
        id;
        name;
        agent_id;
        agent_name;
        vault_id;
        vault_name;
        created_by;
        created_at;
        last_used_at;
        expires_at;
      })
  @@ T.proj T.string (fun (t : run_token) -> t.id)
  @@ T.proj T.string (fun (t : run_token) -> t.name)
  @@ T.proj T.string (fun (t : run_token) -> t.agent_id)
  @@ T.proj T.string (fun (t : run_token) -> t.agent_name)
  @@ T.proj T.string (fun (t : run_token) -> t.vault_id)
  @@ T.proj T.string (fun (t : run_token) -> t.vault_name)
  @@ T.proj (T.option T.string) (fun (t : run_token) -> t.created_by)
  @@ T.proj time (fun (t : run_token) -> t.created_at)
  @@ T.proj (T.option time) (fun (t : run_token) -> t.last_used_at)
  @@ T.proj (T.option time) (fun (t : run_token) -> t.expires_at)
  @@ T.proj_end

let run_token_select =
  {|SELECT r.id, r.name, r.agent_id, a.name, r.vault_id, v.name, r.created_by,
       r.created_at, r.last_used_at, r.expires_at
     FROM run_tokens r
     JOIN agents a ON a.id = r.agent_id
     JOIN vaults v ON v.id = r.vault_id|}

let create_run_token pool ~name ~agent_id ~vault_id ~token_hash ~created_by
    ~expires_at =
  let id = new_id () in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? granted =
            C.find
              ((T.t2 T.string T.string ->! T.int)
                 "SELECT count(*) FROM agent_vaults WHERE agent_id = ? AND \
                  vault_id = ?")
              (agent_id, vault_id)
          in
          if granted = 0 then
            fail (Invalid "the agent has no access to the vault")
          else
            let*? () =
              check_maker (module C) ~vault_id ~created_by ~what:"the run token"
            in
            let*? () =
              C.exec
                ((T.t7 T.string T.string T.string T.string T.string
                    (T.option T.string)
                    (T.t2 time (T.option time))
                 ->. T.unit)
                   {|INSERT INTO run_tokens (id, name, agent_id, vault_id, token_hash, created_by, created_at, expires_at)
                     VALUES (?, ?, ?, ?, ?, ?, ?, ?)|})
                ( id,
                  name,
                  agent_id,
                  vault_id,
                  token_hash,
                  created_by,
                  (now (), expires_at) )
            in
            let+? r =
              C.find
                ((T.string ->! run_token_t)
                   (run_token_select ^ " WHERE r.id = ?"))
                id
            in
            record "run_token.create" ~vault_id ~target_kind:"run_token"
              ~target_id:id ~target_name:name
              ~changes:
                [
                  ("name", `String name);
                  ("agent", `String r.agent_name);
                  ("expires_at", opt_json time_json expires_at);
                ];
            r))

let list_run_tokens pool ?agent_id () =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.option T.string ->* run_token_t)
           (run_token_select
          ^ " WHERE (CAST($1 AS TEXT) IS NULL OR r.agent_id = $1) ORDER BY \
             a.name, r.name, r.id"))
        agent_id)

let delete_run_token pool ?agent_id id ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? found =
            C.find_opt
              ((T.t2 T.string (T.option T.string) ->? run_token_t)
                 (run_token_select
                ^ " WHERE r.id = $1 AND (CAST($2 AS TEXT) IS NULL OR \
                   r.agent_id = $2)"))
              (id, agent_id)
          in
          match found with
          | None -> fail (Not_found "run token")
          | Some r ->
              record "run_token.delete" ~vault_id:r.vault_id
                ~vault_name:r.vault_name ~target_kind:"run_token" ~target_id:id
                ~target_name:r.name
                ~changes:[ ("agent", `String r.agent_name) ];
              (* An agent could make a new session with the token right after
                 its sessions were revoked, so its sessions go with it. *)
              let*? () =
                C.exec
                  ((T.t2 time T.string ->. T.unit)
                     "UPDATE sessions SET revoked_at = ? WHERE run_token_id = \
                      ? AND revoked_at IS NULL")
                  (now, id)
              in
              C.exec
                ((T.string ->. T.unit) "DELETE FROM run_tokens WHERE id = ?")
                id))

let find_run_token pool ~token_hash ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? r =
        C.find_opt
          ((T.t2 T.string time ->? run_token_t)
             (run_token_select
            ^ " WHERE r.token_hash = $1 AND (r.expires_at IS NULL OR \
               r.expires_at > $2)"))
          (token_hash, now)
      in
      match r with
      | None -> Lwt.return (Ok None)
      | Some r ->
          let+? () =
            C.exec
              ((T.t2 time T.string ->. T.unit)
                 "UPDATE run_tokens SET last_used_at = ? WHERE id = ?")
              (now, r.id)
          in
          Some { r with last_used_at = Some now })

(* Agent tokens: an agent's token for the proxy, on every vault the agent has
   access to. Only an owner makes one, and it is usable only while the owner
   who made it is one: deleting the user or taking the role deletes the
   user's agent tokens ([revoke_made_by]). *)

type agent_token = {
  id : string;
  agent_id : string;
  agent_name : string;
  name : string;
  created_by : string option;
  created_by_email : string option;
  created_at : Ptime.t;
  last_used_at : Ptime.t option;
  expires_at : Ptime.t option;
}

let agent_token_t =
  T.product
    (fun
      id
      agent_id
      agent_name
      name
      created_by
      created_by_email
      created_at
      last_used_at
      expires_at
    ->
      {
        id;
        agent_id;
        agent_name;
        name;
        created_by;
        created_by_email;
        created_at;
        last_used_at;
        expires_at;
      })
  @@ T.proj T.string (fun (t : agent_token) -> t.id)
  @@ T.proj T.string (fun (t : agent_token) -> t.agent_id)
  @@ T.proj T.string (fun (t : agent_token) -> t.agent_name)
  @@ T.proj T.string (fun (t : agent_token) -> t.name)
  @@ T.proj (T.option T.string) (fun (t : agent_token) -> t.created_by)
  @@ T.proj (T.option T.string) (fun (t : agent_token) -> t.created_by_email)
  @@ T.proj time (fun (t : agent_token) -> t.created_at)
  @@ T.proj (T.option time) (fun (t : agent_token) -> t.last_used_at)
  @@ T.proj (T.option time) (fun (t : agent_token) -> t.expires_at)
  @@ T.proj_end

let agent_token_select =
  {|SELECT t.id, t.agent_id, a.name, t.name, t.created_by, u.email,
       t.created_at, t.last_used_at, t.expires_at
     FROM agent_tokens t
     JOIN agents a ON a.id = t.agent_id
     LEFT JOIN users u ON u.id = t.created_by|}

let max_agent_token_name = 100

let create_agent_token pool ~agent_id ~name ~token_hash ~created_by ~expires_at
    =
  let id = new_id () in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          (* The maker's role is read again here: the API's and the UI's
             checks read it on another connection before. *)
          let*? owner =
            C.find
              ((T.string ->! T.int)
                 "SELECT count(*) FROM users WHERE id = ? AND instance_role = \
                  'owner'")
              created_by
          in
          if owner = 0 then fail (Forbidden "only an owner makes agent tokens")
          else if String.trim name = "" then fail (Invalid "name is required")
          else if String.length name > max_agent_token_name then
            fail
              (Invalid
                 (Printf.sprintf "name is longer than %d bytes"
                    max_agent_token_name))
          else
            let*? () =
              C.exec
                ((T.t7 T.string T.string T.string T.string T.string time
                    (T.option time)
                 ->. T.unit)
                   {|INSERT INTO agent_tokens (id, agent_id, name, token_hash, created_by, created_at, expires_at)
                     VALUES (?, ?, ?, ?, ?, ?, ?)|})
                (id, agent_id, name, token_hash, created_by, now (), expires_at)
            in
            let+? t =
              C.find
                ((T.string ->! agent_token_t)
                   (agent_token_select ^ " WHERE t.id = ?"))
                id
            in
            record "agent_token.create" ~target_kind:"agent_token" ~target_id:id
              ~target_name:name
              ~changes:
                [
                  ("name", `String name);
                  ("agent", `String t.agent_name);
                  ("expires_at", opt_json time_json expires_at);
                ];
            t))

let list_agent_tokens pool ?agent_id () =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.option T.string ->* agent_token_t)
           (agent_token_select
          ^ " WHERE (CAST($1 AS TEXT) IS NULL OR t.agent_id = $1) ORDER BY \
             a.name, t.name, t.id"))
        agent_id)

let delete_agent_token pool ~agent_id id =
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? found =
        C.find_opt
          ((T.t2 T.string T.string ->? agent_token_t)
             (agent_token_select ^ " WHERE t.id = ? AND t.agent_id = ?"))
          (id, agent_id)
      in
      match found with
      | None -> fail (Not_found "agent token")
      | Some t ->
          record "agent_token.delete" ~target_kind:"agent_token" ~target_id:id
            ~target_name:t.name
            ~changes:[ ("agent", `String t.agent_name) ];
          C.exec
            ((T.string ->. T.unit) "DELETE FROM agent_tokens WHERE id = ?")
            id)

type agent_use = {
  token_id : string;
  token_name : string;
  agent_id : string;
  agent_name : string;
  vault : vault;
  last_used_at : Ptime.t option;
}

(* The agent token of [token_hash] on the vault named [vault]: one query, so
   that a vault that does not exist, one that the agent has no access to, a
   token that expired or was revoked and one whose maker is no longer an
   owner all give [None] the same way. *)
let find_agent_use pool ~token_hash ~vault ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.t3 T.string T.string time
         ->? T.t6 T.string T.string T.string T.string vault_t (T.option time))
           ("SELECT t.id, t.name, t.agent_id, a.name, " ^ vault_cols
          ^ {|, t.last_used_at
               FROM agent_tokens t
               JOIN agents a ON a.id = t.agent_id
               JOIN users u ON u.id = t.created_by AND u.instance_role = 'owner'
               JOIN agent_vaults g ON g.agent_id = t.agent_id
               JOIN vaults v ON v.id = g.vault_id
               WHERE t.token_hash = $1 AND v.name = $2
                 AND (t.expires_at IS NULL OR t.expires_at > $3)|}
           ))
        (token_hash, vault, now))
  |> Lwt_result.map
       (Option.map
          (fun
            (token_id, token_name, agent_id, agent_name, vault, last_used_at) ->
            { token_id; token_name; agent_id; agent_name; vault; last_used_at }))

(* When the proxy last took the token, to the nearest few minutes: a write
   for each request would be too many. *)
let agent_token_touch = Ptime.Span.of_int_s 600

let touch_agent_token pool (u : agent_use) ~now =
  let stale =
    match u.last_used_at with
    | None -> true
    | Some t ->
        Ptime.is_later now
          ~than:(Option.get (Ptime.add_span t agent_token_touch))
  in
  if not stale then Lwt.return (Ok ())
  else
    use pool (fun (module C : Caqti_lwt.CONNECTION) ->
        C.exec
          ((T.t2 time T.string ->. T.unit)
             "UPDATE agent_tokens SET last_used_at = ? WHERE id = ?")
          (now, u.token_id))

(* Request log *)

type log_entry = {
  log_id : int;
  time : Ptime.t;
  vault_id : string;
  agent_name : string;
  session_id : string option;
  session_label : string option;
  meth : string;
  scheme : string;
  host : string;
  port : int;
  path : string;
  service_name : string option;
  decision : string;
  credential_keys : string list;
  status : int;
  upstream_status : int option;
  error : string option;
  duration_ms : int;
  request_bytes : int;
  response_bytes : int;
  agent_token_id : string option;
  agent_token_name : string option;
}

let log_t =
  T.product
    (fun
      log_id
      time
      vault_id
      agent_name
      session_id
      session_label
      meth
      scheme
      host
      port
      path
      service_name
      decision
      credential_keys
      status
      upstream_status
      error
      duration_ms
      request_bytes
      response_bytes
      agent_token_id
      agent_token_name
    ->
      {
        log_id;
        time;
        vault_id;
        agent_name;
        session_id;
        session_label;
        meth;
        scheme;
        host;
        port;
        path;
        service_name;
        decision;
        credential_keys;
        status;
        upstream_status;
        error;
        duration_ms;
        request_bytes;
        response_bytes;
        agent_token_id;
        agent_token_name;
      })
  @@ T.proj T.int (fun l -> l.log_id)
  @@ T.proj time (fun l -> l.time)
  @@ T.proj T.string (fun l -> l.vault_id)
  @@ T.proj T.string (fun l -> l.agent_name)
  @@ T.proj (T.option T.string) (fun l -> l.session_id)
  @@ T.proj (T.option T.string) (fun l -> l.session_label)
  @@ T.proj T.string (fun l -> l.meth)
  @@ T.proj T.string (fun l -> l.scheme)
  @@ T.proj T.string (fun l -> l.host)
  @@ T.proj T.int (fun l -> l.port)
  @@ T.proj T.string (fun l -> l.path)
  @@ T.proj (T.option T.string) (fun l -> l.service_name)
  @@ T.proj T.string (fun l -> l.decision)
  @@ T.proj string_list (fun l -> l.credential_keys)
  @@ T.proj T.int (fun l -> l.status)
  @@ T.proj (T.option T.int) (fun l -> l.upstream_status)
  @@ T.proj (T.option T.string) (fun l -> l.error)
  @@ T.proj T.int (fun l -> l.duration_ms)
  @@ T.proj T.int (fun l -> l.request_bytes)
  @@ T.proj T.int (fun l -> l.response_bytes)
  @@ T.proj (T.option T.string) (fun l -> l.agent_token_id)
  @@ T.proj (T.option T.string) (fun l -> l.agent_token_name)
  @@ T.proj_end

(* The columns after id, which the database numbers. *)
let log_data_cols =
  "time, vault_id, agent_name, session_id, session_label, method, scheme, \
   host, port, path, service_name, decision, credential_keys, status, \
   upstream_status, error, duration_ms, request_bytes, response_bytes, \
   agent_token_id, agent_token_name"

let log_cols = "id, " ^ log_data_cols

let log_text s =
  if String.is_valid_utf_8 s && not (String.contains s '\000') then s
  else
    let b = Buffer.create (String.length s + 8) in
    let rec go i =
      if i < String.length s then
        let d = String.get_utf_8_uchar s i in
        let n = Uchar.utf_decode_length d in
        if Uchar.utf_decode_is_valid d && s.[i] <> '\000' then (
          Buffer.add_substring b s i n;
          go (i + n))
        else (
          Printf.bprintf b "%%%02X" (Char.code s.[i]);
          go (i + 1))
    in
    go 0;
    Buffer.contents b

(* The entry's id, $1, is not written: the database numbers the row. The
   strings that come from the agent's request go through [log_text]:
   PostgreSQL refuses text that is not UTF-8, and a request must not leave
   the log because of its bytes. *)
let insert_log pool entry =
  let text = Option.map log_text in
  let entry =
    {
      entry with
      meth = log_text entry.meth;
      host = log_text entry.host;
      path = log_text entry.path;
      error = text entry.error;
      session_label = text entry.session_label;
      service_name = text entry.service_name;
      agent_token_name = text entry.agent_token_name;
    }
  in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.exec
        ((log_t ->. T.unit)
           ("INSERT INTO request_logs (" ^ log_data_cols
          ^ ") VALUES ($2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, \
             $14, $15, $16, $17, $18, $19, $20, $21, $22)"))
        entry)

type log_filter = {
  service : string option;
  agent : string option;
  label : string option;
  status : int option;
  since : Ptime.t option;
  until : Ptime.t option;
  before_id : int option;
  limit : int;
}

let default_filter =
  {
    service = None;
    agent = None;
    label = None;
    status = None;
    since = None;
    until = None;
    before_id = None;
    limit = 100;
  }

let list_logs pool ~vault_id f =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.t9 T.string (T.option T.string) (T.option T.string)
            (T.option T.string) (T.option T.int) (T.option time) (T.option time)
            (T.option T.int) T.int
         ->* log_t)
           ("SELECT " ^ log_cols
          ^ {| FROM request_logs WHERE vault_id = $1
               AND (CAST($2 AS TEXT) IS NULL OR service_name = $2)
               AND (CAST($3 AS TEXT) IS NULL OR agent_name = $3)
               AND (CAST($4 AS TEXT) IS NULL OR session_label = $4)
               AND ($5 IS NULL OR status = $5)
               AND (CAST($6 AS TEXT) IS NULL OR time >= $6)
               AND (CAST($7 AS TEXT) IS NULL OR time < $7)
               AND ($8 IS NULL OR id < $8)
               ORDER BY id DESC LIMIT $9|}
           ))
        ( vault_id,
          f.service,
          f.agent,
          f.label,
          f.status,
          f.since,
          f.until,
          f.before_id,
          max 1 (min f.limit 1000) ))

let trim_logs pool ~older_than ~max_rows_per_vault =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? () =
        C.exec
          ((time ->. T.unit) "DELETE FROM request_logs WHERE time < ?")
          older_than
      in
      if max_rows_per_vault <= 0 then Lwt.return (Ok ())
      else
        C.exec
          ((T.int ->. T.unit)
             {|DELETE FROM request_logs WHERE id IN (
                 SELECT id FROM (
                   SELECT id, row_number() OVER (PARTITION BY vault_id ORDER BY id DESC) AS n
                   FROM request_logs) AS r
                 WHERE n > ?)|})
          max_rows_per_vault)

(* The record of administrative changes *)

type audit_event = {
  event_id : int;
  event_time : Ptime.t;
  actor : actor;
  event_vault_id : string option;
  event_vault_name : string option;
  event_action : string;
  event_target_kind : string;
  event_target_id : string option;
  event_target_name : string option;
  proposal_id : string option;
  event_changes : Yojson.Safe.t;
}

let audit_t =
  let opt = T.option T.string in
  T.product
    (fun
      event_id
      event_time
      actor_kind
      actor_id
      actor_label
      auth_kind
      auth_id
      event_vault_id
      event_vault_name
      event_action
      event_target_kind
      event_target_id
      event_target_name
      proposal_id
      event_changes
    ->
      {
        event_id;
        event_time;
        actor = { actor_kind; actor_id; actor_label; auth_kind; auth_id };
        event_vault_id;
        event_vault_name;
        event_action;
        event_target_kind;
        event_target_id;
        event_target_name;
        proposal_id;
        event_changes;
      })
  @@ T.proj T.int (fun e -> e.event_id)
  @@ T.proj time (fun e -> e.event_time)
  @@ T.proj T.string (fun e -> e.actor.actor_kind)
  @@ T.proj opt (fun e -> e.actor.actor_id)
  @@ T.proj T.string (fun e -> e.actor.actor_label)
  @@ T.proj T.string (fun e -> e.actor.auth_kind)
  @@ T.proj opt (fun e -> e.actor.auth_id)
  @@ T.proj opt (fun e -> e.event_vault_id)
  @@ T.proj opt (fun e -> e.event_vault_name)
  @@ T.proj T.string (fun e -> e.event_action)
  @@ T.proj T.string (fun e -> e.event_target_kind)
  @@ T.proj opt (fun e -> e.event_target_id)
  @@ T.proj opt (fun e -> e.event_target_name)
  @@ T.proj opt (fun e -> e.proposal_id)
  @@ T.proj json (fun e -> e.event_changes)
  @@ T.proj_end

type audit_filter = {
  audit_vault_id : string option;
  audit_actor : string option;
  audit_action : string option;
  audit_target : string option;
  audit_since : Ptime.t option;
  audit_until : Ptime.t option;
  audit_before_id : int option;
  audit_limit : int;
  audit_viewer : string option;
  audit_hide_refresh : bool;
}

let audit_filter =
  {
    audit_vault_id = None;
    audit_actor = None;
    audit_action = None;
    audit_target = None;
    audit_since = None;
    audit_until = None;
    audit_before_id = None;
    audit_limit = 100;
    audit_viewer = None;
    audit_hide_refresh = false;
  }

(* [actor] is a user's or an agent's ID or label (an email, an agent's
   name); [target], the ID or the name of what was changed. *)
(* The actions about what is inside a vault. [list_audit] hides them from a
   viewer who is not a member, while the vault is there: once it is deleted,
   its record is open to the owners, as nothing is left inside it. *)
let content_actions =
  {|(a.action LIKE 'service.%' OR a.action LIKE 'credential.%'
     OR a.action LIKE 'session.%' OR a.action LIKE 'run_token.%'
     OR a.action LIKE 'proposal.%'
     OR a.action IN ('agent.grant', 'agent.revoke'))|}

let list_audit pool f =
  let opt = T.option T.string in
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.t9 opt opt opt opt (T.option time) (T.option time) (T.option T.int)
            T.int opt
         ->* audit_t)
           ({|SELECT id, time, actor_kind, actor_id, actor_label, auth_kind,
               auth_id, vault_id, vault_name, action, target_kind,
               CASE WHEN hidden = 1 THEN NULL ELSE target_id END,
               CASE WHEN hidden = 1 THEN NULL ELSE target_name END,
               CASE WHEN hidden = 1 THEN NULL ELSE proposal_id END,
               CASE WHEN hidden = 1 THEN 'null' ELSE changes END
             FROM (SELECT a.*,
                     CASE WHEN CAST($9 AS TEXT) IS NOT NULL
                       AND a.vault_id IS NOT NULL AND |}
          ^ content_actions
          ^ {|
                       AND EXISTS (SELECT 1 FROM vaults v WHERE v.id = a.vault_id)
                       AND NOT EXISTS (SELECT 1 FROM vault_members m
                         WHERE m.vault_id = a.vault_id AND m.user_id = $9)
                     THEN 1 ELSE 0 END AS hidden
                   FROM audit_events a) e
             WHERE (CAST($1 AS TEXT) IS NULL OR vault_id = $1)
               AND (CAST($2 AS TEXT) IS NULL OR actor_id = $2 OR actor_label = $2)
               AND (CAST($3 AS TEXT) IS NULL OR action = $3)
               AND (CAST($4 AS TEXT) IS NULL
                    OR (hidden = 0 AND (target_id = $4 OR target_name = $4)))
               AND (CAST($5 AS TEXT) IS NULL OR time >= $5)
               AND (CAST($6 AS TEXT) IS NULL OR time < $6)
               AND ($7 IS NULL OR id < $7)|}
           ^ (if f.audit_hide_refresh then
                {|
               AND action <> 'credential.refresh'|}
              else "")
           ^ {|
             ORDER BY id DESC LIMIT $8|}))
        ( f.audit_vault_id,
          f.audit_actor,
          f.audit_action,
          f.audit_target,
          f.audit_since,
          f.audit_until,
          f.audit_before_id,
          max 1 (min f.audit_limit 1000),
          f.audit_viewer ))

let trim_audit pool ~older_than =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.exec
        ((time ->. T.unit) "DELETE FROM audit_events WHERE time < ?")
        older_than)

(* Proposals, created by agents *)

let create_proposal pool ~(session : usable) ~services ~credentials ~message
    ~now =
  let vault_id = session.vault.id in
  let id = new_id () in
  let expires_at = Option.get (Ptime.add_span now proposal_lifetime) in
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? enabled =
        C.find_opt
          ((T.string ->? T.bool)
             "SELECT proposals_enabled FROM vaults WHERE id = ?")
          vault_id
      in
      let count sql arg =
        C.find ((T.t2 T.string time ->! T.int) sql) (arg, now)
      in
      let*? in_vault =
        count
          "SELECT count(*) FROM proposals WHERE vault_id = ? AND status = \
           'pending' AND expires_at > ?"
          vault_id
      in
      let*? of_agent =
        count
          "SELECT count(*) FROM proposals WHERE agent_id = ? AND status = \
           'pending' AND expires_at > ?"
          session.agent_id
      in
      let*? existing =
        C.collect_list
          ((T.string ->* T.t2 T.string T.string)
             "SELECT key, kind FROM credentials WHERE vault_id = ?")
          vault_id
      in
      let*? rows =
        C.collect_list
          ((T.string ->* service_read_row)
             ("SELECT " ^ service_cols ^ " FROM services WHERE vault_id = ?"))
          vault_id
      in
      let current, _ = decode_services rows in
      (* A rule that another service has fails on approval: say so now,
         before a person enters values. The agent sees its vault's services
         with GET /api/v1/session. *)
      let taken =
        List.find_map
          (fun (s : Service.t) ->
            List.find_map
              (fun (e : service) ->
                if e.service.name <> s.name && Service.same_rule e.service s
                then Some e.service.name
                else None)
              current)
          services
      in
      let slot_keys = List.map (fun s -> s.key) credentials in
      let oauth k = List.assoc_opt k existing = Some "oauth" in
      let keys = List.concat_map Service.keys services in
      let missing =
        List.filter
          (fun k -> not (List.mem_assoc k existing || List.mem k slot_keys))
          keys
        |> List.sort_uniq compare
      in
      if enabled <> Some true then
        fail (Forbidden "the vault does not take proposals")
      else if taken <> None then
        fail
          (Conflict
             ("a service with the same host, port and path prefix exists: "
            ^ Option.get taken))
      else if in_vault >= max_pending_per_vault then
        fail
          (Conflict
             (Printf.sprintf
                "the vault has %d pending proposals, the most it takes; wait \
                 for one to be decided or to expire"
                in_vault))
      else if of_agent >= max_pending_per_agent then
        fail
          (Conflict
             (Printf.sprintf
                "the agent has %d pending proposals, the most it may have; \
                 wait for one to be decided or to expire"
                of_agent))
      else if
        List.length services > max_proposal_services
        || List.length credentials > max_proposal_slots
      then
        fail
          (Invalid
             (Printf.sprintf "a proposal has at most %d services and %d slots"
                max_proposal_services max_proposal_slots))
      else if missing <> [] then
        fail
          (Invalid
             ("credentials do not exist: " ^ String.concat ", " missing
            ^ "; add a slot for each"))
      else if List.exists oauth keys || List.exists oauth slot_keys then
        fail
          (Invalid
             "a proposal cannot use or replace an OAuth credential of the \
              vault; a person changes those")
      else if
        List.length (List.filter (fun s -> s.oauth <> None) credentials) > 1
      then fail (Invalid "a proposal has at most one OAuth slot")
      else (
        record "proposal.create" ~vault_id ~target_kind:"proposal" ~target_id:id
          ~changes:(proposal_changes services credentials);
        let p =
          {
            id;
            vault_id;
            agent_id = Some session.agent_id;
            agent_name = session.agent_name;
            session_id = Some session.session_id;
            session_label = session.label;
            status = Pending;
            services;
            credentials;
            message;
            created_at = now;
            expires_at;
            decided_by = None;
            decided_at = None;
            reason = None;
          }
        in
        let+? () =
          C.exec
            ((proposal_t ->. T.unit)
               {|INSERT INTO proposals (id, vault_id, agent_id, agent_name,
                   session_id, session_label, status, services, credentials,
                   message, created_at, expires_at, decided_by, decided_at,
                   reason)
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)|})
            p
        in
        p))

(* A proposal that cannot be read is logged and left out. *)
let list_proposals pool ~vault_id ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.collect_list
        ((T.string ->* proposal_read_t)
           ("SELECT " ^ proposal_cols ^ proposal_from
          ^ "WHERE p.vault_id = ? ORDER BY p.created_at DESC, p.id"))
        vault_id)
  |> Lwt_result.map
       (List.filter_map (fun r ->
            Result.to_option (Result.map (as_of ~now) (proposal_row r))))

let get_proposal pool ?agent_id ~vault_id id ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? p =
        C.find_opt
          ((T.t3 T.string T.string (T.option T.string) ->? proposal_read_t)
             ("SELECT " ^ proposal_cols ^ proposal_from
            ^ "WHERE p.id = $1 AND p.vault_id = $2 AND (CAST($3 AS TEXT) IS \
               NULL OR p.agent_id = $3)"))
          (id, vault_id, agent_id)
      in
      let*? p = not_found "proposal" p in
      Lwt.return (proposal_row p))
  |> Lwt_result.map (as_of ~now)

(* Approving and rejecting, in the Web UI *)

type proposal_view = {
  proposal : proposal;
  vault : vault;
  vault_services : service list;
  vault_keys : (string * bool) list;
  vault_token_urls : string list;
  vault_authorize_urls : string list;
  version : string;
}

(* Everything the approval page shows, read in one transaction, and a hash of
   it: the proposal's state, the vault's policy and the times of its services
   and credentials. *)
let proposal_context (module C : Caqti_lwt.CONNECTION) ~vault_id id ~now =
  let*? p =
    C.find_opt
      ((T.t2 T.string T.string ->? proposal_read_t)
         ("SELECT " ^ proposal_cols ^ proposal_from
        ^ "WHERE p.id = ? AND p.vault_id = ?"))
      (id, vault_id)
  in
  let*? p = not_found "proposal" p in
  let*? p = Lwt.return (proposal_row p) in
  let*? v =
    C.find_opt
      ((T.string ->? vault_t)
         ("SELECT " ^ vault_cols ^ " FROM vaults v WHERE v.id = ?"))
      vault_id
  in
  let*? v = not_found "vault" v in
  let*? rows =
    C.collect_list
      ((T.string ->* service_read_row)
         ("SELECT " ^ service_cols
        ^ " FROM services WHERE vault_id = ? ORDER BY name"))
      vault_id
  in
  let services, _ = decode_services rows in
  let*? creds =
    C.collect_list
      ((T.string ->* T.t3 T.string T.string time)
         "SELECT key, kind, updated_at FROM credentials WHERE vault_id = ? \
          ORDER BY key")
      vault_id
  in
  let*? token_urls =
    C.collect_list
      ((T.string ->* T.string)
         "SELECT DISTINCT o.token_url FROM oauth_credentials o JOIN \
          credentials c ON c.id = o.credential_id WHERE c.vault_id = ? AND \
          c.kind = 'oauth' ORDER BY o.token_url")
      vault_id
  in
  let*? authorize_urls =
    C.collect_list
      ((T.string ->* T.string)
         "SELECT DISTINCT o.authorize_url FROM oauth_credentials o JOIN \
          credentials c ON c.id = o.credential_id WHERE c.vault_id = ? AND \
          c.kind = 'oauth' AND o.authorize_url IS NOT NULL ORDER BY \
          o.authorize_url")
      vault_id
  in
  let p = as_of ~now p in
  let t = Ptime.to_rfc3339 ~frac_s:6 in
  let version =
    Keystile_crypto.Crypto.hash_token
      (String.concat "\n"
         ([
            p.id;
            string_of_proposal_status p.status;
            Decision.string_of_policy v.policy;
            t v.updated_at;
          ]
         @ List.map
             (fun (s : service) -> String.concat " " [ s.id; t s.updated_at ])
             services
         @ List.map
             (fun (k, kind, u) -> String.concat " " [ k; kind; t u ])
             creds))
  in
  Lwt.return
    (Ok
       {
         proposal = p;
         vault = v;
         vault_services = services;
         vault_keys = List.map (fun (k, kind, _) -> (k, kind = "oauth")) creds;
         vault_token_urls = token_urls;
         vault_authorize_urls = authorize_urls;
         version;
       })

let view_proposal pool ~vault_id id ~now =
  use pool (fun c -> proposal_context c ~vault_id id ~now)

type approval = Approved of proposal | Stale of proposal_view

let decide (module C : Caqti_lwt.CONNECTION) ~id ~status ~now ~reason =
  let user = Option.bind (Lwt.get actor_key) (fun a -> a.actor_id) in
  C.exec
    ((T.t4 T.string (T.option T.string) time (T.t2 (T.option T.string) T.string)
     ->. T.unit)
       "UPDATE proposals SET status = ?, decided_by = ?, decided_at = ?, \
        reason = ? WHERE id = ?")
    (string_of_proposal_status status, user, now, (reason, id))

type oauth_write = {
  oauth_key : string;
  oauth_ciphertext : string;
  oauth_client : oauth_client;
  oauth_secrets : oauth_secrets;
  oauth_expires_at : Ptime.t option;
  oauth_authorize_url : string;
}

let approve_proposal pool ?oauth ~vault_id id ~version ~values ~now =
  use pool (fun ((module C : Caqti_lwt.CONNECTION) as c) ->
      Lwt.with_value proposal_key (Some id) (fun () ->
          transaction
            (module C)
            (fun () ->
              let*? view = proposal_context c ~vault_id id ~now in
              let p = view.proposal in
              if view.version <> version then Lwt.return (Ok (Stale view))
              else if p.status <> Pending then
                fail
                  (Invalid
                     ("the proposal is " ^ string_of_proposal_status p.status))
              else if not view.vault.proposals_enabled then
                fail (Forbidden "the vault does not take proposals")
              else
                let missing =
                  List.filter
                    (fun (sl : slot) ->
                      sl.oauth = None
                      &&
                      match List.assoc_opt sl.key values with
                      | Some v -> v = ""
                      | None -> true)
                    p.credentials
                in
                (* The OAuth credential must be the one that the slot
                   describes, connected now. *)
                let oauth_matches =
                  match
                    ( List.find_opt
                        (fun (sl : slot) -> sl.oauth <> None)
                        p.credentials,
                      oauth )
                  with
                  | None, None -> true
                  | Some { key; oauth = Some o; _ }, Some w ->
                      w.oauth_key = key
                      && w.oauth_client = slot_client o
                      && w.oauth_authorize_url = o.authorize_url
                  | _ -> false
                in
                let is_oauth k = List.assoc_opt k view.vault_keys = Some true in
                if not oauth_matches then
                  fail
                    (Invalid
                       "the OAuth credential is not the one that the proposal \
                        describes")
                else if missing <> [] then
                  fail
                    (Invalid
                       ("enter a value for "
                       ^ String.concat ", "
                           (List.map (fun (sl : slot) -> sl.key) missing)))
                else if
                  List.exists (fun (sl : slot) -> is_oauth sl.key) p.credentials
                  || List.exists
                       (fun s -> List.exists is_oauth (Service.keys s))
                       p.services
                then
                  fail
                    (Invalid
                       "a proposal cannot use or set an OAuth credential; a \
                        person changes those")
                else
                  (* The same checks as for a service that a person sends.
                     A service keeps whether it is enabled, which a proposal
                     does not set; a new one is enabled. *)
                  let*? services =
                    List.fold_right
                      (fun (s : Service.t) acc ->
                        let*? acc = acc in
                        let enabled =
                          match
                            List.find_opt
                              (fun (e : service) -> e.service.name = s.name)
                              view.vault_services
                          with
                          | Some e -> e.service.enabled
                          | None -> true
                        in
                        let j =
                          match Json.service_to_json s with
                          | `Assoc l ->
                              `Assoc
                                (("enabled", `Bool enabled)
                                :: List.remove_assoc "enabled" l)
                          | j -> j
                        in
                        match Json.service_of_json j with
                        | Ok s -> Lwt.return (Ok (s :: acc))
                        | Error e -> fail (Invalid e))
                      p.services (Lwt.return (Ok []))
                  in
                  let*? () =
                    List.fold_left
                      (fun acc (sl : slot) ->
                        let*? () = acc in
                        match (sl.oauth, oauth) with
                        | Some _, Some w ->
                            write_oauth_credential
                              (module C)
                              ~refreshed_at:now
                              ~authorize_url:(Some w.oauth_authorize_url) ~now
                              ~vault_id ~key:sl.key
                              ~ciphertext:w.oauth_ciphertext
                              ~client:w.oauth_client ~secrets:w.oauth_secrets
                              ~expires_at:w.oauth_expires_at
                        | _ ->
                            let ciphertext = List.assoc sl.key values in
                            let*? () =
                              record_credential_set
                                (module C)
                                ~vault_id ~key:sl.key ~kind:"static"
                                [ ("value_set", `Bool true) ]
                            in
                            let*? _ =
                              upsert_credential
                                (module C)
                                ~vault_id ~key:sl.key ~kind:"static" ~ciphertext
                                ~now
                            in
                            Lwt.return (Ok ()))
                      (Lwt.return (Ok ())) p.credentials
                  in
                  let*? () =
                    List.fold_left
                      (fun acc (s : Service.t) ->
                        let*? () = acc in
                        match
                          List.find_opt
                            (fun (e : service) -> e.service.name = s.name)
                            view.vault_services
                        with
                        | Some old ->
                            record "service.update" ~vault_id
                              ~target_kind:"service" ~target_id:old.id
                              ~target_name:s.name
                              ~changes:
                                (changed_fields
                                   (service_fields old.service)
                                   (service_fields s));
                            write_service c ~insert:false
                              (encode_service old.id vault_id s old.created_at
                                 now)
                              s
                        | None ->
                            let sid = new_id () in
                            record "service.create" ~vault_id
                              ~target_kind:"service" ~target_id:sid
                              ~target_name:s.name ~changes:(service_fields s);
                            write_service c ~insert:true
                              (encode_service sid vault_id s now now)
                              s)
                      (Lwt.return (Ok ())) services
                  in
                  record "proposal.approve" ~vault_id ~target_kind:"proposal"
                    ~target_id:id
                    ~changes:(proposal_changes p.services p.credentials);
                  let+? () = decide c ~id ~status:Approved ~now ~reason:None in
                  Approved { p with status = Approved; decided_at = Some now })))
  |> conflict_as
       "a service with that name or the same host, port and path prefix exists"

let reject_proposal pool ~vault_id id ~reason ~now =
  write pool (fun c ->
      let*? view = proposal_context c ~vault_id id ~now in
      if view.proposal.status <> Pending then
        fail
          (Invalid
             ("the proposal is "
             ^ string_of_proposal_status view.proposal.status))
      else (
        record "proposal.reject" ~vault_id ~target_kind:"proposal" ~target_id:id
          ~changes:
            [
              ("reason", match reason with Some r -> `String r | None -> `Null);
            ];
        decide c ~id ~status:Rejected ~now ~reason))

(* Stored rows that this version would not accept, for keystile doctor *)

type stored_problem = { vault : string; what : string; problem : string }

let prefix_problem prefix =
  match Path.validate_prefix prefix with
  | Error e ->
      Some
        (Printf.sprintf
           "path prefix %s %s: a request that it would match is refused with \
            400"
           prefix e)
  | Ok p when p <> prefix ->
      Some
        (Printf.sprintf
           "path prefix %s is not normalized: it matches as %s, as before, and \
            is written %s when the service is saved again"
           prefix p p)
  | Ok _ -> None

let stored_problems pool ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let*? vaults =
        C.collect_list
          ((T.unit ->* T.t2 T.string T.string) "SELECT id, name FROM vaults")
          ()
      in
      let vault id = Option.value ~default:id (List.assoc_opt id vaults) in
      let*? rows =
        C.collect_list
          ((T.unit ->* service_read_row)
             ("SELECT " ^ service_cols ^ " FROM services ORDER BY name"))
          ()
      in
      let services =
        List.filter_map
          (fun row ->
            let _, vault_id, name, _, _, path_prefix, _, _, _, _ = row in
            let what = "service " ^ name in
            match decode_service row with
            | Error e ->
                Some
                  {
                    vault = vault vault_id;
                    what;
                    problem = "cannot be read: " ^ e;
                  }
            | Ok _ ->
                Option.bind path_prefix prefix_problem
                |> Option.map (fun problem ->
                    { vault = vault vault_id; what; problem }))
          rows
      in
      let*? proposals =
        C.collect_list
          ((T.unit ->* proposal_read_t)
             ("SELECT " ^ proposal_cols ^ proposal_from
            ^ "ORDER BY p.created_at, p.id"))
          ()
      in
      let proposals =
        List.concat_map
          (function
            | Error (id, vault_id, e) ->
                [
                  {
                    vault = vault vault_id;
                    what = "proposal " ^ id;
                    problem = "cannot be read: " ^ e;
                  };
                ]
            | Ok p -> (
                match as_of ~now p with
                | { status = Pending; _ } ->
                    List.filter_map
                      (fun (s : Service.t) ->
                        Option.bind s.rule.path_prefix prefix_problem
                        |> Option.map (fun problem ->
                            {
                              vault = vault p.vault_id;
                              what =
                                Printf.sprintf
                                  "pending proposal %s (service %s)" p.id s.name;
                              problem;
                            }))
                      p.services
                | _ -> []))
          proposals
      in
      Lwt.return (Ok (services @ proposals)))

(* Settings *)

let get_setting pool key =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.string ->? T.string) "SELECT value FROM settings WHERE key = ?")
        key)

let set_settings pool settings =
  write pool (fun (module C : Caqti_lwt.CONNECTION) ->
      let set (key, value) =
        let*? before =
          C.find_opt
            ((T.string ->? T.string) "SELECT value FROM settings WHERE key = ?")
            key
        in
        (* Saving the same value changes nothing, and records nothing. *)
        if before = Some value then Lwt.return (Ok ())
        else (
          record "settings.update" ~target_kind:"setting" ~target_name:key
            ~changes:
              [
                ( key,
                  from_to (opt_json (fun v -> `String v) before) (`String value)
                );
              ];
          C.exec
            ((T.t2 T.string T.string ->. T.unit)
               {|INSERT INTO settings (key, value) VALUES (?, ?)
                 ON CONFLICT (key) DO UPDATE SET value = excluded.value|})
            (key, value))
      in
      List.fold_left
        (fun acc s ->
          let*? () = acc in
          set s)
        (Lwt.return (Ok ())) settings)

let set_setting pool key value = set_settings pool [ (key, value) ]

(* OpenID Connect logins that wait for the provider *)

(* /oidc/login calls this without authentication: three statements, each
   committed on its own, without the write lock of [transaction]. The first
   two only make room, so that their failure (two servers' DELETEs that
   deadlock, say) is a warning; only the INSERT's is an error. Two puts at
   once may remove a few more than needed: the limit is a bound, not a
   count. *)
let put_oidc_flow pool ~key_hash ~ciphertext ~expires_at ~now ~max_flows =
  let room what p =
    Lwt.map
      (function
        | Ok () -> ()
        | Error e ->
            Log.warn (fun m ->
                m "OpenID Connect logins: %s: %s" what (error_message e)))
      p
  in
  Lwt.bind
    (room "removing the expired"
       (use pool (fun (module C : Caqti_lwt.CONNECTION) ->
            C.exec
              ((time ->. T.unit) "DELETE FROM oidc_flows WHERE expires_at <= ?")
              now)))
  @@ fun () ->
  (* When the table is full, the oldest flows make room. *)
  Lwt.bind
    (room "removing the oldest"
       (use pool (fun (module C : Caqti_lwt.CONNECTION) ->
            let*? n =
              C.find ((T.unit ->! T.int) "SELECT count(*) FROM oidc_flows") ()
            in
            if n < max_flows then Lwt.return (Ok ())
            else
              C.exec
                ((T.int ->. T.unit)
                   {|DELETE FROM oidc_flows WHERE key_hash IN (
                      SELECT key_hash FROM oidc_flows
                      ORDER BY expires_at, key_hash LIMIT ?)|})
                (n - max_flows + 1))))
  @@ fun () ->
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.exec
        ((T.t3 T.string T.octets time ->. T.unit)
           "INSERT INTO oidc_flows (key_hash, ciphertext, expires_at) VALUES \
            (?, ?, ?)")
        (key_hash, ciphertext, expires_at))

let take_oidc_flow pool ~key_hash =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.string ->? T.octets)
           "DELETE FROM oidc_flows WHERE key_hash = ? RETURNING ciphertext")
        key_hash)

(* Copying a database, for keystile migrate-db *)

let rec each l f =
  match l with
  | [] -> Lwt.return (Ok ())
  | x :: rest ->
      let*? () = f x in
      each rest f

let latest (module C : Caqti_lwt.CONNECTION) =
  let*? v =
    C.find ((T.unit ->! T.int) "SELECT version FROM schema_version") ()
  in
  if v = Schema.version then Lwt.return (Ok ())
  else
    fail
      (Invalid
         (Printf.sprintf
            "the database has schema version %d, not %d; start this keystile \
             on it once, then copy it"
            v Schema.version))

let count_rows (module C : Caqti_lwt.CONNECTION) =
  let rec go acc = function
    | [] -> Lwt.return (Ok (List.rev acc))
    | (t : Copy.table) :: rest ->
        let*? n = C.find ((T.unit ->! T.int) (Copy.count t)) () in
        go ((t.name, n) :: acc) rest
  in
  go [] Copy.tables

let row_counts t =
  use t (fun c ->
      let*? () = latest c in
      count_rows c)

(* After rows with their own numbers, PostgreSQL's next number is past
   them. *)
let move_sequence (module C : Caqti_lwt.CONNECTION) (t : Copy.table) =
  match t.identity with
  | None -> Lwt.return (Ok ())
  | Some column ->
      let+? _ =
        C.find
          ((T.unit ->! T.int64)
             (Printf.sprintf
                "SELECT setval(pg_get_serial_sequence('%s', '%s'), \
                 COALESCE(max(%s), 0) + 1, false) FROM %s"
                t.name column column t.name))
          ()
      in
      ()

(* Looks at the database to copy to without migrating it: a wrong URL must
   not upgrade another keystile's database, or add tables to someone else's.
   Empty, or a keystile database of this version, may be copied to (whether
   its tables are empty is checked when copying). *)
let check_copy_target uri =
  let*? t = open_url_read_only uri in
  Lwt.finalize
    (fun () ->
      use t (fun (module C : Caqti_lwt.CONNECTION) ->
          let*? has_version =
            C.find
              ((T.unit ->! T.bool)
                 "SELECT to_regclass('schema_version') IS NOT NULL")
              ()
          in
          let*? version =
            if has_version then
              C.find_opt
                ((T.unit ->? T.int) "SELECT version FROM schema_version")
                ()
            else Lwt.return (Ok None)
          in
          let*? others =
            C.find
              ((T.unit ->! T.int)
                 "SELECT count(*) FROM information_schema.tables WHERE \
                  table_schema = current_schema() AND table_name <> \
                  'schema_version'")
              ()
          in
          match version with
          | Some v when v = Schema.version -> Lwt.return (Ok ())
          | Some v when v > 0 ->
              fail
                (Invalid
                   (Printf.sprintf
                      "the database to copy to has schema version %d, and this \
                       keystile is %d; copy into an empty database"
                      v Schema.version))
          | _ when others > 0 ->
              fail
                (Invalid
                   "the database to copy to has tables, and is not a keystile \
                    database; copy into an empty database")
          | _ -> Lwt.return (Ok ())))
    (fun () -> close t)

let copy_into ~from ~into =
  let copy (module S : Caqti_lwt.CONNECTION) (module D : Caqti_lwt.CONNECTION)
      counts =
    transaction
      (module D)
      (fun () ->
        let*? existing = count_rows (module D) in
        if List.exists (fun (_, n) -> n > 0) existing then
          fail (Conflict "the database to copy to is not empty")
        else
          let*? () =
            each Copy.tables (fun t ->
                let row = Copy.row ~escape:log_text t in
                let insert = (row ->. T.unit) (Copy.insert t) in
                S.iter_s ((T.unit ->* row) (Copy.select t)) (D.exec insert) ())
          in
          let*? () =
            if is_postgres (module D) then
              each Copy.tables (move_sequence (module D))
            else Lwt.return (Ok ())
          in
          let*? copied = count_rows (module D) in
          if copied <> counts then
            fail (Db "the copied tables do not have the rows of the source")
          else Lwt.return (Ok counts))
  in
  catch_lost into @@ fun () ->
  Lwt.map
    (Result.map_error (fun e -> redact_error into.redact (to_error e)))
    (Caqti_lwt_unix.Pool.use
       (fun (module S : Caqti_lwt.CONNECTION) ->
         let*? () = latest (module S) in
         (* One read transaction: the rows of all tables are of one moment. *)
         let*? () = S.exec ((T.unit ->. T.unit) "BEGIN") () in
         Lwt.bind
           (let*? counts = count_rows (module S) in
            Caqti_lwt_unix.Pool.use
              (fun d -> copy (module S) d counts)
              into.pool)
           (fun r ->
             Lwt.map (fun _ -> r) (S.exec ((T.unit ->. T.unit) "ROLLBACK") ())))
       from.pool)

(* Connecting OAuth credentials: flows that wait for the provider *)

let put_oauth_connect_flow pool ~user_id ~key_hash ~ciphertext ~expires_at ~now
    ~max_flows_per_user ~max_flows =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      transaction
        (module C)
        (fun () ->
          let*? () =
            C.exec
              ((time ->. T.unit)
                 "DELETE FROM oauth_connect_flows WHERE expires_at <= ?")
              now
          in
          (* A user who has too many waiting loses the oldest of them. *)
          let*? () =
            C.exec
              ((T.t3 T.string T.string T.int ->. T.unit)
                 {|DELETE FROM oauth_connect_flows
                   WHERE user_id = ? AND key_hash NOT IN (
                     SELECT key_hash FROM oauth_connect_flows WHERE user_id = ?
                     ORDER BY expires_at DESC, key_hash LIMIT ?)|})
              (user_id, user_id, max_flows_per_user - 1)
          in
          (* When the table is full, the oldest flow makes room. *)
          let*? () =
            C.exec
              ((T.int ->. T.unit)
                 {|DELETE FROM oauth_connect_flows WHERE key_hash NOT IN (
                     SELECT key_hash FROM oauth_connect_flows
                     ORDER BY expires_at DESC, key_hash LIMIT ?)|})
              (max_flows - 1)
          in
          C.exec
            ((T.t4 T.string T.string T.octets time ->. T.unit)
               "INSERT INTO oauth_connect_flows (key_hash, user_id, \
                ciphertext, expires_at) VALUES (?, ?, ?, ?)")
            (key_hash, user_id, ciphertext, expires_at)))

let take_oauth_connect_flow pool ~key_hash ~now =
  use pool (fun (module C : Caqti_lwt.CONNECTION) ->
      C.find_opt
        ((T.string ->? T.t2 T.octets time)
           "DELETE FROM oauth_connect_flows WHERE key_hash = ? RETURNING \
            ciphertext, expires_at")
        key_hash)
  |> Lwt_result.map (function
    | Some (c, expires_at) when Ptime.is_later expires_at ~than:now -> Some c
    | _ -> None)
