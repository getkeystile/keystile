open Keystile_crypto

(* Small parameters, so that the tests are fast. *)
let fast = Crypto.{ log_n = 4; r = 8; p = 1 }

let ok = function
  | Ok x -> x
  | Error e -> Alcotest.failf "unexpected error: %s" e

let scrypt_vectors () =
  (* RFC 7914, section 12, first two vectors (first 32 bytes of the output). *)
  let check name params password salt expected =
    Alcotest.(check string)
      name expected
      (Crypto.hex (Crypto.scrypt params ~password ~salt))
  in
  check "empty"
    { log_n = 4; r = 1; p = 1 }
    "" "" "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442";
  check "password"
    { log_n = 10; r = 8; p = 16 }
    "password" "NaCl"
    "fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b373162"

let seal_roundtrip () =
  let key, _ = Crypto.generate_key () in
  let sealed = Crypto.seal key ~context:"ctx" "secret value" in
  Alcotest.(check string)
    "open" "secret value"
    (ok (Crypto.open_ key ~context:"ctx" sealed));
  Alcotest.(check bool)
    "other context" true
    (Result.is_error (Crypto.open_ key ~context:"other" sealed));
  let other, _ = Crypto.generate_key () in
  Alcotest.(check bool)
    "other key" true
    (Result.is_error (Crypto.open_ other ~context:"ctx" sealed));
  let tampered = Bytes.of_string sealed in
  let i = String.length sealed - 1 in
  Bytes.set tampered i (Char.chr (Char.code sealed.[i] lxor 1));
  Alcotest.(check bool)
    "tampered" true
    (Result.is_error
       (Crypto.open_ key ~context:"ctx" (Bytes.to_string tampered)));
  Alcotest.(check bool)
    "fresh nonce" true
    (sealed <> Crypto.seal key ~context:"ctx" "secret value")

let dek () =
  let _, raw = Crypto.generate_key () in
  let w = Crypto.wrap_dek ~params:fast ~password:"correct horse" raw in
  let key = ok (Crypto.unwrap_dek ~password:"correct horse" w) in
  let sealed = Crypto.seal key ~context:"c" "x" in
  let key2 = ok (Crypto.key_of_string raw) in
  Alcotest.(check string)
    "same key" "x"
    (ok (Crypto.open_ key2 ~context:"c" sealed));
  Alcotest.(check bool)
    "wrong password" true
    (Result.is_error (Crypto.unwrap_dek ~password:"wrong" w));
  (* Changing the master password wraps the same DEK again. *)
  let w2 = Crypto.wrap_dek ~params:fast ~password:"new" raw in
  let key3 = ok (Crypto.unwrap_dek ~password:"new" w2) in
  Alcotest.(check string)
    "rewrapped" "x"
    (ok (Crypto.open_ key3 ~context:"c" sealed))

let tokens () =
  let t = Crypto.new_token Api in
  Alcotest.(check bool) "prefix" true (String.starts_with ~prefix:"ks_api_" t);
  Alcotest.(check int) "length" (7 + 43) (String.length t);
  Alcotest.(check bool) "kind" true (Crypto.token_kind t = Some Api);
  Alcotest.(check bool)
    "session kind" true
    (Crypto.token_kind (Crypto.new_token Proxy_session) = Some Proxy_session);
  let r = Crypto.new_token Run in
  Alcotest.(check bool)
    "run prefix" true
    (String.starts_with ~prefix:"ks_run_" r);
  Alcotest.(check bool) "run kind" true (Crypto.token_kind r = Some Run);
  let a = Crypto.new_token Agent in
  Alcotest.(check bool)
    "agent prefix" true
    (String.starts_with ~prefix:"ks_agent_" a);
  Alcotest.(check bool) "agent kind" true (Crypto.token_kind a = Some Agent);
  Alcotest.(check bool) "unknown" true (Crypto.token_kind "ghp_x" = None);
  Alcotest.(check string)
    "hash" "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    (Crypto.hash_token "abc");
  Alcotest.(check bool) "unique" true (t <> Crypto.new_token Api)

let passwords () =
  let h = Crypto.hash_password ~params:fast "hunter2" in
  Alcotest.(check bool)
    "format" true
    (String.starts_with ~prefix:"$scrypt$ln=4,r=8,p=1$" h);
  Alcotest.(check bool) "right" true (Crypto.verify_password "hunter2" ~hash:h);
  Alcotest.(check bool) "wrong" false (Crypto.verify_password "hunter3" ~hash:h);
  Alcotest.(check bool)
    "malformed" false
    (Crypto.verify_password "x" ~hash:"$scrypt$x");
  Alcotest.(check bool) "rehash" true (Crypto.needs_rehash h);
  Alcotest.(check bool) "no rehash" false (Crypto.needs_rehash ~params:fast h);
  Alcotest.(check bool)
    "salted" true
    (h <> Crypto.hash_password ~params:fast "hunter2")

let properties =
  List.map QCheck_alcotest.to_alcotest
    [
      QCheck2.Test.make ~name:"seal then open gives the plaintext" ~count:200
        QCheck2.Gen.(pair string string)
        (fun (context, plaintext) ->
          let key, _ = Crypto.generate_key () in
          Crypto.open_ key ~context (Crypto.seal key ~context plaintext)
          = Ok plaintext);
      QCheck2.Test.make ~name:"equal is string equality" ~count:1000
        QCheck2.Gen.(pair string string)
        (fun (a, b) -> Crypto.equal a b = String.equal a b);
      QCheck2.Test.make ~name:"base64url has no padding or unsafe characters"
        ~count:1000 QCheck2.Gen.string (fun s ->
          String.for_all
            (fun c ->
              (c >= 'A' && c <= 'Z')
              || (c >= 'a' && c <= 'z')
              || (c >= '0' && c <= '9')
              || c = '-' || c = '_')
            (Crypto.base64url s));
    ]

let () =
  Crypto.init_rng ();
  Alcotest.run "keystile.crypto"
    [
      ( "crypto",
        [
          Alcotest.test_case "scrypt (RFC 7914)" `Quick scrypt_vectors;
          Alcotest.test_case "seal" `Quick seal_roundtrip;
          Alcotest.test_case "data key" `Quick dek;
          Alcotest.test_case "tokens" `Quick tokens;
          Alcotest.test_case "passwords" `Quick passwords;
        ] );
      ("properties", properties);
    ]
