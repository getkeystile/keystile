(* The tables that keystile migrate-db copies, in an order that their foreign
   keys allow, with the kind of each column. A migration that adds a table or
   a column adds it here too; a test compares this list with the schema. *)

type kind =
  | Text
  | Text_opt
  | Int
  | Int_opt
  | Bool  (** INTEGER 0 or 1 in SQLite, BOOLEAN in PostgreSQL. *)
  | Bytes  (** BLOB in SQLite, BYTEA in PostgreSQL. *)
  | Bytes_opt

type table = {
  name : string;
  columns : (string * kind) list;
  identity : string option;
      (** A column that PostgreSQL numbers, whose sequence is moved past the
          copied rows. *)
  escaped : string list;
      (** Text that came from an agent's request, copied as [Store.log_text]
          writes it: an older SQLite row may hold bytes that PostgreSQL refuses.
      *)
}

let table ?identity ?(escaped = []) name columns =
  { name; columns; identity; escaped }

let tables =
  [
    table "master_key"
      [
        ("id", Int);
        ("kdf", Text);
        ("kdf_params", Text);
        ("salt", Bytes);
        ("wrapped_dek", Bytes);
        ("created_at", Text);
      ];
    table "ca"
      [
        ("id", Int);
        ("cert_pem", Text);
        ("key_ciphertext", Bytes);
        ("created_at", Text);
      ];
    table "settings" [ ("key", Text); ("value", Text) ];
    table "users"
      [
        ("id", Text);
        ("email", Text);
        ("password_hash", Text);
        ("role", Text);
        ("created_at", Text);
        ("instance_role", Text);
      ];
    table "ui_sessions"
      [
        ("id", Text);
        ("user_id", Text);
        ("token_hash", Text);
        ("created_at", Text);
        ("last_seen_at", Text);
        ("expires_at", Text);
      ];
    table "api_tokens"
      [
        ("id", Text);
        ("user_id", Text);
        ("name", Text);
        ("token_hash", Text);
        ("created_at", Text);
        ("last_used_at", Text_opt);
        ("expires_at", Text_opt);
      ];
    table "user_identities"
      [
        ("id", Text);
        ("user_id", Text);
        ("issuer", Text);
        ("subject", Text);
        ("email", Text_opt);
        ("created_at", Text);
        ("last_login_at", Text_opt);
      ];
    table "identity_link_urls"
      [
        ("id", Text);
        ("user_id", Text);
        ("token_hash", Text);
        ("created_by", Text_opt);
        ("created_at", Text);
        ("expires_at", Text);
      ];
    table "oidc_flows"
      [ ("key_hash", Text); ("ciphertext", Bytes); ("expires_at", Text) ];
    table "vaults"
      [
        ("id", Text);
        ("name", Text);
        ("unmatched_host_policy", Text);
        ("created_at", Text);
        ("updated_at", Text);
        ("proposals_enabled", Bool);
      ];
    table "vault_members"
      [
        ("vault_id", Text);
        ("user_id", Text);
        ("role", Text);
        ("created_by", Text_opt);
        ("created_at", Text);
      ];
    table "credentials"
      [
        ("id", Text);
        ("vault_id", Text);
        ("key", Text);
        ("ciphertext", Bytes);
        ("created_at", Text);
        ("updated_at", Text);
        ("kind", Text);
        ("oauth_generation", Int);
      ];
    table "oauth_credentials"
      [
        ("credential_id", Text);
        ("token_url", Text);
        ("client_id", Text);
        ("token_auth", Text);
        ("client_secret", Bytes_opt);
        ("scopes", Text_opt);
        ("refresh_token", Bytes);
        ("expires_at", Text_opt);
        ("generation", Int);
        ("lease_until", Text_opt);
        ("stopped", Bool);
        ("last_refreshed_at", Text_opt);
        ("last_error", Text_opt);
        ("last_error_at", Text_opt);
        ("created_at", Text);
        ("updated_at", Text);
        ("authorize_url", Text_opt);
      ];
    table "oauth_connect_flows"
      [
        ("key_hash", Text);
        ("user_id", Text);
        ("ciphertext", Bytes);
        ("expires_at", Text);
      ];
    table "services"
      [
        ("id", Text);
        ("vault_id", Text);
        ("name", Text);
        ("host", Text);
        ("port", Int_opt);
        ("path_prefix", Text_opt);
        ("auth", Text);
        ("substitutions", Text);
        ("enabled", Bool);
        ("created_at", Text);
        ("updated_at", Text);
        ("substitution_headers", Text);
        ("substitution_query_params", Text);
      ];
    table "service_credentials"
      [ ("service_id", Text); ("vault_id", Text); ("key", Text) ];
    table "agents"
      [
        ("id", Text);
        ("name", Text);
        ("description", Text);
        ("created_at", Text);
        ("updated_at", Text);
      ];
    table "agent_vaults"
      [ ("agent_id", Text); ("vault_id", Text); ("created_at", Text) ];
    table "run_tokens"
      [
        ("id", Text);
        ("name", Text);
        ("agent_id", Text);
        ("vault_id", Text);
        ("token_hash", Text);
        ("created_by", Text_opt);
        ("created_at", Text);
        ("last_used_at", Text_opt);
        ("expires_at", Text_opt);
      ];
    table "agent_tokens"
      [
        ("id", Text);
        ("agent_id", Text);
        ("name", Text);
        ("token_hash", Text);
        ("created_by", Text_opt);
        ("created_at", Text);
        ("last_used_at", Text_opt);
        ("expires_at", Text_opt);
      ];
    table "sessions"
      [
        ("id", Text);
        ("agent_id", Text);
        ("vault_id", Text);
        ("token_hash", Text);
        ("created_by", Text_opt);
        ("created_at", Text);
        ("expires_at", Text);
        ("revoked_at", Text_opt);
        ("run_token_id", Text_opt);
        ("label", Text_opt);
      ];
    table "proposals"
      [
        ("id", Text);
        ("vault_id", Text);
        ("agent_id", Text_opt);
        ("agent_name", Text);
        ("session_id", Text_opt);
        ("session_label", Text_opt);
        ("status", Text);
        ("services", Text);
        ("credentials", Text);
        ("message", Text_opt);
        ("created_at", Text);
        ("expires_at", Text);
        ("decided_by", Text_opt);
        ("decided_at", Text_opt);
        ("reason", Text_opt);
      ];
    table "request_logs" ~identity:"id"
      ~escaped:
        [ "method"; "host"; "path"; "error"; "session_label"; "service_name" ]
      [
        ("id", Int);
        ("time", Text);
        ("vault_id", Text);
        ("agent_name", Text);
        ("session_id", Text_opt);
        ("method", Text);
        ("scheme", Text);
        ("host", Text);
        ("port", Int);
        ("path", Text);
        ("service_name", Text_opt);
        ("decision", Text);
        ("credential_keys", Text);
        ("status", Int);
        ("upstream_status", Int_opt);
        ("error", Text_opt);
        ("duration_ms", Int);
        ("request_bytes", Int);
        ("response_bytes", Int);
        ("session_label", Text_opt);
        ("agent_token_id", Text_opt);
        ("agent_token_name", Text_opt);
      ];
    table "audit_events" ~identity:"id"
      [
        ("id", Int);
        ("time", Text);
        ("actor_kind", Text);
        ("actor_id", Text_opt);
        ("actor_label", Text);
        ("auth_kind", Text);
        ("auth_id", Text_opt);
        ("vault_id", Text_opt);
        ("vault_name", Text_opt);
        ("action", Text);
        ("target_kind", Text);
        ("target_id", Text_opt);
        ("target_name", Text_opt);
        ("proposal_id", Text_opt);
        ("changes", Text);
      ];
  ]

