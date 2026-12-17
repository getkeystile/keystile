(* Migrations: each is a list of statements, applied in one transaction. The
   index in the list is the schema version it leads to, starting at 1. Never
   change a migration that has been released; add a new one.

   There is a list for SQLite and one for PostgreSQL, with the same versions:
   a new migration is added to both. PostgreSQL came at version 6: its
   versions 1 to 5 are empty, and its version 6 creates the tables as SQLite
   has them at version 6. *)

let sqlite =
  [
    [
      {|CREATE TABLE master_key (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          kdf TEXT NOT NULL,
          kdf_params TEXT NOT NULL,
          salt BLOB NOT NULL,
          wrapped_dek BLOB NOT NULL,
          created_at TEXT NOT NULL)|};
      {|CREATE TABLE ca (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          cert_pem TEXT NOT NULL,
          key_ciphertext BLOB NOT NULL,
          created_at TEXT NOT NULL)|};
      {|CREATE TABLE users (
          id TEXT PRIMARY KEY,
          email TEXT NOT NULL UNIQUE COLLATE NOCASE,
          password_hash TEXT NOT NULL,
          role TEXT NOT NULL CHECK (role IN ('owner')),
          created_at TEXT NOT NULL)|};
      {|CREATE TABLE ui_sessions (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
          token_hash TEXT NOT NULL UNIQUE,
          created_at TEXT NOT NULL,
          last_seen_at TEXT NOT NULL,
          expires_at TEXT NOT NULL)|};
      {|CREATE TABLE api_tokens (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          token_hash TEXT NOT NULL UNIQUE,
          created_at TEXT NOT NULL,
          last_used_at TEXT,
          expires_at TEXT)|};
      {|CREATE TABLE vaults (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          unmatched_host_policy TEXT NOT NULL DEFAULT 'deny'
            CHECK (unmatched_host_policy IN ('deny', 'passthrough')),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL)|};
      {|CREATE TABLE credentials (
          id TEXT PRIMARY KEY,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          key TEXT NOT NULL,
          ciphertext BLOB NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          UNIQUE (vault_id, key))|};
      {|CREATE TABLE services (
          id TEXT PRIMARY KEY,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          host TEXT NOT NULL,
          port INTEGER,
          path_prefix TEXT,
          auth TEXT NOT NULL,
          substitutions TEXT NOT NULL,
          enabled INTEGER NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          UNIQUE (vault_id, name))|};
      (* Two services of a vault with the same rule cannot both exist
         (UniqueMatch in spec/Keystile.tla). *)
      {|CREATE UNIQUE INDEX services_rule
          ON services (vault_id, host, IFNULL(port, 0), IFNULL(path_prefix, ''))|};
      (* The credentials that each service uses. A credential in use cannot
         be deleted (CredentialsResolve in spec/Keystile.tla). *)
      {|CREATE TABLE service_credentials (
          service_id TEXT NOT NULL REFERENCES services (id) ON DELETE CASCADE,
          vault_id TEXT NOT NULL,
          key TEXT NOT NULL,
          PRIMARY KEY (service_id, key),
          FOREIGN KEY (vault_id, key) REFERENCES credentials (vault_id, key)
            ON DELETE RESTRICT)|};
      {|CREATE TABLE agents (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          description TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL)|};
      {|CREATE TABLE agent_vaults (
          agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          created_at TEXT NOT NULL,
          PRIMARY KEY (agent_id, vault_id))|};
      {|CREATE TABLE sessions (
          id TEXT PRIMARY KEY,
          agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          token_hash TEXT NOT NULL UNIQUE,
          created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          expires_at TEXT NOT NULL,
          revoked_at TEXT)|};
      {|CREATE TABLE request_logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          time TEXT NOT NULL,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          agent_name TEXT NOT NULL,
          session_id TEXT,
          method TEXT NOT NULL,
          scheme TEXT NOT NULL,
          host TEXT NOT NULL,
          port INTEGER NOT NULL,
          path TEXT NOT NULL,
          service_name TEXT,
          decision TEXT NOT NULL
            CHECK (decision IN ('injected', 'passthrough', 'denied', 'error')),
          credential_keys TEXT NOT NULL,
          status INTEGER NOT NULL,
          upstream_status INTEGER,
          error TEXT,
          duration_ms INTEGER NOT NULL,
          request_bytes INTEGER NOT NULL,
          response_bytes INTEGER NOT NULL)|};
      {|CREATE INDEX request_logs_vault ON request_logs (vault_id, id)|};
      {|CREATE TABLE settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL)|};
    ];
    (* 2: substitutions are replaced only in the headers and the query
       parameters that the service names, never in the path. A service that
       replaced in headers keeps Authorization, the header that credentials
       usually go in; other headers and query parameters have to be named
       again by the owner. A substitution that was only for the path is kept
       for headers, the new default place, so that its credential stays
       referenced. *)
    [
      {|ALTER TABLE services
          ADD COLUMN substitution_headers TEXT NOT NULL DEFAULT '[]'|};
      {|ALTER TABLE services
          ADD COLUMN substitution_query_params TEXT NOT NULL DEFAULT '[]'|};
      {|UPDATE services SET substitution_headers = '["Authorization"]'
          WHERE EXISTS (
            SELECT 1 FROM json_each(services.substitutions) AS s,
              json_each(s.value, '$.in') AS place
            WHERE place.value = 'header')|};
      {|UPDATE services SET substitutions = (
          SELECT json_group_array(json_set(s.value, '$.in', json((
            SELECT CASE WHEN count(*) = 0 THEN '["header"]'
              ELSE json_group_array(place.value) END
            FROM json_each(s.value, '$.in') AS place
            WHERE place.value <> 'path'))))
          FROM json_each(services.substitutions) AS s)
          WHERE EXISTS (
            SELECT 1 FROM json_each(services.substitutions) AS s,
              json_each(s.value, '$.in') AS place
            WHERE place.value = 'path')|};
    ];
    (* 3: run tokens: they can only create and revoke the sessions of one agent
       on one vault, for keystile run. The sessions remember the run token
       that made them, so that it revokes only its own. *)
    [
      {|CREATE TABLE run_tokens (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          token_hash TEXT NOT NULL UNIQUE,
          created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          last_used_at TEXT,
          expires_at TEXT)|};
      {|ALTER TABLE sessions ADD COLUMN run_token_id TEXT
          REFERENCES run_tokens (id) ON DELETE SET NULL|};
    ];
    (* 4: removing an access now deletes the pair's run tokens and revokes its
       sessions. Do the same for the accesses removed before, so that giving
       one back does not bring them back. The time has the width of
       [Store.time]: UTC with 6 digits of fractions. *)
    [
      {|UPDATE sessions
          SET revoked_at = strftime('%Y-%m-%dT%H:%M:%S', 'now')
            || substr(strftime('%f', 'now'), 3) || '000Z'
          WHERE revoked_at IS NULL
            AND NOT EXISTS (
              SELECT 1 FROM agent_vaults g
              WHERE g.agent_id = sessions.agent_id
                AND g.vault_id = sessions.vault_id)|};
      {|DELETE FROM run_tokens
          WHERE NOT EXISTS (
            SELECT 1 FROM agent_vaults g
            WHERE g.agent_id = run_tokens.agent_id
              AND g.vault_id = run_tokens.vault_id)|};
    ];
    (* 5: identities at an OpenID Connect provider, linked to users. The
       issuer is stored, so that more providers can be added later. *)
    [
      {|CREATE TABLE user_identities (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
          issuer TEXT NOT NULL,
          subject TEXT NOT NULL,
          email TEXT,
          created_at TEXT NOT NULL,
          last_login_at TEXT,
          UNIQUE (issuer, subject))|};
    ];
    (* 6: one-time URLs that link the identity of whoever opens them to a
       user. *)
    [
      {|CREATE TABLE identity_link_urls (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
          token_hash TEXT NOT NULL UNIQUE,
          created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          expires_at TEXT NOT NULL)|};
    ];
    (* 7: a label on a session, such as a job's ID, copied into the request
       log. *)
    [
      {|ALTER TABLE sessions ADD COLUMN label TEXT|};
      {|ALTER TABLE request_logs ADD COLUMN session_label TEXT|};
    ];
    (* 8: OpenID Connect logins that wait for the provider, so that any
       server can finish them. The state, nonce and PKCE verifier are sealed
       with the data key; the key in the browser's cookie is stored hashed. *)
    [
      {|CREATE TABLE oidc_flows (
          key_hash TEXT PRIMARY KEY,
          ciphertext BLOB NOT NULL,
          expires_at TEXT NOT NULL)|};
      {|CREATE INDEX oidc_flows_expires ON oidc_flows (expires_at)|};
    ];
    (* 9: roles. A user's role on the instance is a new column: [role] has a
       CHECK that allows only 'owner', and widening it would mean rebuilding
       users, whose deletion cascades to the tables that refer to it. [role]
       stays 'owner'. Nobody is a member of a vault yet: the owners so far
       join the vaults they need, as every owner does. *)
    [
      {|ALTER TABLE users ADD COLUMN instance_role TEXT NOT NULL DEFAULT 'owner'
          CHECK (instance_role IN ('owner', 'member', 'no-access'))|};
      {|CREATE TABLE vault_members (
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
          role TEXT NOT NULL CHECK (role IN ('admin', 'member', 'proxy')),
          created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          PRIMARY KEY (vault_id, user_id))|};
      {|CREATE INDEX vault_members_user ON vault_members (user_id)|};
    ];
    (* 10: the record of administrative changes. No foreign keys: a record
       stays when what it names is deleted. [changes] is JSON, made from a
       list of fields for each kind of target, never with a value. *)
    [
      {|CREATE TABLE audit_events (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          time TEXT NOT NULL,
          actor_kind TEXT NOT NULL
            CHECK (actor_kind IN ('user', 'agent', 'system')),
          actor_id TEXT,
          actor_label TEXT NOT NULL,
          auth_kind TEXT NOT NULL,
          auth_id TEXT,
          vault_id TEXT,
          vault_name TEXT,
          action TEXT NOT NULL,
          target_kind TEXT NOT NULL,
          target_id TEXT,
          target_name TEXT,
          proposal_id TEXT,
          changes TEXT NOT NULL)|};
      {|CREATE INDEX audit_events_time ON audit_events (time)|};
      {|CREATE INDEX audit_events_vault ON audit_events (vault_id, time)|};
    ];
    (* 11: OAuth credentials. The access token is the credential's value; the
       rest that refreshes it is in oauth_credentials. The proxy refreshes
       under a lease (lease_until), and each outcome raises generation, so
       that a write that comes after another one, or after the owner pasted
       new tokens, finds no row to change. credentials.oauth_generation
       keeps the generation while a credential is static, so that it goes on
       rising when the credential becomes OAuth again. *)
    [
      {|ALTER TABLE credentials ADD COLUMN kind TEXT NOT NULL DEFAULT 'static'
          CHECK (kind IN ('static', 'oauth'))|};
      {|ALTER TABLE credentials
          ADD COLUMN oauth_generation INTEGER NOT NULL DEFAULT 0|};
      {|CREATE TABLE oauth_credentials (
          credential_id TEXT PRIMARY KEY
            REFERENCES credentials (id) ON DELETE CASCADE,
          token_url TEXT NOT NULL,
          client_id TEXT NOT NULL,
          token_auth TEXT NOT NULL CHECK (token_auth IN ('none', 'basic', 'post')),
          client_secret BLOB,
          scopes TEXT,
          refresh_token BLOB NOT NULL,
          expires_at TEXT,
          generation INTEGER NOT NULL DEFAULT 0,
          lease_until TEXT,
          stopped INTEGER NOT NULL DEFAULT 0,
          last_refreshed_at TEXT,
          last_error TEXT,
          last_error_at TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL)|};
    ];
    (* 12: connecting an OAuth credential. The owner's browser goes to the
       provider and back; meanwhile the flow waits here, sealed with the data
       key, under the hash of the key in the browser's cookie. The
       authorization URL is kept, so that the credential can be connected
       again. The user who started it is kept, so that one user's flows do
       not push out another's. *)
    [
      {|CREATE TABLE oauth_connect_flows (
          key_hash TEXT PRIMARY KEY,
          user_id TEXT NOT NULL,
          ciphertext BLOB NOT NULL,
          expires_at TEXT NOT NULL)|};
      {|CREATE INDEX oauth_connect_flows_expires
          ON oauth_connect_flows (expires_at)|};
      {|CREATE INDEX oauth_connect_flows_user
          ON oauth_connect_flows (user_id, expires_at)|};
      {|ALTER TABLE oauth_credentials ADD COLUMN authorize_url TEXT|};
    ];
    (* 13: proposals. An agent asks for services and for credentials that a
       person enters; nothing is applied until a person approves it in the
       Web UI. A proposal holds no value: services are their JSON, and
       credentials are slots with a key and the agent's notes. Vaults take
       proposals unless turned off. *)
    [
      {|ALTER TABLE vaults ADD COLUMN proposals_enabled INTEGER NOT NULL DEFAULT 1|};
      {|CREATE TABLE proposals (
          id TEXT PRIMARY KEY,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          agent_id TEXT REFERENCES agents (id) ON DELETE SET NULL,
          agent_name TEXT NOT NULL,
          session_id TEXT,
          session_label TEXT,
          status TEXT NOT NULL
            CHECK (status IN ('pending', 'approved', 'rejected', 'expired')),
          services TEXT NOT NULL,
          credentials TEXT NOT NULL,
          message TEXT,
          created_at TEXT NOT NULL,
          expires_at TEXT NOT NULL,
          decided_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          decided_at TEXT,
          reason TEXT)|};
      {|CREATE INDEX proposals_vault ON proposals (vault_id, created_at)|};
      {|CREATE INDEX proposals_pending ON proposals (status, expires_at)|};
    ];
    (* 14: agent tokens. An agent's token for the proxy on every vault the
       agent has access to: the proxy URL names the vault, and the access is
       checked on every request. Only an owner makes one; it stops when the
       owner who made it is deleted or is no longer an owner. Stored as the
       SHA-256 hash, as sessions and run tokens are, and deleted when revoked. The request log names the
       agent token that a row came with. *)
    [
      {|CREATE TABLE agent_tokens (
          id TEXT PRIMARY KEY,
          agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          token_hash TEXT NOT NULL UNIQUE,
          created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          created_at TEXT NOT NULL,
          last_used_at TEXT,
          expires_at TEXT)|};
      {|CREATE INDEX agent_tokens_agent ON agent_tokens (agent_id)|};
      {|ALTER TABLE request_logs ADD COLUMN agent_token_id TEXT|};
      {|ALTER TABLE request_logs ADD COLUMN agent_token_name TEXT|};
    ];
  ]

(* The tables of SQLite's version 6, for PostgreSQL. Text that is compared as
   time (RFC 3339 of a fixed width) or that is ordered is COLLATE "C", so that
   it compares byte by byte, as in SQLite. *)
let postgres_6 =
  [
    {|CREATE TABLE master_key (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        kdf TEXT NOT NULL,
        kdf_params TEXT NOT NULL,
        salt BYTEA NOT NULL,
        wrapped_dek BYTEA NOT NULL,
        created_at TEXT COLLATE "C" NOT NULL)|};
    {|CREATE TABLE ca (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        cert_pem TEXT NOT NULL,
        key_ciphertext BYTEA NOT NULL,
        created_at TEXT COLLATE "C" NOT NULL)|};
    {|CREATE TABLE users (
        id TEXT PRIMARY KEY,
        email TEXT COLLATE "C" NOT NULL,
        password_hash TEXT NOT NULL,
        role TEXT NOT NULL CHECK (role IN ('owner')),
        created_at TEXT COLLATE "C" NOT NULL)|};
    (* SQLite's email is UNIQUE COLLATE NOCASE, which folds ASCII only; so
       does lower() with the C collation. *)
    {|CREATE UNIQUE INDEX users_email ON users (lower(email))|};
    {|CREATE TABLE ui_sessions (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
        token_hash TEXT NOT NULL UNIQUE,
        created_at TEXT COLLATE "C" NOT NULL,
        last_seen_at TEXT COLLATE "C" NOT NULL,
        expires_at TEXT COLLATE "C" NOT NULL)|};
    {|CREATE TABLE api_tokens (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
        name TEXT COLLATE "C" NOT NULL,
        token_hash TEXT NOT NULL UNIQUE,
        created_at TEXT COLLATE "C" NOT NULL,
        last_used_at TEXT COLLATE "C",
        expires_at TEXT COLLATE "C")|};
    {|CREATE TABLE vaults (
        id TEXT PRIMARY KEY,
        name TEXT COLLATE "C" NOT NULL UNIQUE,
        unmatched_host_policy TEXT NOT NULL DEFAULT 'deny'
          CHECK (unmatched_host_policy IN ('deny', 'passthrough')),
        created_at TEXT COLLATE "C" NOT NULL,
        updated_at TEXT COLLATE "C" NOT NULL)|};
    {|CREATE TABLE credentials (
        id TEXT PRIMARY KEY,
        vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
        key TEXT COLLATE "C" NOT NULL,
        ciphertext BYTEA NOT NULL,
        created_at TEXT COLLATE "C" NOT NULL,
        updated_at TEXT COLLATE "C" NOT NULL,
        UNIQUE (vault_id, key))|};
    {|CREATE TABLE services (
        id TEXT PRIMARY KEY,
        vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
        name TEXT COLLATE "C" NOT NULL,
        host TEXT COLLATE "C" NOT NULL,
        port INTEGER,
        path_prefix TEXT COLLATE "C",
        auth TEXT NOT NULL,
        substitutions TEXT NOT NULL,
        enabled BOOLEAN NOT NULL,
        created_at TEXT COLLATE "C" NOT NULL,
        updated_at TEXT COLLATE "C" NOT NULL,
        substitution_headers TEXT NOT NULL DEFAULT '[]',
        substitution_query_params TEXT NOT NULL DEFAULT '[]',
        UNIQUE (vault_id, name))|};
    (* UniqueMatch in spec/Keystile.tla. *)
    {|CREATE UNIQUE INDEX services_rule
        ON services (vault_id, host, COALESCE(port, 0), COALESCE(path_prefix, ''))|};
    (* CredentialsResolve in spec/Keystile.tla. *)
    {|CREATE TABLE service_credentials (
        service_id TEXT NOT NULL REFERENCES services (id) ON DELETE CASCADE,
        vault_id TEXT NOT NULL,
        key TEXT COLLATE "C" NOT NULL,
        PRIMARY KEY (service_id, key),
        FOREIGN KEY (vault_id, key) REFERENCES credentials (vault_id, key)
          ON DELETE RESTRICT)|};
    {|CREATE TABLE agents (
        id TEXT PRIMARY KEY,
        name TEXT COLLATE "C" NOT NULL UNIQUE,
        description TEXT NOT NULL DEFAULT '',
        created_at TEXT COLLATE "C" NOT NULL,
        updated_at TEXT COLLATE "C" NOT NULL)|};
    {|CREATE TABLE agent_vaults (
        agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
        vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
        created_at TEXT COLLATE "C" NOT NULL,
        PRIMARY KEY (agent_id, vault_id))|};
    {|CREATE TABLE run_tokens (
        id TEXT PRIMARY KEY,
        name TEXT COLLATE "C" NOT NULL,
        agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
        vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
        token_hash TEXT NOT NULL UNIQUE,
        created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
        created_at TEXT COLLATE "C" NOT NULL,
        last_used_at TEXT COLLATE "C",
        expires_at TEXT COLLATE "C")|};
    {|CREATE TABLE sessions (
        id TEXT PRIMARY KEY,
        agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
        vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
        token_hash TEXT NOT NULL UNIQUE,
        created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
        created_at TEXT COLLATE "C" NOT NULL,
        expires_at TEXT COLLATE "C" NOT NULL,
        revoked_at TEXT COLLATE "C",
        run_token_id TEXT REFERENCES run_tokens (id) ON DELETE SET NULL)|};
    {|CREATE TABLE request_logs (
        id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
        time TEXT COLLATE "C" NOT NULL,
        vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
        agent_name TEXT COLLATE "C" NOT NULL,
        session_id TEXT,
        method TEXT NOT NULL,
        scheme TEXT NOT NULL,
        host TEXT NOT NULL,
        port INTEGER NOT NULL,
        path TEXT NOT NULL,
        service_name TEXT COLLATE "C",
        decision TEXT NOT NULL
          CHECK (decision IN ('injected', 'passthrough', 'denied', 'error')),
        credential_keys TEXT NOT NULL,
        status INTEGER NOT NULL,
        upstream_status INTEGER,
        error TEXT,
        duration_ms INTEGER NOT NULL,
        request_bytes BIGINT NOT NULL,
        response_bytes BIGINT NOT NULL)|};
    {|CREATE INDEX request_logs_vault ON request_logs (vault_id, id)|};
    {|CREATE TABLE settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL)|};
    {|CREATE TABLE user_identities (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
        issuer TEXT COLLATE "C" NOT NULL,
        subject TEXT COLLATE "C" NOT NULL,
        email TEXT,
        created_at TEXT COLLATE "C" NOT NULL,
        last_login_at TEXT COLLATE "C",
        UNIQUE (issuer, subject))|};
    {|CREATE TABLE identity_link_urls (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
        token_hash TEXT NOT NULL UNIQUE,
        created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
        created_at TEXT COLLATE "C" NOT NULL,
        expires_at TEXT COLLATE "C" NOT NULL)|};
  ]

