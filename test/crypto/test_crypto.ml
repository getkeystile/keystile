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

(* Made by keystile 0.2.2, with the scrypt of kdf. *)
let stored_values () =
  let master = "correct horse battery" in
  let opens what password hash =
    Alcotest.(check bool) what true (Crypto.verify_password password ~hash);
    Alcotest.(check bool)
      (what ^ ", another password")
      false
      (Crypto.verify_password (password ^ " ") ~hash)
  in
  opens "default parameters" master
    "$scrypt$ln=17,r=8,p=1$xirNrntMFzel4kOOQV0iOg$nMzg4oDrINVjphb8ifjPca2Qk-nSy2yRQQXewEcubjM";
  opens "a NUL and UTF-8" "p\000w \xc3\xa9"
    "$scrypt$ln=10,r=8,p=3$HR91dD0_XRwMlxMl3E-Hxg$P5OL33LoSpXEOl-lknA8lbnAEs21l8BTeZMqpcs5-Ng";
  let of_hex s =
    String.init
      (String.length s / 2)
      (fun i -> Char.chr (int_of_string ("0x" ^ String.sub s (2 * i) 2)))
  in
  let wrapped =
    Crypto.
      {
        params = default_scrypt;
        salt = of_hex "c732d416c0e3e4c3f385cd544c0f7f27";
        sealed =
          of_hex
            "017a2bf671eb233c61bf32974679b7bdd5e4d56668510b16dacb1ade2f6289e7393b6b6a7f9277a676c4136acc06c9f629c5eb0719fd48a052a684b424";
      }
  in
  let dek = ok (Crypto.unwrap_dek ~password:master wrapped) in
  let same = ok (Crypto.key_of_string (String.init 32 Char.chr)) in
  Alcotest.(check string)
    "the data key" "value"
    (ok (Crypto.open_ dek ~context:"c" (Crypto.seal same ~context:"c" "value")))

let kdf_scrypt Crypto.{ log_n; r; p } ~password ~salt =
  Scrypt.scrypt ~password ~salt ~n:(1 lsl log_n) ~r ~p ~dk_len:32l

let same_as_kdf () =
  let salt = "0123456789abcdef" in
  List.iter
    (fun (what, params, password, salt) ->
      Alcotest.(check string)
        what
        (Crypto.hex (kdf_scrypt params ~password ~salt))
        (Crypto.hex (Crypto.scrypt params ~password ~salt)))
    Crypto.
      [
        ("default parameters", default_scrypt, "owner password 1", salt);
        ("nothing", fast, "", "");
        ("only NULs", fast, "\000\000", "\000");
        ("a block of SHA-256", fast, String.make 64 'x', salt);
        ("more than a block", fast, String.make 65 'x', salt);
        ("a long password", fast, String.make 5000 'x', salt);
        ("the largest r and p", { log_n = 6; r = 32; p = 16 }, "x", salt);
        ("the largest N for r = 1", { log_n = 15; r = 1; p = 1 }, "x", salt);
      ]

(* The parameters that a stored hash can have, but no larger N, for speed. *)
let prop_same_as_kdf =
  QCheck2.Test.make ~count:200 ~name:"scrypt is the scrypt of kdf"
    QCheck2.Gen.(
      let params =
        map3
          (fun log_n r p -> Crypto.{ log_n; r; p })
          (int_range 1 10) (int_range 1 32) (int_range 1 16)
      in
      triple params
        (string_size (int_range 0 200))
        (string_size (int_range 0 40)))
    (fun (params, password, salt) ->
      Crypto.scrypt params ~password ~salt = kdf_scrypt params ~password ~salt)

let refused_parameters () =
  let parsed s = Option.map Crypto.format_scrypt (Crypto.parse_scrypt s) in
  let check s expected =
    Alcotest.(check (option string)) s expected (parsed s)
  in
  let good s = check s (Some s) and bad s = check s None in
  good "ln=17,r=8,p=1";
  good "ln=15,r=1,p=1";
  good "ln=24,r=2,p=16";
  bad "ln=16,r=1,p=1";
  bad "ln=17,r=1,p=1";
  bad "ln=0,r=8,p=1";
  bad "ln=25,r=8,p=1";
  bad "ln=17,r=33,p=1";
  bad "ln=17,r=8,p=17";
  (* Not taken for a wrong password. *)
  Alcotest.check_raises "refused by OpenSSL" Crypto.Scrypt_failed (fun () ->
      ignore
        (Crypto.scrypt { log_n = 16; r = 1; p = 1 } ~password:"x" ~salt:"x"));
  Alcotest.(check int)
    "and the next one works" 32
    (String.length (Crypto.scrypt fast ~password:"x" ~salt:"x"))

(* While one thread computes, the others run. If the computation held the
   runtime's lock, this loop would turn a few times at most. *)
let others_run () =
  let finished = Atomic.make false and computed = Atomic.make false in
  let computing =
    Thread.create
      (fun () ->
        Fun.protect
          ~finally:(fun () -> Atomic.set finished true)
          (fun () ->
            match
              Crypto.scrypt Crypto.default_scrypt ~password:"x"
                ~salt:"0123456789"
            with
            | (_ : string) -> Atomic.set computed true
            | exception Crypto.Scrypt_failed -> ()))
      ()
  in
  let turns = ref 0 in
  while not (Atomic.get finished) do
    incr turns;
    Thread.delay 0.0001
  done;
  Thread.join computing;
  Alcotest.(check bool) "computed" true (Atomic.get computed);
  if !turns < 50 then Alcotest.failf "only %d turns" !turns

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
      prop_same_as_kdf;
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
          Alcotest.test_case "scrypt: stored values" `Quick stored_values;
          Alcotest.test_case "scrypt: the same as kdf" `Quick same_as_kdf;
          Alcotest.test_case "scrypt: refused parameters" `Quick
            refused_parameters;
          Alcotest.test_case "scrypt: other threads run" `Quick others_run;
          Alcotest.test_case "seal" `Quick seal_roundtrip;
          Alcotest.test_case "data key" `Quick dek;
          Alcotest.test_case "tokens" `Quick tokens;
          Alcotest.test_case "passwords" `Quick passwords;
        ] );
      ("properties", properties);
    ]