(* A row, as values of the kinds above. *)
type value =
  | Text_v of string option
  | Int_v of int64 option
  | Bool_v of bool
  | Bytes_v of string option

module T = Caqti_type

let wrong = Error "a value of another kind"

let column_type kind : value T.t =
  let c ~encode ~decode t = T.custom ~encode ~decode t in
  match kind with
  | Text ->
      c T.string
        ~encode:(function Text_v (Some s) -> Ok s | _ -> wrong)
        ~decode:(fun s -> Ok (Text_v (Some s)))
  | Text_opt ->
      c (T.option T.string)
        ~encode:(function Text_v s -> Ok s | _ -> wrong)
        ~decode:(fun s -> Ok (Text_v s))
  | Int ->
      c T.int64
        ~encode:(function Int_v (Some i) -> Ok i | _ -> wrong)
        ~decode:(fun i -> Ok (Int_v (Some i)))
  | Int_opt ->
      c (T.option T.int64)
        ~encode:(function Int_v i -> Ok i | _ -> wrong)
        ~decode:(fun i -> Ok (Int_v i))
  | Bool ->
      c T.bool
        ~encode:(function Bool_v b -> Ok b | _ -> wrong)
        ~decode:(fun b -> Ok (Bool_v b))
  | Bytes ->
      c T.octets
        ~encode:(function Bytes_v (Some s) -> Ok s | _ -> wrong)
        ~decode:(fun s -> Ok (Bytes_v (Some s)))
  | Bytes_opt ->
      c (T.option T.octets)
        ~encode:(function Bytes_v s -> Ok s | _ -> wrong)
        ~decode:(fun s -> Ok (Bytes_v s))

(* The type of a whole row: one column, then the rest. *)
let rec row_type = function
  | [] -> T.custom ~encode:(fun _ -> Ok ()) ~decode:(fun () -> Ok []) T.unit
  | kind :: rest ->
      T.custom
        ~encode:(function v :: vs -> Ok (v, vs) | [] -> Error "a short row")
        ~decode:(fun (v, vs) -> Ok (v :: vs))
        (T.t2 (column_type kind) (row_type rest))

(* [escape] is applied to the [escaped] columns of the rows read. *)
let row ?(escape = Fun.id) t =
  let r = row_type (List.map snd t.columns) in
  if t.escaped = [] then r
  else
    let clean (name, _) v =
      match v with
      | Text_v s when List.mem name t.escaped -> Text_v (Option.map escape s)
      | v -> v
    in
    T.custom ~encode:Result.ok
      ~decode:(fun vs -> Ok (List.map2 clean t.columns vs))
      r

let names t = String.concat ", " (List.map fst t.columns)
let select t = Printf.sprintf "SELECT %s FROM %s" (names t) t.name

let insert t =
  Printf.sprintf "INSERT INTO %s (%s) VALUES (%s)" t.name (names t)
    (String.concat ", " (List.map (fun _ -> "?") t.columns))

let count t = Printf.sprintf "SELECT count(*) FROM %s" t.name
