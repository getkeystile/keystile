---------------------------------- MODULE MC ----------------------------------
(* The model that CI checks. See README.md. *)
EXTENDS Keystile, TLC

CONSTANTS v1, v2, a1, u1, c1, c2, t1, g1, s1, s2, s3, s4, s5, k1

HostA == [label |-> "a", domain |-> "example"]
HostE == [label |-> "evil", domain |-> "test"]

ExactA == [exact |-> TRUE, label |-> "a", domain |-> "example"]
AnyExample == [exact |-> FALSE, label |-> "*", domain |-> "example"]

MCVaults == {v1, v2}
MCAgents == {a1}
MCUsers == {u1}
MCCreds == {c1, c2}
MCSessions == {t1}
MCSessAgent == [t \in MCSessions |-> a1]
MCSessVault == (t1 :> v1)
MCSessUser == [t \in MCSessions |-> u1]
MCTokens == {g1}
MCTokAgent == [k \in MCTokens |-> a1]
MCServices == {s1, s2, s3, s4, s5}
MCSvc ==
       \* api: a.example with c1
       (s1 :> [vault |-> v1, host |-> ExactA, prefix |-> <<>>, cred |-> c1])
    @@ \* *.example/api/ with c2
       (s2 :> [vault |-> v1, host |-> AnyExample, prefix |-> <<"api">>, cred |-> c2])
    @@ \* the same rule as s1 with another credential: never both
       (s3 :> [vault |-> v1, host |-> ExactA, prefix |-> <<>>, cred |-> c2])
    @@ \* allows *.example without a credential
       (s5 :> [vault |-> v1, host |-> AnyExample, prefix |-> <<>>, cred |-> NoCred])
    @@ \* in the other vault, with a credential of the same key
       (s4 :> [vault |-> v2, host |-> AnyExample, prefix |-> <<>>, cred |-> c1])
MCConns == {k1}
MCHosts == {HostA, HostE}
MCPaths == {<<"x">>, <<"api", "x">>}

===============================================================================
