------------------------------ MODULE Keystile ------------------------------
(***************************************************************************)
(* The rules of keystile's proxy, as described in How it works             *)
(* (site/src/content/docs/how-it-works/).                                  *)
(*                                                                         *)
(* Users change vaults (credentials, services, the unmatched host         *)
(* policy, which agents have access, members, sessions, agent tokens)     *)
(* while agents open                                                       *)
(* connections through the proxy and send requests on them. Any of these  *)
(* actions can happen between any two others. The invariants at the end  *)
(* say what must hold whatever the interleaving; the most important one  *)
(* is ForwardAllowed: a request is forwarded, and a credential sent with  *)
(* it, only when the state at that moment allows it.                      *)
(*                                                                         *)
(* Abstractions:                                                           *)
(*  - A host is a record [label, domain]. A host pattern is exact (the    *)
(*    same label and domain) or a wildcard of one label (any label of the *)
(*    domain). Ports follow the same rule as exact and wildcard hosts     *)
(*    (a set port beats no port) and are left out, as is the scheme: a    *)
(*    service without a port matches HTTPS on 443 only.                   *)
(*  - A path is a sequence of segments, and a path prefix is a sequence   *)
(*    of whole segments. keystile compares a prefix byte by byte, so /api  *)
(*    also matches /apix; a prefix that ends with /, such as /api/, works  *)
(*    as whole segments, and that is the case modelled. Paths with ., ..  *)
(*    (also as ..; with path parameters, or next to %2F) or empty segments *)
(*    are refused before matching and are left out. So are paths that      *)
(*    keystile refuses because, decoded, they belong to a more specific    *)
(*    service.                                                             *)
(*  - A request is what keystile matched, and the upstream is taken to     *)
(*    read the same request. keystile refuses control characters in the   *)
(*    method, the target and the headers before matching, so that an      *)
(*    upstream that ends a line at a bare LF cannot read another one.      *)
(*  - Services are fixed slots whose definitions are constants. Creating  *)
(*    a service makes its slot exist; changing one is deleting it and     *)
(*    creating another.                                                    *)
(*  - Time is not modelled: a session ends (expires or is revoked) at any *)
(*    moment, and so does an agent token (it expires, is revoked, or the  *)
(*    owner who made it is deleted or is no longer an owner).             *)
(*  - An agent token is not tied to a vault: a connection carries the     *)
(*    token and the vault that the proxy URL named, and both are checked. *)
(*  - Encryption is not modelled: a credential either exists in its vault *)
(*    or not.                                                              *)
(***************************************************************************)
EXTENDS FiniteSets, Naturals, Sequences

CONSTANTS
    Vaults,     \* vault names
    Agents,     \* agent names
    Users,      \* users who make sessions
    Creds,      \* credential keys
    NoCred,     \* the credential of a service whose auth type is none
    Sessions,   \* session slots
    SessAgent,  \* [Sessions -> Agents]: the agent of a session
    SessVault,  \* [Sessions -> Vaults]: the vault of a session
    SessUser,   \* [Sessions -> Users]: who made a session
    Tokens,     \* agent token slots
    TokAgent,   \* [Tokens -> Agents]: the agent of an agent token
    Services,   \* service slots
    Svc,        \* [Services -> [vault, host, prefix, cred]]: their definitions
    Conns,      \* connection slots of the proxy
    Hosts,      \* destination hosts, records [label, domain]
    Paths       \* request paths, sequences of segments

VARIABLES
    svcExists,  \* [Services -> BOOLEAN]
    svcEnabled, \* [Services -> BOOLEAN]
    creds,      \* [Vaults -> SUBSET Creds]: credentials that exist
    policy,     \* [Vaults -> {"deny", "passthrough"}]: unmatched host policy
    grants,     \* SUBSET (Agents \X Vaults): which agents may use which vaults
    members,    \* SUBSET (Users \X Vaults): who is a member of which vault
    session,    \* [Sessions -> {"none", "active", "ended"}]
    token,      \* [Tokens -> {"none", "active", "ended"}]
    conn,       \* [Conns -> connection]: connections after CONNECT
    sent        \* the request forwarded by the last step, if any

vars == <<svcExists, svcEnabled, creds, policy, grants, members, session,
          token, conn, sent>>

Closed == [state |-> "closed"]
Nothing == [kind |-> "nothing"]

-----------------------------------------------------------------------------
(* Matching *)

HostMatch(pat, h) ==
    /\ pat.domain = h.domain
    /\ pat.exact => pat.label = h.label

PrefixMatch(pre, p) ==
    /\ Len(pre) <= Len(p)
    /\ SubSeq(p, 1, Len(pre)) = pre

Matches(s, h, p) == HostMatch(Svc[s].host, h) /\ PrefixMatch(Svc[s].prefix, p)

\* The more specific service wins: an exact host before a wildcard, then the
\* longer path prefix.
Rank(s) == <<IF Svc[s].host.exact THEN 1 ELSE 0, Len(Svc[s].prefix)>>

Above(r1, r2) == r1[1] > r2[1] \/ (r1[1] = r2[1] /\ r1[2] > r2[2])

\* Existing services of vault v that match, enabled or not.
Candidates(v, h, p) ==
    {s \in Services : svcExists[s] /\ Svc[s].vault = v /\ Matches(s, h, p)}

Best(v, h, p) ==
    {s \in Candidates(v, h, p) :
        \A t \in Candidates(v, h, p) : ~Above(Rank(t), Rank(s))}

\* Two services with the same rule: saving the second one is refused.
SameRule(s, t) ==
    /\ Svc[s].vault = Svc[t].vault
    /\ Svc[s].host = Svc[t].host
    /\ Svc[s].prefix = Svc[t].prefix

\* At CONNECT, only the host is known.
HostAllowed(v, h) ==
    \/ policy[v] = "passthrough"
    \/ \E s \in Services :
           svcExists[s] /\ svcEnabled[s] /\ Svc[s].vault = v
           /\ HostMatch(Svc[s].host, h)

\* What a connection authenticates with: a session, or an agent token with
\* the vault of the proxy URL.
BySession(t) == [kind |-> "session", id |-> t]
ByToken(k, v) == [kind |-> "token", id |-> k, vault |-> v]
Bearers ==
    {BySession(t) : t \in Sessions} \cup {ByToken(k, v) : k \in Tokens, v \in Vaults}

VaultOf(b) == IF b.kind = "session" THEN SessVault[b.id] ELSE b.vault
AgentOf(b) == IF b.kind = "session" THEN SessAgent[b.id] ELSE TokAgent[b.id]

\* A session or an agent token can be used: it is active, and its agent has
\* access to the vault, the session's own or the one the proxy URL names.
Usable(b) ==
    /\ IF b.kind = "session" THEN session[b.id] = "active"
                              ELSE token[b.id] = "active"
    /\ <<AgentOf(b), VaultOf(b)>> \in grants

-----------------------------------------------------------------------------
(* Users. Each action below except AddMember, RemoveMember, CreateSession and
   EndSession leaves members unchanged. *)

Admin(change) == change /\ UNCHANGED <<conn, members>> /\ sent' = Nothing

SetCredential(v, k) ==
    Admin(/\ creds' = [creds EXCEPT ![v] = @ \cup {k}]
          /\ UNCHANGED <<svcExists, svcEnabled, policy, grants, session, token>>)

\* Refused (409) while a service of the vault uses the credential.
DeleteCredential(v, k) ==
    Admin(/\ k \in creds[v]
          /\ ~\E s \in Services :
                 svcExists[s] /\ Svc[s].vault = v /\ Svc[s].cred = k
          /\ creds' = [creds EXCEPT ![v] = @ \ {k}]
          /\ UNCHANGED <<svcExists, svcEnabled, policy, grants, session, token>>)

\* Refused (422) if the credential does not exist, and (409) if another
\* service of the vault has the same rule.
CreateService(s) ==
    Admin(/\ ~svcExists[s]
          /\ Svc[s].cred = NoCred \/ Svc[s].cred \in creds[Svc[s].vault]
          /\ ~\E t \in Services : svcExists[t] /\ SameRule(s, t)
          /\ svcExists' = [svcExists EXCEPT ![s] = TRUE]
          /\ svcEnabled' = [svcEnabled EXCEPT ![s] = TRUE]
          /\ UNCHANGED <<creds, policy, grants, session, token>>)

DeleteService(s) ==
    Admin(/\ svcExists[s]
          /\ svcExists' = [svcExists EXCEPT ![s] = FALSE]
          /\ UNCHANGED <<svcEnabled, creds, policy, grants, session, token>>)

SetEnabled(s, b) ==
    Admin(/\ svcExists[s]
          /\ svcEnabled' = [svcEnabled EXCEPT ![s] = b]
          /\ UNCHANGED <<svcExists, creds, policy, grants, session, token>>)

SetPolicy(v, pol) ==
    Admin(/\ policy' = [policy EXCEPT ![v] = pol]
          /\ UNCHANGED <<svcExists, svcEnabled, creds, grants, session, token>>)

Grant(a, v) ==
    Admin(/\ grants' = grants \cup {<<a, v>>}
          /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, session, token>>)

\* The active sessions of the agent on the vault end with the grant, so
\* granting it again does not bring them back. (keystile also deletes the
\* pair's run tokens, which are not modelled.) The agent's tokens stay
\* active: they belong to the agent, and the grant is checked on each request.
RemoveGrant(a, v) ==
    Admin(/\ grants' = grants \ {<<a, v>>}
          /\ session' = [t \in Sessions |->
                IF /\ session[t] = "active"
                   /\ SessAgent[t] = a /\ SessVault[t] = v
                THEN "ended" ELSE session[t]]
          /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, token>>)

\* A user's role on the vault is left out: any role makes sessions.
AddMember(u, v) ==
    /\ members' = members \cup {<<u, v>>}
    /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, grants, session, token,
                   conn>>
    /\ sent' = Nothing

\* Removing a member, or deleting the user, ends the sessions that the user
\* made on the vault. (keystile also deletes the user's run tokens there,
\* which are not modelled.)
RemoveMember(u, v) ==
    /\ members' = members \ {<<u, v>>}
    /\ session' = [t \in Sessions |->
          IF /\ session[t] = "active"
             /\ SessUser[t] = u /\ SessVault[t] = v
          THEN "ended" ELSE session[t]]
    /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, grants, token, conn>>
    /\ sent' = Nothing