let postgres =
  [
    [];
    [];
    [];
    [];
    [];
    postgres_6;
    (* 7, as in SQLite. *)
    [
      {|ALTER TABLE sessions ADD COLUMN label TEXT|};
      {|ALTER TABLE request_logs ADD COLUMN session_label TEXT|};
    ];
    (* 8, as in SQLite. *)
    [
      {|CREATE TABLE oidc_flows (
          key_hash TEXT PRIMARY KEY,
          ciphertext BYTEA NOT NULL,
          expires_at TEXT COLLATE "C" NOT NULL)|};
      {|CREATE INDEX oidc_flows_expires ON oidc_flows (expires_at)|};
    ];
    (* 9, as in SQLite. *)
    [
      {|ALTER TABLE users ADD COLUMN instance_role TEXT NOT NULL DEFAULT 'owner'
          CHECK (instance_role IN ('owner', 'member', 'no-access'))|};
      {|CREATE TABLE vault_members (
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          user_id TEXT NOT NULL REFERENCES users (id) ON DELETE CASCADE,
          role TEXT NOT NULL CHECK (role IN ('admin', 'member', 'proxy')),
          created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          created_at TEXT COLLATE "C" NOT NULL,
          PRIMARY KEY (vault_id, user_id))|};
      {|CREATE INDEX vault_members_user ON vault_members (user_id)|};
    ];
    (* 10, as in SQLite. *)
    [
      {|CREATE TABLE audit_events (
          id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
          time TEXT COLLATE "C" NOT NULL,
          actor_kind TEXT NOT NULL
            CHECK (actor_kind IN ('user', 'agent', 'system')),
          actor_id TEXT COLLATE "C",
          actor_label TEXT COLLATE "C" NOT NULL,
          auth_kind TEXT NOT NULL,
          auth_id TEXT,
          vault_id TEXT,
          vault_name TEXT COLLATE "C",
          action TEXT COLLATE "C" NOT NULL,
          target_kind TEXT NOT NULL,
          target_id TEXT COLLATE "C",
          target_name TEXT COLLATE "C",
          proposal_id TEXT,
          changes TEXT NOT NULL)|};
      {|CREATE INDEX audit_events_time ON audit_events (time)|};
      {|CREATE INDEX audit_events_vault ON audit_events (vault_id, time)|};
    ];
    (* 11, as in SQLite. *)
    [
      {|ALTER TABLE credentials ADD COLUMN kind TEXT NOT NULL DEFAULT 'static'
          CHECK (kind IN ('static', 'oauth'))|};
      {|ALTER TABLE credentials
          ADD COLUMN oauth_generation BIGINT NOT NULL DEFAULT 0|};
      {|CREATE TABLE oauth_credentials (
          credential_id TEXT PRIMARY KEY
            REFERENCES credentials (id) ON DELETE CASCADE,
          token_url TEXT NOT NULL,
          client_id TEXT NOT NULL,
          token_auth TEXT NOT NULL CHECK (token_auth IN ('none', 'basic', 'post')),
          client_secret BYTEA,
          scopes TEXT,
          refresh_token BYTEA NOT NULL,
          expires_at TEXT COLLATE "C",
          generation BIGINT NOT NULL DEFAULT 0,
          lease_until TEXT COLLATE "C",
          stopped BOOLEAN NOT NULL DEFAULT FALSE,
          last_refreshed_at TEXT COLLATE "C",
          last_error TEXT,
          last_error_at TEXT COLLATE "C",
          created_at TEXT COLLATE "C" NOT NULL,
          updated_at TEXT COLLATE "C" NOT NULL)|};
    ];
    (* 12, as in SQLite. *)
    [
      {|CREATE TABLE oauth_connect_flows (
          key_hash TEXT PRIMARY KEY,
          user_id TEXT NOT NULL,
          ciphertext BYTEA NOT NULL,
          expires_at TEXT COLLATE "C" NOT NULL)|};
      {|CREATE INDEX oauth_connect_flows_expires
          ON oauth_connect_flows (expires_at)|};
      {|CREATE INDEX oauth_connect_flows_user
          ON oauth_connect_flows (user_id, expires_at)|};
      {|ALTER TABLE oauth_credentials ADD COLUMN authorize_url TEXT|};
    ];
    (* 13, as in SQLite. *)
    [
      {|ALTER TABLE vaults
          ADD COLUMN proposals_enabled BOOLEAN NOT NULL DEFAULT TRUE|};
      {|CREATE TABLE proposals (
          id TEXT PRIMARY KEY,
          vault_id TEXT NOT NULL REFERENCES vaults (id) ON DELETE CASCADE,
          agent_id TEXT REFERENCES agents (id) ON DELETE SET NULL,
          agent_name TEXT COLLATE "C" NOT NULL,
          session_id TEXT,
          session_label TEXT COLLATE "C",
          status TEXT NOT NULL
            CHECK (status IN ('pending', 'approved', 'rejected', 'expired')),
          services TEXT NOT NULL,
          credentials TEXT NOT NULL,
          message TEXT,
          created_at TEXT COLLATE "C" NOT NULL,
          expires_at TEXT COLLATE "C" NOT NULL,
          decided_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          decided_at TEXT COLLATE "C",
          reason TEXT)|};
      {|CREATE INDEX proposals_vault ON proposals (vault_id, created_at)|};
      {|CREATE INDEX proposals_pending ON proposals (status, expires_at)|};
    ];
    (* 14, as in SQLite. *)
    [
      {|CREATE TABLE agent_tokens (
          id TEXT PRIMARY KEY,
          agent_id TEXT NOT NULL REFERENCES agents (id) ON DELETE CASCADE,
          name TEXT COLLATE "C" NOT NULL,
          token_hash TEXT NOT NULL UNIQUE,
          created_by TEXT REFERENCES users (id) ON DELETE SET NULL,
          created_at TEXT COLLATE "C" NOT NULL,
          last_used_at TEXT COLLATE "C",
          expires_at TEXT COLLATE "C")|};
      {|CREATE INDEX agent_tokens_agent ON agent_tokens (agent_id)|};
      {|ALTER TABLE request_logs ADD COLUMN agent_token_id TEXT|};
      {|ALTER TABLE request_logs ADD COLUMN agent_token_name TEXT COLLATE "C"|};
    ];
  ]

type migration = { sqlite : string list; postgres : string list }

let migrations =
  if List.length sqlite <> List.length postgres then
    invalid_arg "Schema: SQLite and PostgreSQL have different versions";
  List.map2 (fun sqlite postgres -> { sqlite; postgres }) sqlite postgres

let version = List.length migrations