CreateSession(t) ==
    Admin(/\ session[t] = "none"
          /\ <<SessAgent[t], SessVault[t]>> \in grants
          /\ <<SessUser[t], SessVault[t]>> \in members
          /\ session' = [session EXCEPT ![t] = "active"]
          /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, grants, token>>)

\* Expiry or revocation.
EndSession(t) ==
    Admin(/\ session[t] = "active"
          /\ session' = [session EXCEPT ![t] = "ended"]
          /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, grants, token>>)

\* An owner makes an agent token; no grant or membership is needed, since
\* the grant is checked on each request.
CreateToken(k) ==
    Admin(/\ token[k] = "none"
          /\ token' = [token EXCEPT ![k] = "active"]
          /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, grants, session>>)

\* Expiry, revocation, or its maker deleted or no longer an owner.
EndToken(k) ==
    Admin(/\ token[k] = "active"
          /\ token' = [token EXCEPT ![k] = "ended"]
          /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, grants, session>>)

-----------------------------------------------------------------------------
(* The proxy *)

Proxy(change) ==
    change /\ UNCHANGED <<svcExists, svcEnabled, creds, policy, grants, members,
                          session, token>>

\* CONNECT h: 407 without a usable session or agent token, 403 if the policy
\* denies the host.
Connect(c, b, h) ==
    Proxy(/\ conn[c] = Closed
          /\ Usable(b)
          /\ HostAllowed(VaultOf(b), h)
          /\ conn' = [conn EXCEPT ![c] = [state |-> "open", by |-> b, host |-> h]]
          /\ sent' = Nothing)

Close(c) ==
    Proxy(/\ conn[c] # Closed
          /\ conn' = [conn EXCEPT ![c] = Closed]
          /\ sent' = Nothing)

Forward(b, v, h, p, k) ==
    sent' = [kind |-> "forward", by |-> b, vault |-> v, host |-> h,
             path |-> p, cred |-> k]

\* A request for path p on an open connection. The session or agent token is
\* checked again for every request, since the state may have changed since
\* CONNECT.
Request(c, p) ==
    Proxy(/\ conn[c] # Closed
          /\ LET t == conn[c].by
                 v == VaultOf(t)
                 h == conn[c].host
                 B == Best(v, h, p)
             IN  IF ~Usable(t)
                 THEN \* 407; the connection is closed.
                      /\ conn' = [conn EXCEPT ![c] = Closed]
                      /\ sent' = Nothing
                 ELSE
                 /\ UNCHANGED conn
                 /\ IF B = {}
                    THEN IF policy[v] = "passthrough"
                         THEN Forward(t, v, h, p, NoCred)
                         ELSE sent' = Nothing \* 403
                    ELSE \E s \in B :
                         IF ~svcEnabled[s] THEN sent' = Nothing \* 403
                         ELSE IF Svc[s].cred = NoCred
                         THEN Forward(t, v, h, p, NoCred)
                         ELSE IF Svc[s].cred \in creds[v]
                         THEN Forward(t, v, h, p, Svc[s].cred)
                         ELSE sent' = Nothing) \* 502

-----------------------------------------------------------------------------

Init ==
    /\ svcExists = [s \in Services |-> FALSE]
    /\ svcEnabled = [s \in Services |-> TRUE]
    /\ creds = [v \in Vaults |-> {}]
    /\ policy = [v \in Vaults |-> "deny"]
    /\ grants = {}
    /\ members = {}
    /\ session = [t \in Sessions |-> "none"]
    /\ token = [k \in Tokens |-> "none"]
    /\ conn = [c \in Conns |-> Closed]
    /\ sent = Nothing

Next ==
    \/ \E v \in Vaults, k \in Creds : SetCredential(v, k) \/ DeleteCredential(v, k)
    \/ \E s \in Services : CreateService(s) \/ DeleteService(s)
    \/ \E s \in Services, b \in BOOLEAN : SetEnabled(s, b)
    \/ \E v \in Vaults, pol \in {"deny", "passthrough"} : SetPolicy(v, pol)
    \/ \E a \in Agents, v \in Vaults : Grant(a, v) \/ RemoveGrant(a, v)
    \/ \E u \in Users, v \in Vaults : AddMember(u, v) \/ RemoveMember(u, v)
    \/ \E t \in Sessions : CreateSession(t) \/ EndSession(t)
    \/ \E k \in Tokens : CreateToken(k) \/ EndToken(k)
    \/ \E c \in Conns, b \in Bearers, h \in Hosts : Connect(c, b, h)
    \/ \E c \in Conns : Close(c)
    \/ \E c \in Conns, p \in Paths : Request(c, p)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

TypeOK ==
    /\ svcExists \in [Services -> BOOLEAN]
    /\ svcEnabled \in [Services -> BOOLEAN]
    /\ creds \in [Vaults -> SUBSET Creds]
    /\ policy \in [Vaults -> {"deny", "passthrough"}]
    /\ grants \subseteq Agents \X Vaults
    /\ members \subseteq Users \X Vaults
    /\ session \in [Sessions -> {"none", "active", "ended"}]
    /\ token \in [Tokens -> {"none", "active", "ended"}]

\* A request selects at most one service (design: "Two services with the same
\* host, port and path prefix are rejected when they are saved, so the order
\* never decides").
UniqueMatch ==
    \A v \in Vaults, h \in Hosts, p \in Paths : Cardinality(Best(v, h, p)) <= 1

\* Every credential that a service uses exists, so the proxy never answers 502
\* for a missing credential.
\* Refreshing an OAuth credential's access token is outside this model: the
\* credential exists either way, and a refresh that fails answers 502, as a
\* failing upstream does.
CredentialsResolve ==
    \A s \in Services :
        svcExists[s] => Svc[s].cred = NoCred \/ Svc[s].cred \in creds[Svc[s].vault]

\* What the state must allow for a forwarded request, stated without the
\* proxy's algorithm: a usable session of the vault, made by a member of it,
\* or a usable agent token whose agent has access to it; for a credential, an
\* enabled service of that vault that matches the request and uses that
\* credential, which exists; without one, the passthrough policy or an
\* enabled service that matches.
Allowed(e) ==
    /\ Usable(e.by)
    /\ <<AgentOf(e.by), e.vault>> \in grants
    /\ e.by.kind = "session" => <<SessUser[e.by.id], SessVault[e.by.id]>> \in members
    /\ e.vault = VaultOf(e.by)
    /\ IF e.cred = NoCred
       THEN \/ policy[e.vault] = "passthrough"
            \/ \E s \in Services :
                   svcExists[s] /\ svcEnabled[s] /\ Svc[s].vault = e.vault
                   /\ Matches(s, e.host, e.path)
       ELSE /\ e.cred \in creds[e.vault]
            /\ \E s \in Services :
                   svcExists[s] /\ svcEnabled[s] /\ Svc[s].vault = e.vault
                   /\ Svc[s].cred = e.cred /\ Matches(s, e.host, e.path)

ForwardAllowed == sent.kind = "forward" => Allowed(sent)

\* An active session's agent has access to its vault: removing the grant
\* ended the session, so granting it again does not make it usable.
SessionsNeedGrant ==
    \A t \in Sessions :
        session[t] = "active" => <<SessAgent[t], SessVault[t]>> \in grants

\* An active session's maker is a member of its vault: removing the member
\* ended the session, so adding the member again does not make it usable.
SessionsNeedMember ==
    \A t \in Sessions :
        session[t] = "active" => <<SessUser[t], SessVault[t]>> \in members

\* The service whose credential a forwarded request carries is the most
\* specific of all the existing services of the vault that match it, enabled
\* or not; a request that no service matches carries no credential and is
\* forwarded only with the passthrough policy. So a less specific service
\* never wins, and a disabled service never lets a request fall back to
\* another one.
MostSpecific ==
    sent.kind = "forward" =>
        LET e == sent
            C == {s \in Services :
                     svcExists[s] /\ Svc[s].vault = e.vault
                     /\ Matches(s, e.host, e.path)}
        IN  IF C = {}
            THEN e.cred = NoCred /\ policy[e.vault] = "passthrough"
            ELSE \E s \in C :
                     /\ svcEnabled[s]
                     /\ Svc[s].cred = e.cred
                     /\ \A t \in C : ~Above(Rank(t), Rank(s))

=============================================================================
