open Keystile_core

let ok = function
  | Ok x -> x
  | Error e -> Alcotest.failf "unexpected error: %s" e

let is_error = function Ok _ -> false | Error _ -> true

let check_valid name f cases =
  Alcotest.test_case name `Quick (fun () ->
      List.iter
        (fun (input, valid) ->
          Alcotest.(check bool) input valid (not (is_error (f input))))
        cases)

(* Names *)

let name_tests =
  [
    check_valid "slugs" Name.validate_slug
      [
        ("github", true);
        ("a-b", true);
        ("ab", false);
        ("-ab", false);
        ("ab-", false);
        ("Abc", false);
        ("a_b", false);
        (String.make 64 'a', true);
        (String.make 65 'a', false);
      ];
    check_valid "credential keys" Name.validate_credential_key
      [
        ("API_KEY", true);
        ("A", true);
        ("A1", true);
        ("1A", false);
        ("_A", false);
        ("api_key", false);
        ("API-KEY", false);
        ("", false);
      ];
  ]

(* Host patterns *)

let host_pattern_tests =
  let m pat host =
    let p = ok (Host_pattern.of_string pat) in
    let h = ok (Host_pattern.normalize_host host) in
    Host_pattern.matches p h
  in
  [
    check_valid "parse" Host_pattern.of_string
      [
        ("api.example.com", true);
        ("API.Example.com", true);
        ("*.example.com", true);
        ("192.0.2.1", true);
        ("*.com", false);
        ("*.192.0.2.1", false);
        ("a.*.example.com", false);
        ("*example.com", false);
        ("-a.example.com", false);
        ("::1", false);
        ("bücher.example", false);
        ("", false);
      ];
    Alcotest.test_case "exact" `Quick (fun () ->
        Alcotest.(check bool)
          "same" true
          (m "api.example.com" "api.example.com");
        Alcotest.(check bool)
          "case" true
          (m "api.example.com" "API.example.COM");
        Alcotest.(check bool) "other" false (m "api.example.com" "example.com");
        Alcotest.(check bool)
          "suffix" false
          (m "api.example.com" "evilapi.example.com"));
    Alcotest.test_case "wildcard covers one label" `Quick (fun () ->
        Alcotest.(check bool) "one" true (m "*.example.com" "a.example.com");
        Alcotest.(check bool) "apex" false (m "*.example.com" "example.com");
        Alcotest.(check bool) "two" false (m "*.example.com" "a.b.example.com");
        Alcotest.(check bool)
          "lookalike" false
          (m "*.example.com" "a.evilexample.com"));
  ]

(* Paths *)

let path_tests =
  [
    Alcotest.test_case "normalize" `Quick (fun () ->
        Alcotest.(check string)
          "unreserved" "/api/x"
          (Path.normalize "/%61pi/x");
        Alcotest.(check string) "reserved" "/a%2Fb" (Path.normalize "/a%2fb");
        Alcotest.(check string) "lone %" "/a%zz" (Path.normalize "/a%zz");
        Alcotest.(check string) "trailing %" "/a%" (Path.normalize "/a%");
        Alcotest.(check string) "encoded %" "/a%25" (Path.normalize "/a%25");
        (* Around a stray %, nothing is decoded: decoding %41 would make %7A,
           which a second pass would decode again. *)
        Alcotest.(check string)
          "stray % before an encoding" "/%7%41" (Path.normalize "/%7%41");
        Alcotest.(check string)
          "stray % in a dot segment" "/a/%2%45%2%45/"
          (Path.normalize "/a/%2%45%2%45/"));
    check_valid "well formed"
      (fun p -> if Path.well_formed p then Ok () else Error "")
      [
        ("/a%2Fb", true);
        ("/a%2fb", true);
        ("/a%25", true);
        ("/", true);
        ("/a%", false);
        ("/a%2", false);
        ("/a%zz", false);
        ("/a%%41", false);
        ("/%7%41", false);
        ("/%2%45%2%45", false);
      ];
    check_valid "prefixes" Path.validate_prefix
      [
        ("/api/", true);
        ("api/", false);
        ("/a?b", false);
        ("/a#b", false);
        ("/a/../b/", false);
        ("/a//b/", false);
        ("/a%2F/", true);
        ("/a/%2%45%2%45/", false);
        ("/%7%41", false);
        ("/x%zz", false);
        ("/%", false);
        ("/api/v4/projects/group%2Fproject/", true);
        ("/@scope%2F", true);
        ("/a/..%2Fb/", false);
        ("/a/b%2f%2e%2e/", false);
        ("/a%5C../", false);
      ];
    Alcotest.test_case "prefixes are stored normalized" `Quick (fun () ->
        let v p = Result.get_ok (Path.validate_prefix p) in
        Alcotest.(check string) "unreserved" "/z" (v "/%7A");
        Alcotest.(check string) "reserved" "/a%2F/" (v "/a%2f/");
        Alcotest.(check bool) "valid" true (Path.is_valid_prefix "/a%2F/");
        Alcotest.(check bool)
          "not normalized" false
          (Path.is_valid_prefix "/%7A");
        Alcotest.(check bool) "dots" false (Path.is_valid_prefix "/a/%2E%2E/"));
    check_valid "dot and empty segments"
      (fun p -> Path.check (Path.normalize p))
      [
        ("/", true);
        ("/repos/myorg/", true);
        ("/a/b", true);
        ("/a..b/.c/d.", true);
        ("/repos/myorg/../other/s", false);
        ("/repos/myorg/%2e%2e/other/s", false);
        ("/repos/myorg/%2E./other", false);
        ("/x/./admin", false);
        ("/x/..", false);
        ("/repos/myorg/..;/other/s", false);
        ("/repos/myorg/..;foo/other", false);
        ("/x/.;x/admin", false);
        ("/x/%2E%2E;/admin", false);
        ("/x/..;", false);
        ("/a;b/c..;/d;.", true);
        ("/x/..%3B/admin", true);
        ("//admin/users", false);
        ("/x//admin", false);
        ("x/y", false);
        ("/repos/myorg/%2%45%2%45/other/x", false);
        ("/%6%31dmin/x", false);
        ("/a%", false);
        ("/a%2Fb", true);
        ("/x/..%2Fadmin", false);
        ("/x/..%2fadmin", false);
        ("/x/%2e%2e%2Fadmin", false);
        ("/x%2F..", false);
        ("/x/a%2F..%2F..%2Fadmin", false);
        ("/x/.%2Fadmin", false);
        ("/x/..;a%2Fadmin", false);
        ("/x/a%2F..;b%2Fadmin", false);
        ("/x/..%5Cadmin", false);
        ("/x/a%5c..", false);
        ("/x/%2Fa%2F%2Fb%2F", true);
        ("/x/a..%2F..b%2F.c%2Fd.", true);
      ];
    Alcotest.test_case "with slashes" `Quick (fun () ->
        List.iter
          (fun (p, read) ->
            Alcotest.(check string) p read (Path.with_slashes p))
          [
            ("/", "/");
            ("/a/b/", "/a/b/");
            ("/a%2Fb", "/a/b");
            ("/a%5Cb", "/a/b");
            ("/%2Fa", "/a");
            ("/a%2F%2F/b%2F", "/a/b/");
            ("/a%252Fb%2", "/a%252Fb%2");
          ]);
  ]

(* Templates and auth *)

let values = function
  | "TOKEN" -> "t0k"
  | "USER" -> "alice"
  | "PASS" -> "s3cret"
  | "BAD" -> "a\r\nX-Injected: 1"
  | k -> "value-of-" ^ k

let headers auth = Auth.headers (ok (Auth.validate auth)) values

let auth_tests =
  [
    Alcotest.test_case "templates" `Quick (fun () ->
        let t = ok (Template.parse "Token {{TOKEN}} and {{ USER }}") in
        Alcotest.(check (list string))
          "keys" [ "TOKEN"; "USER" ] (Template.keys t);
        Alcotest.(check string)
          "render" "Token t0k and alice" (Template.render t values);
        Alcotest.(check bool)
          "lower key" true
          (is_error (Template.parse "{{ key }}"));
        Alcotest.(check bool)
          "unterminated" true
          (is_error (Template.parse "{{ A")));
    Alcotest.test_case "header values" `Quick (fun () ->
        let h a = List.map ok (headers a) in
        Alcotest.(check (list (pair string string)))
          "bearer"
          [ ("Authorization", "Bearer t0k") ]
          (h (Bearer { token = "TOKEN" }));
        Alcotest.(check (list (pair string string)))
          "basic"
          [ ("Authorization", "Basic YWxpY2U6czNjcmV0") ]
          (h (Basic { username = "USER"; password = Some "PASS" }));
        Alcotest.(check (list (pair string string)))
          "api key"
          [ ("X-Api-Key", "key t0k") ]
          (h (Api_key { key = "TOKEN"; header = "X-Api-Key"; prefix = "key " }));
        Alcotest.(check (list (pair string string))) "none" [] (h No_auth));
    Alcotest.test_case "no header injection" `Quick (fun () ->
        match headers (Bearer { token = "BAD" }) with
        | [ Error _ ] -> ()
        | _ -> Alcotest.fail "a value with CRLF must be refused");
    Alcotest.test_case "reserved and invalid headers" `Quick (fun () ->
        let api header = Auth.Api_key { key = "TOKEN"; header; prefix = "" } in
        Alcotest.(check bool)
          "host" true
          (is_error (Auth.validate (api "Host")));
        Alcotest.(check bool)
          "proxy-authorization" true
          (is_error (Auth.validate (api "Proxy-Authorization")));
        Alcotest.(check bool)
          "space" true
          (is_error (Auth.validate (api "X Key")));
        let t = ok (Template.parse "{{ TOKEN }}") in
        Alcotest.(check bool)
          "twice" true
          (is_error (Auth.validate (Headers [ ("X-A", t); ("x-a", t) ]))));
    Alcotest.test_case "base64" `Quick (fun () ->
        List.iter
          (fun (i, o) -> Alcotest.(check string) i o (Auth.base64 i))
          [
            ("", "");
            ("f", "Zg==");
            ("fo", "Zm8=");
            ("foo", "Zm9v");
            ("foob", "Zm9vYg==");
          ]);
  ]

(* Substitutions *)

let sub ?surfaces key placeholder =
  ok (Substitution.make ~key ~placeholder ?surfaces ())

let substitution_tests =
  [
    check_valid "placeholders"
      (fun p -> Substitution.make ~key:"K" ~placeholder:p ())
      [
        ("__key__", true);
        ("my-key", true);
        ("a.b.c", true);
        ("abc", false);
        ("abcd", false);
        ("ab cd", false);
        ("____", false);
        ("{{K}}", false);
      ];
    check_valid "surfaces" Substitution.surface_of_string
      [ ("query", true); ("header", true); ("body", true); ("path", false) ];
    Alcotest.test_case "headers" `Quick (fun () ->
        let s = [ sub "TOKEN" "__tok__" ] in
        let hdr ?(names = [ "Authorization" ]) subs name v =
          Result.map_error
            (function
              | Substitution.Not_allowed m -> "not allowed: " ^ m
              | Bad_value m -> "bad value: " ^ m)
            (Substitution.apply_header subs ~names values ~name v)
        in
        Alcotest.(check string)
          "header by default" "Bearer t0k"
          (ok (hdr s "Authorization" "Bearer __tok__"));
        Alcotest.(check string)
          "any case" "Bearer t0k"
          (ok (hdr s "authorization" "Bearer __tok__"));
        Alcotest.(check bool)
          "a header that is not named" true
          (is_error (hdr s "X-Debug" "__tok__"));
        Alcotest.(check bool)
          "no names" true
          (is_error (hdr ~names:[] s "Authorization" "__tok__"));
        Alcotest.(check bool)
          "not a header substitution" true
          (is_error
             (hdr
                [ sub ~surfaces:[ Query ] "TOKEN" "__tok__" ]
                "Authorization" "__tok__"));
        Alcotest.(check string) "no placeholder" "x" (ok (hdr s "X-Debug" "x"));
        Alcotest.(check bool)
          "header injection" true
          (is_error
             (hdr
                [ sub ~surfaces:[ Header ] "BAD" "__bad__" ]
                "Authorization" "__bad__")));
    Alcotest.test_case "path and query" `Quick (fun () ->
        let s = [ sub ~surfaces:[ Query ] "TOKEN" "__tok__" ] in
        Alcotest.(check bool)
          "path" true
          (is_error
             (Result.map_error
                (fun _ -> "")
                (Substitution.check_path s "/v1/__tok__/x")));
        let q names v =
          Result.map_error
            (function Substitution.Not_allowed m | Bad_value m -> m)
            (Substitution.apply_query s ~names values v)
        in
        Alcotest.(check string)
          "named" "a=1&key=t0k&q=x;y"
          (ok (q [ "key" ] "a=1&key=__tok__&q=x;y"));
        (* A server that splits only on & would read these as the value of
           another parameter. *)
        Alcotest.(check bool)
          "semicolon before" true
          (is_error (q [ "key" ] "q=x;key=__tok__"));
        Alcotest.(check bool)
          "semicolon after" true
          (is_error (q [ "key" ] "key=__tok__;q=x"));
        Alcotest.(check bool)
          "semicolon in another parameter" true
          (is_error (q [ "key" ] "key=x;q=__tok__"));
        Alcotest.(check string) "no placeholder" "a=1" (ok (q [] "a=1"));
        Alcotest.(check bool) "not named" true (is_error (q [] "key=__tok__"));
        Alcotest.(check bool)
          "case-sensitive" true
          (is_error (q [ "key" ] "Key=__tok__"));
        Alcotest.(check bool)
          "after a semicolon" true
          (is_error (q [ "key" ] "key=1;b=__tok__"));
        Alcotest.(check bool)
          "in the name" true
          (is_error (q [ "key" ] "__tok__"));
        Alcotest.(check bool)
          "header substitutions are not for the query" true
          (is_error
             (Result.map_error
                (fun _ -> "")
                (Substitution.apply_query
                   [ sub "TOKEN" "__tok__" ]
                   ~names:[ "key" ] values "key=__tok__"))));
    Alcotest.test_case "encoding" `Quick (fun () ->
        let v = function _ -> "a b&c\"d" in
        let s = [ sub ~surfaces:[ Query; Body ] "K" "__k__" ] in
        Alcotest.(check string)
          "query" "q=a%20b%26c%22d"
          (ok
             (Result.map_error
                (fun _ -> "")
                (Substitution.apply_query s ~names:[ "q" ] v "q=__k__")));
        Alcotest.(check string)
          "form" "q=a+b%26c%22d"
          (Substitution.apply_body s v Form "q=__k__");
        Alcotest.(check string)
          "json" "{\"q\":\"a b&c\\\"d\"}"
          (Substitution.apply_body s v Json "{\"q\":\"__k__\"}");
        Alcotest.(check string)
          "skip" "__k__"
          (Substitution.apply_body s v Skip "__k__"));
    Alcotest.test_case "one pass, longest placeholder" `Quick (fun () ->
        let body subs v s = Substitution.apply_body subs v Raw s in
        let sub ?(surfaces = [ Substitution.Body ]) = sub ~surfaces in
        let v = function "A" -> "__b__" | "B" -> "secret-b" | k -> k in
        let s = [ sub "A" "__a__"; sub "B" "__b__" ] in
        Alcotest.(check string)
          "a value is not replaced again" "/__b__/secret-b"
          (body s v "/__a__/__b__");
        let s = [ sub "KEY" "__key__"; sub "ADMIN" "__key__admin" ] in
        Alcotest.(check string)
          "longest" "/KEY/ADMIN/KEYx"
          (body s Fun.id "/__key__/__key__admin/__key__x");
        let s = [ sub "ADMIN" "__key__admin"; sub "KEY" "__key__" ] in
        Alcotest.(check string)
          "whatever the order" "/ADMIN"
          (body s Fun.id "/__key__admin"));
    Alcotest.test_case "body kinds" `Quick (fun () ->
        let k ?ce ct =
          Substitution.body_kind ~content_type:ct ~content_encoding:ce
        in
        let open Substitution in
        Alcotest.(check bool)
          "json" true
          (k (Some "application/json; charset=utf-8") = Json);
        Alcotest.(check bool)
          "+json" true
          (k (Some "application/vnd.api+json") = Json);
        Alcotest.(check bool)
          "form" true
          (k (Some "application/x-www-form-urlencoded") = Form);
        Alcotest.(check bool)
          "multipart" true
          (k (Some "multipart/form-data; boundary=x") = Skip);
        Alcotest.(check bool)
          "gzip" true
          (k ~ce:"gzip" (Some "application/json") = Skip);
        Alcotest.(check bool) "text" true (k (Some "text/plain") = Raw);
        Alcotest.(check bool) "none" true (k None = Raw));
  ]

(* Services and decisions *)

let service ?port ?path_prefix ?(enabled = true)
    ?(auth = Auth.Bearer { token = "TOKEN" }) name host =
  ok (Service.make ~name ~host ?port ?path_prefix ~auth ~enabled ())

let request ?(scheme = Service.Https) ?(port = 443) ?(path = "/") host :
    Service.request =
  { scheme; host; port; path }

let outcome =
  Alcotest.testable
    (fun ppf -> function
      | Decision.Use s -> Fmt.pf ppf "Use %s" s.Service.name
      | Forward_unmatched -> Fmt.string ppf "Forward_unmatched"
      | Host_not_allowed -> Fmt.string ppf "Host_not_allowed"
      | Service_disabled s -> Fmt.pf ppf "Service_disabled %s" s.name
      | Invalid_path e -> Fmt.pf ppf "Invalid_path %s" e
      | Ambiguous l ->
          Fmt.pf ppf "Ambiguous %a"
            Fmt.(list string)
            (List.map (fun (s : Service.t) -> s.name) l))
    ( = )

let decision_tests =
  let exact = service "exact" "api.example.com" in
  let wild = service "wild" "*.example.com" in
  let wild_api = service "wild-api" "*.example.com" ~path_prefix:"/api/" in
  let port = service "port" "*.example.com" ~port:8443 in
  let all = [ wild; exact; wild_api; port ] in
  [
    Alcotest.test_case "most specific wins" `Quick (fun () ->
        let d r = Decision.decide Deny all r in
        Alcotest.check outcome "exact" (Use exact)
          (d (request "api.example.com"));
        Alcotest.check outcome "exact beats path" (Use exact)
          (d (request ~path:"/api/x" "api.example.com"));
        Alcotest.check outcome "path" (Use wild_api)
          (d (request ~path:"/api/x" "b.example.com"));
        Alcotest.check outcome "port" (Use port)
          (d (request ~port:8443 ~path:"/api/x" "b.example.com"));
        Alcotest.check outcome "wildcard" (Use wild)
          (d (request "b.example.com")));
    Alcotest.test_case "policy" `Quick (fun () ->
        Alcotest.check outcome "deny" Host_not_allowed
          (Decision.decide Deny all (request "evil.test"));
        Alcotest.check outcome "passthrough" Forward_unmatched
          (Decision.decide Passthrough all (request "evil.test")));
    Alcotest.test_case "disabled does not fall back" `Quick (fun () ->
        let off = service ~enabled:false "exact" "api.example.com" in
        Alcotest.check outcome "disabled" (Service_disabled off)
          (Decision.decide Passthrough [ wild; off ]
             (request "api.example.com")));
    Alcotest.test_case "dot segments do not leave a prefix" `Quick (fun () ->
        let org = service "org" "api.github.com" ~path_prefix:"/repos/myorg/" in
        let off =
          service ~enabled:false "admin" "api.github.com" ~path_prefix:"/x/"
        in
        let d path =
          match
            Decision.decide Passthrough [ org; off ]
              (request ~path:(Path.normalize path) "api.github.com")
          with
          | Invalid_path _ -> true
          | _ -> false
        in
        Alcotest.(check bool) ".." true (d "/repos/myorg/../other/s");
        Alcotest.(check bool) "%2e%2e" true (d "/repos/myorg/%2e%2e/other/s");
        Alcotest.(check bool)
          "out of a disabled one" true (d "/x/../admin/users");
        Alcotest.(check bool) "//" true (d "//admin/users");
        Alcotest.(check bool)
          "stray %" true
          (d "/repos/myorg/%2%45%2%45/other/x");
        Alcotest.(check bool) "%2E%2E" true (d "/repos/myorg/%2E%2E/other/x");
        Alcotest.check outcome "plain" (Use org)
          (Decision.decide Passthrough [ org; off ]
             (request ~path:"/repos/myorg/s" "api.github.com")));
    Alcotest.test_case "a stray % does not get round a disabled service" `Quick
      (fun () ->
        let root = service "root" "api.example.com" ~path_prefix:"/" in
        let off =
          service ~enabled:false "admin" "api.example.com" ~path_prefix:"/admin"
        in
        let d path =
          Decision.decide Passthrough [ root; off ]
            (request ~path:(Path.normalize path) "api.example.com")
        in
        Alcotest.check outcome "encoded" (Service_disabled off) (d "/%61dmin/x");
        (match d "/%6%31dmin/x" with
        | Invalid_path _ -> ()
        | o -> Alcotest.failf "stray %%: %a" (Alcotest.pp outcome) o);
        Alcotest.check outcome "reserved stays encoded" (Use root)
          (d "/a%2Fdmin/x"));
    Alcotest.test_case "encoded slashes in names" `Quick (fun () ->
        let s ?enabled name path_prefix =
          service ?enabled name "api.example.com" ~path_prefix
        in
        let all = service "all" "api.example.com" and root = s "root" "/" in
        let v4 = s "api-v4" "/api/v4/"
        and project = s "project" "/api/v4/projects/group%2Fproject/" in
        let scope = s "scope" "/@scope/"
        and encoded = s "encoded" "/@scope%2F" in
        let sites = s "sites" "/webmasters/v3/" in
        List.iter
          (fun (services, path, used) ->
            Alcotest.check outcome path (Use used)
              (Decision.decide Deny services
                 (request ~path:(Path.normalize path) "api.example.com")))
          [
            (* GitLab: a project's path, and a file's. *)
            ([ v4 ], "/api/v4/projects/group%2Fproject/issues", v4);
            ([ v4; project ], "/api/v4/projects/group%2Fproject/issues", project);
            ([ v4; project ], "/api/v4/projects/other%2Fproject/issues", v4);
            ( [ v4; project ],
              "/api/v4/projects/group%2fproject/repository/files/src%2Fmain.rb/raw",
              project );
            ( [ v4 ],
              "/api/v4/projects/1/repository/files/.github%2Fworkflows%2Fci.yml",
              v4 );
            (* npm: a scoped package's metadata, and its tarball. *)
            ([ all ], "/@scope%2Fpkg", all);
            ([ root ], "/@scope%2fpkg", root);
            ([ root; scope; encoded ], "/@scope%2Fpkg", encoded);
            ([ root; scope; encoded ], "/@scope/pkg/-/pkg-1.0.0.tgz", scope);
            (* Google Search Console: a URL as a segment. *)
            ( [ root; sites ],
              "/webmasters/v3/sites/https%3A%2F%2Fwww.example.com%2F/searchAnalytics/query",
              sites );
            ([ root; scope ], "/files/a%5Cb", root);
          ]);
    Alcotest.test_case "an encoded slash that changes the service" `Quick
      (fun () ->
        let s ?enabled name path_prefix =
          service ?enabled name "api.example.com" ~path_prefix
        in
        let all = service "all" "api.example.com" and root = s "root" "/" in
        let admin = s "admin" "/admin/"
        and off = s ~enabled:false "admin" "/admin/" in
        let d ?(policy = Decision.Deny) services path =
          Decision.decide policy services
            (request ~path:(Path.normalize path) "api.example.com")
        in
        let refused what = function
          | Decision.Invalid_path _ -> ()
          | o -> Alcotest.failf "%s: %a" what (Alcotest.pp outcome) o
        in
        List.iter
          (fun path ->
            refused path (d [ root; off ] path);
            refused path (d [ all; off ] path);
            refused path (d [ root; admin ] path);
            refused path (d ~policy:Passthrough [ off ] path))
          [
            "/admin%2Fx";
            "/admin%2fx";
            "/%2Fadmin/x";
            "/%2F%2Fadmin%2Fx";
            "/admin%5Cx";
          ];
        (* The length of a prefix counts as it is read: /b%2F is /b/. *)
        refused "/b%2Fx/y"
          (d [ s "wide" "/b%2F"; s ~enabled:false "part" "/b/x/" ] "/b%2Fx/y");
        (* The message says which service, and how to allow the path. *)
        (match d [ root; s "scope" "/@scope/" ] "/@scope%2Fpkg" with
        | Invalid_path m ->
            Alcotest.(check string)
              "message"
              "a server may read it as being in the path prefix /@scope/ of \
               service scope; to allow it as it is, add a service whose path \
               prefix is written as the path is, such as /a%2F for /a/"
              m
        | o -> Alcotest.failf "scope: %a" (Alcotest.pp outcome) o);
        (match d [ root; off ] "/admin%2Fx" with
        | Invalid_path m ->
            Alcotest.(check string)
              "message, disabled"
              "a server may read it as being in the path prefix /admin/ of \
               service admin, which is disabled"
              m
        | o -> Alcotest.failf "disabled: %a" (Alcotest.pp outcome) o);
        let closed = s ~enabled:false "closed" "/admin%2F" in
        Alcotest.check outcome "a disabled one, read as another"
          (Service_disabled closed)
          (d [ closed; s "part" "/admin/x/" ] "/admin%2Fx/y");
        (* Nothing else changes. *)
        Alcotest.check outcome "no service, deny" Host_not_allowed
          (d [ admin ] "/admin%2Fx");
        Alcotest.check outcome "no service, passthrough" Forward_unmatched
          (d ~policy:Passthrough [ admin ] "/other%2Fx");
        Alcotest.check outcome "a disabled one" (Service_disabled off)
          (d [ root; off ] "/admin/a%2Fb"));
    Alcotest.test_case "an encoded slash in the prefix of a disabled service"
      `Quick (fun () ->
        let s ?enabled name path_prefix =
          service ?enabled name "api.example.com" ~path_prefix
        in
        let root = s "root" "/" in
        let d ?(policy = Decision.Deny) services path =
          Decision.decide policy services
            (request ~path:(Path.normalize path) "api.example.com")
        in
        let refused what = function
          | Decision.Invalid_path _ -> ()
          | o -> Alcotest.failf "%s: %a" what (Alcotest.pp outcome) o
        in
        List.iter
          (fun (prefix, paths) ->
            let off = s ~enabled:false "off" prefix
            and enabled = s "enabled" prefix in
            List.iter
              (fun path ->
                refused path (d [ root; off ] path);
                refused path (d ~policy:Passthrough [ off ] path);
                Alcotest.check outcome "enabled" (Use root)
                  (d [ root; enabled ] path);
                Alcotest.check outcome "no service, deny" Host_not_allowed
                  (d [ off ] path))
              paths)
          [
            ("/@scope%2F", [ "/@scope/pkg/-/pkg-1.0.0.tgz"; "/%40scope/pkg" ]);
            ("/a%2Fb/", [ "/a/b/x"; "/a%2Fb%2Fx"; "/a/b%2Fx"; "/a%5Cb/x" ]);
            ("/a%5Cb/", [ "/a/b/x"; "/a%2Fb/x" ]);
            ("/groups/a%2Fb%2F", [ "/groups/a/b/c"; "/groups/a%2Fb/c" ]);
          ];
        let scope = s "scope" "/@scope/"
        and off = s ~enabled:false "off" "/@scope%2F" in
        List.iter
          (fun (services, path, expected) ->
            Alcotest.check outcome path expected (d services path))
          [
            ([ root; off ], "/@scope%2Fpkg", Service_disabled off);
            (* The form with / is allowed by a service written that way. *)
            ([ root; off; scope ], "/@scope/pkg/-/pkg-1.0.0.tgz", Use scope);
            ([ root; off; scope ], "/@scope%2Fpkg", Service_disabled off);
            (* Other paths, and %252F, which decoded once is %2F. *)
            ([ root; off ], "/@other/pkg", Use root);
            ([ root; off ], "/@scope", Use root);
            ([ root; off ], "/@scope%252Fpkg", Use root);
          ];
        match d [ root; off ] "/@scope/pkg" with
        | Invalid_path m ->
            Alcotest.(check string)
              "message"
              "a server may read it as being in the path prefix /@scope%2F of \
               service off, which is disabled"
              m
        | o -> Alcotest.failf "message: %a" (Alcotest.pp outcome) o);
    Alcotest.test_case "an encoded character that changes the service" `Quick
      (fun () ->
        let s ?enabled name path_prefix =
          service ?enabled name "api.example.com" ~path_prefix
        in
        let root = s "root" "/" in
        let d services path =
          Decision.decide Deny services
            (request ~path:(Path.normalize path) "api.example.com")
        in
        List.iter
          (fun (prefix, path) ->
            List.iter
              (fun enabled ->
                match d [ root; s ~enabled "other" prefix ] path with
                | Invalid_path _ -> ()
                | o -> Alcotest.failf "%s: %a" path (Alcotest.pp outcome) o)
              [ true; false ])
          [
            ("/@scope/", "/%40scope/pkg");
            ("/@scope/", "/%40scope%2Fpkg");
            ("/%40scope/", "/@scope/pkg");
            (* %2F kept, as in the prefix. *)
            ("/@scope%2F", "/%40scope%2Fpkg");
            ("/v1/m:delete", "/v1/m%3Adelete");
            ("/caf\xc3\xa9/", "/caf%C3%A9/x");
          ];
        let scope = s "scope" "/@scope/"
        and encoded = s "encoded" "/%40scope/" in
        List.iter
          (fun (services, path, used) ->
            Alcotest.check outcome path (Use used) (d services path))
          [
            ([ root; scope ], "/x/%40y", root);
            ([ root; scope; encoded ], "/%40scope/pkg", encoded);
            ([ root; scope; encoded ], "/@scope/pkg", scope);
            (* Decoded once: %2540 is %40, not @. *)
            ([ root; scope ], "/%2540scope/pkg", root);
          ]);
    Alcotest.test_case "same rule is ambiguous" `Quick (fun () ->
        let other = service "other" "api.example.com" in
        Alcotest.(check bool) "same_rule" true (Service.same_rule exact other);
        match
          Decision.decide Deny [ exact; other ] (request "api.example.com")
        with
        | Ambiguous _ -> ()
        | _ -> Alcotest.fail "expected Ambiguous");
    Alcotest.test_case "without a port or with 443, HTTPS on 443 only" `Quick
      (fun () ->
        let d ?scheme ?port r =
          Decision.decide Deny [ exact ] (request ?scheme ?port r)
        in
        Alcotest.check outcome "https 443" (Use exact) (d "api.example.com");
        Alcotest.check outcome "http 80" Host_not_allowed
          (d ~scheme:Http ~port:80 "api.example.com");
        Alcotest.check outcome "http 443" Host_not_allowed
          (d ~scheme:Http "api.example.com");
        Alcotest.check outcome "https 8443" Host_not_allowed
          (d ~port:8443 "api.example.com");
        let http = service "http" "api.example.com" ~port:8080 in
        Alcotest.check outcome "set port, http" (Use http)
          (Decision.decide Deny [ http ]
             (request ~scheme:Http ~port:8080 "api.example.com"));
        let https = service "https" "api.example.com" ~port:443 in
        Alcotest.check outcome "port 443, https" (Use https)
          (Decision.decide Deny [ https ] (request "api.example.com"));
        Alcotest.check outcome "port 443, http" Host_not_allowed
          (Decision.decide Deny [ https ]
             (request ~scheme:Http "api.example.com"));
        let other = service "other" "api.example.com" ~port:8443 in
        List.iter
          (fun scheme ->
            Alcotest.check outcome "port 8443, both" (Use other)
              (Decision.decide Deny [ other ]
                 (request ~scheme ~port:8443 "api.example.com")))
          Service.[ Http; Https ];
        Alcotest.(check bool)
          "connect to another port" false
          (Decision.connect_allowed Deny [ exact ] ~host:"api.example.com"
             ~port:8443));
    Alcotest.test_case "connect" `Quick (fun () ->
        let c ?(port = 443) policy services host =
          Decision.connect_allowed policy services ~host ~port
        in
        Alcotest.(check bool)
          "path-only service allows host" true
          (c Deny [ wild_api ] "b.example.com");
        Alcotest.(check bool) "other host" false (c Deny all "evil.test");
        Alcotest.(check bool) "port" false (c Deny [ port ] "b.example.com");
        Alcotest.(check bool)
          "disabled" false
          (c Deny
             [ service ~enabled:false "off" "api.example.com" ]
             "api.example.com");
        Alcotest.(check bool) "passthrough" true (c Passthrough [] "evil.test"));
    Alcotest.test_case "names for substitutions" `Quick (fun () ->
        let make ?(headers = []) ?(params = []) () =
          Service.make ~name:"svc" ~host:"api.example.com" ~auth:No_auth
            ~substitution_headers:headers ~substitution_query_params:params ()
        in
        Alcotest.(check bool)
          "valid" false
          (is_error
             (make
                ~headers:[ "Authorization"; "X-Api-Key" ]
                ~params:[ "key"; "api_key" ] ()));
        Alcotest.(check bool)
          "header twice" true
          (is_error (make ~headers:[ "X-Key"; "x-key" ] ()));
        Alcotest.(check bool)
          "header with a space" true
          (is_error (make ~headers:[ "X Key" ] ()));
        Alcotest.(check bool)
          "empty header" true
          (is_error (make ~headers:[ "" ] ()));
        Alcotest.(check bool)
          "parameter with =" true
          (is_error (make ~params:[ "a=b" ] ()));
        Alcotest.(check bool)
          "parameter with ;" true
          (is_error (make ~params:[ "a;b" ] ()));
        Alcotest.(check bool)
          "parameter twice" true
          (is_error (make ~params:[ "k"; "k" ] ()));
        Alcotest.(check bool)
          "parameters are case-sensitive" false
          (is_error (make ~params:[ "k"; "K" ] ())));
    Alcotest.test_case "keys" `Quick (fun () ->
        let s =
          ok
            (Service.make ~name:"svc" ~host:"api.example.com"
               ~auth:(Basic { username = "USER"; password = Some "PASS" })
               ~substitutions:[ sub "TOKEN" "__t__"; sub "USER" "__u__" ]
               ())
        in
        Alcotest.(check (list string))
          "keys"
          [ "USER"; "PASS"; "TOKEN" ]
          (Service.keys s));
  ]

(* Properties *)

let gen_service_in prefixes =
  let open QCheck2.Gen in
  let* host =
    oneof_list
      [ "a.example.com"; "b.example.com"; "*.example.com"; "evil.test" ]
  in
  let* port = option (oneof_list [ 443; 8443 ]) in
  let* path_prefix = option (oneof_list prefixes) in
  let* enabled = bool in
  let* n = int_range 0 999 in
  return (service ?port ?path_prefix ~enabled (Printf.sprintf "s-%03d" n) host)

let prefixes = [ "/"; "/api/"; "/api/v1/"; "/apix" ]
let gen_service = gen_service_in prefixes

let gen_request =
  let open QCheck2.Gen in
  let* host =
    oneof_list
      [ "a.example.com"; "b.example.com"; "c.d.example.com"; "evil.test" ]
  in
  let* port = oneof_list [ 443; 8443 ] in
  let* path =
    oneof_list
      [
        "/";
        "/api/";
        "/api/v1/x";
        "/apix";
        "/other";
        "/api/../other";
        "/api/%2e%2e/other";
        "/api/./v1/x";
        "//api/";
        "/api//v1/x";
      ]
  in
  let path = Path.normalize path in
  return (request ~port ~path host)

(* Prefixes and paths with %2F and %5C next to /. /api/%2F is read as /api/. *)
let encoded_prefixes =
  [ "/api%2F"; "/api%2Fv1/"; "/api%5Cv1%2F"; "/%2F"; "/api/%2F"; "/api/%5C" ]
  @ prefixes

let gen_encoded_request =
  let open QCheck2.Gen in
  let* r = gen_request in
  let* segments =
    list_size (int_range 1 4)
      (pair
         (oneof_list [ "/"; "%2F"; "%5C"; "%2F%2F" ])
         (oneof_list [ "api"; "v1"; "apix"; "x" ]))
  in
  let path = String.concat "" (List.map (fun (sep, s) -> sep ^ s) segments) in
  let path = if path.[0] = '/' then path else "/" ^ path in
  return { r with Service.path }

(* Requests to the prefixes of [encoded_prefixes], in every form. *)
let encoded_requests =
  let ( let* ) l f = List.concat_map f l in
  let separators = [ "/"; "%2F"; "%5C" ] in
  let* host = [ "a.example.com"; "b.example.com" ] in
  let* first = [ "/"; "/%2F" ] in
  let* rest =
    "x" :: "apix"
    ::
    (let* sep = separators @ [ "/%2F"; "/%5C" ] in
     ("api" ^ sep ^ "x")
     :: List.map (fun last -> "api" ^ sep ^ "v1" ^ last ^ "x") separators)
  in
  [ request ~path:(first ^ rest) host ]

let passes policy services r =
  match Decision.decide policy services r with
  | Use _ | Forward_unmatched -> true
  | _ -> false

(* The services after approving [proposed], on any port. Approving keeps a
   service enabled or disabled. *)
let approved existing proposed =
  let find (s : Service.t) =
    List.find_opt (fun (e : Service.t) -> e.name = s.name)
  in
  List.filter (fun s -> find s proposed = None) existing
  @ List.map
      (fun (s : Service.t) ->
        let enabled =
          match find s existing with Some e -> e.enabled | None -> true
        in
        service ~enabled ?path_prefix:s.rule.path_prefix s.name
          (Host_pattern.to_string s.rule.host))
      proposed

(* Whether [d], disabled, refuses it next to the enabled services for it. *)
let refuses d services r =
  not
    (passes Passthrough
       (d
       :: List.filter
            (fun (e : Service.t) -> e.enabled && Service.matches e r)
            services)
       r)

(* Whether a request that [d] refuses [before] passes [after]. *)
let opens policy before after d =
  List.exists
    (fun r ->
      refuses d before r
      && (not (passes policy before r))
      && passes policy after r)
    encoded_requests

(* The services that a proposal's warnings (f) name. *)
let disabled_named warnings =
  List.concat_map snd warnings
  |> List.concat_map (function Proposal_check.Opens_disabled l -> l | _ -> [])

(* Saving refuses a service with the same rule as an existing one. *)
let saved services =
  List.fold_left
    (fun acc s ->
      if List.exists (Service.same_rule s) acc then acc else acc @ [ s ])
    [] services

let properties =
  List.map QCheck_alcotest.to_alcotest
    [
      QCheck2.Test.make ~name:"saved services never match ambiguously"
        ~count:2000
        QCheck2.Gen.(pair (list_size (int_range 0 8) gen_service) gen_request)
        (fun (services, r) ->
          List.length (Decision.select (saved services) r) <= 1);
      QCheck2.Test.make
        ~name:"a used service is enabled, matches and is the most specific"
        ~count:2000
        QCheck2.Gen.(pair (list_size (int_range 0 8) gen_service) gen_request)
        (fun (services, r) ->
          let services = saved services in
          match Decision.decide Deny services r with
          | Use s ->
              s.enabled && Service.matches s r
              && List.for_all
                   (fun t ->
                     (not (Service.matches t r))
                     || Service.compare_specificity t s <= 0)
                   services
          | Host_not_allowed ->
              not (List.exists (fun s -> Service.matches s r) services)
          | Forward_unmatched -> false
          | Service_disabled s -> not s.enabled
          | Invalid_path _ -> is_error (Path.check r.path)
          | Ambiguous _ -> false);
      QCheck2.Test.make
        ~name:"credentials go only to paths without dot or empty segments"
        ~count:2000
        QCheck2.Gen.(
          pair
            (list_size (int_range 0 8) gen_service)
            (pair gen_request
               (list_size (int_range 0 5)
                  (oneof_list
                     [ "api"; "v1"; "x"; ""; "."; ".."; "%2e%2E"; "..;"; ".;x" ]))))
        (fun (services, (r, segments)) ->
          let path = Path.normalize ("/" ^ String.concat "/" segments) in
          let r = { r with Service.path } in
          let segment_ok s =
            match List.hd (String.split_on_char ';' (Path.normalize s)) with
            | "." | ".." -> false
            | _ -> true
          in
          let inner = match List.rev segments with [] -> [] | _ :: l -> l in
          match Decision.decide Passthrough (saved services) r with
          | Use _ | Forward_unmatched | Service_disabled _ ->
              List.for_all segment_ok segments && not (List.mem "" inner)
          | Invalid_path _ | Host_not_allowed | Ambiguous _ -> true);
      QCheck2.Test.make
        ~name:
          "with slashes, no other service is more specific than the one used"
        ~count:5000
        QCheck2.Gen.(
          pair
            (list_size (int_range 0 8) (gen_service_in encoded_prefixes))
            gen_encoded_request)
        (fun (services, r) ->
          let services = saved services in
          QCheck2.assume (Result.is_ok (Path.check r.path));
          let read = { r with path = Path.with_slashes r.path } in
          (* The prefix of a disabled service is read with slashes too. *)
          let others =
            List.filter
              (fun (s : Service.t) ->
                Service.matches
                  (if s.enabled then s else Service.with_slashes s)
                  read)
              services
          in
          match Decision.decide Passthrough services r with
          | Use s ->
              List.for_all (fun t -> Service.compare_decoded t s <= 0) others
          | Forward_unmatched -> others = []
          | Service_disabled s -> not s.enabled
          | Invalid_path _ ->
              List.exists
                (fun (s : Service.t) -> r.path <> read.path || not s.enabled)
                others
          | Host_not_allowed | Ambiguous _ -> false);
      QCheck2.Test.make
        ~name:"a proposal names the disabled services that it opens" ~count:5000
        QCheck2.Gen.(
          let prefix = oneof_list encoded_prefixes in
          quad
            (pair
               (oneof_list Decision.[ Deny; Passthrough ])
               (oneof_list [ "a.example.com"; "*.example.com" ]))
            (pair (option prefix) (option prefix))
            (option (pair bool prefix))
            prefix)
        (fun ((policy, host), (wide, off), current, proposed) ->
          let all f o = Option.to_list (Option.map f o) in
          let s enabled name path_prefix =
            service ~enabled ~path_prefix name host
          in
          let existing =
            saved
              (all (fun (enabled, p) -> s enabled "new" p) current
              @ all (s true "wide") wide
              @ all (s false "off") off)
          and proposed =
            [ service ~path_prefix:proposed "new" "a.example.com" ]
          in
          let after = approved existing proposed in
          let itself =
            List.find (fun (s : Service.t) -> s.name = "new") after
          in
          let named =
            disabled_named
              (Proposal_check.warnings ~policy ~existing ~keys:[] proposed)
          in
          (* The service itself, disabled, may leave requests to no service,
             which the policy deny refuses. *)
          let leaves d =
            List.exists
              (fun r -> refuses d existing r && not (refuses itself after r))
              encoded_requests
          in
          saved after <> after
          || List.for_all
               (fun (d : Service.t) ->
                 List.mem d.name named
                 = ((not d.enabled)
                   &&
                   if d.name = "new" then leaves d
                   else opens policy existing after d))
               existing);
      QCheck2.Test.make
        ~name:"a proposal of two services names the disabled ones that it opens"
        ~count:5000
        QCheck2.Gen.(
          let place_in prefixes =
            pair
              (oneof_list [ "a.example.com"; "*.example.com" ])
              (oneof_list prefixes)
          in
          let place = place_in encoded_prefixes in
          quad
            (oneof_list Decision.[ Deny; Passthrough ])
            (triple (option place) (option place) (option place))
            (* Often the widest path, which loses to the other services. *)
            (oneof [ place; place_in [ "/" ] ])
            (option (pair (oneof_list [ "live"; "off-2"; "new" ]) place)))
        (fun (policy, (live, off_1, off_2), proposed, other) ->
          let s ?(enabled = true) name (host, path_prefix) =
            service ~enabled ~path_prefix name host
          in
          let all f o = Option.to_list (Option.map f o) in
          let existing =
            saved
              (all (s "live") live
              @ all (s ~enabled:false "off-1") off_1
              @ all (s ~enabled:false "off-2") off_2)
          in
          let proposed =
            s "off-1" proposed :: all (fun (name, place) -> s name place) other
          in
          let after = approved existing proposed in
          let named =
            disabled_named
              (Proposal_check.warnings ~policy ~existing ~keys:[] proposed)
          in
          saved after <> after
          || List.for_all
               (fun (d : Service.t) ->
                 d.enabled
                 || (not (opens policy existing after d))
                 || List.mem d.name named)
               existing);
      QCheck2.Test.make ~name:"normalizing a path twice changes nothing"
        ~count:5000
        QCheck2.Gen.(
          string_size
            ~gen:(oneof_list (String.to_seq "%/.2457aAeEzZ" |> List.of_seq))
            (int_range 0 16))
        (fun p ->
          let n = Path.normalize p in
          Path.normalize n = n && Path.well_formed n = Path.well_formed p);
      QCheck2.Test.make ~name:"a valid prefix is stored as it is read"
        ~count:5000
        QCheck2.Gen.(
          map (( ^ ) "/")
            (string_size
               ~gen:(oneof_list (String.to_seq "%/.2457aAeEzZ" |> List.of_seq))
               (int_range 0 16)))
        (fun p ->
          match Path.validate_prefix p with
          | Ok q -> Path.validate_prefix q = Ok q && Path.is_valid_prefix q
          | Error _ -> true);
      QCheck2.Test.make
        ~name:"encoded values contain only unreserved characters and %"
        ~count:1000 QCheck2.Gen.string (fun v ->
          String.for_all
            (fun c ->
              (c >= 'A' && c <= 'Z')
              || (c >= 'a' && c <= 'z')
              || (c >= '0' && c <= '9')
              || String.contains "-._~%" c)
            (Substitution.percent_encode v));
      QCheck2.Test.make
        ~name:"JSON-escaped values have no raw quote, backslash or control"
        ~count:1000 QCheck2.Gen.string (fun v ->
          let e = Substitution.json_escape v in
          let n = String.length e in
          let rec ok i =
            i >= n
            ||
            match e.[i] with
            | '\\' -> i + 1 < n && ok (i + 2)
            | '"' -> false
            | c when Char.code c < 0x20 -> false
            | _ -> ok (i + 1)
          in
          ok 0);
    ]

let proxy_env_tests =
  [
    Alcotest.test_case "export lines" `Quick (fun () ->
        let lines =
          Proxy_env.export_lines
            (Proxy_env.vars ~proxy_url:"http://ks_sess_x:prod@127.0.0.1:14322"
               ~ca_file:"/tmp/it's ca.pem" ())
        in
        List.iter
          (fun l ->
            if not (List.mem l lines) then Alcotest.failf "no line %S" l)
          [
            "export HTTPS_PROXY=http://ks_sess_x:prod@127.0.0.1:14322";
            "export no_proxy=localhost,127.0.0.1,::1";
            "export SSL_CERT_FILE='/tmp/it'\\''s ca.pem'";
            "export NODE_USE_ENV_PROXY=1";
          ];
        Alcotest.(check (list string))
          "empty" [ "export A=''" ]
          (Proxy_env.export_lines [ ("A", "") ]));
    Alcotest.test_case "hosts that skip the proxy" `Quick (fun () ->
        let no_proxy hosts =
          let vars =
            Proxy_env.vars ~no_proxy:hosts ~proxy_url:"http://p" ~ca_file:"c" ()
          in
          let v = List.assoc "NO_PROXY" vars in
          Alcotest.(check string) "no_proxy" v (List.assoc "no_proxy" vars);
          v
        in
        List.iter
          (fun (name, hosts, expected) ->
            Alcotest.(check string) name expected (no_proxy hosts))
          [
            ("none", [], "localhost,127.0.0.1,::1");
            ("a name", [ "keystile" ], "localhost,127.0.0.1,::1,keystile");
            ( "IPv4",
              [ "192.168.11.22" ],
              "localhost,127.0.0.1,::1,192.168.11.22" );
            ("IPv6", [ "[fd00::1]" ], "localhost,127.0.0.1,::1,fd00::1");
            ( "IPv6 without brackets",
              [ "fd00::1" ],
              "localhost,127.0.0.1,::1,fd00::1" );
            ("loopback", [ "127.0.0.1" ], "localhost,127.0.0.1,::1");
            ("IPv6 loopback", [ "[::1]" ], "localhost,127.0.0.1,::1");
            ("localhost", [ "localhost" ], "localhost,127.0.0.1,::1");
            ( "twice",
              [ "keystile"; "keystile" ],
              "localhost,127.0.0.1,::1,keystile" );
            ("empty", [ "" ], "localhost,127.0.0.1,::1");
          ]);
  ]

(* What a person confirms before approving a proposal *)

let warning_kinds ?(policy = Decision.Deny) ?(keys = [ "TOKEN" ]) existing s =
  List.map
    (function
      | Proposal_check.New_host _ -> "a"
      | Covers _ -> "b"
      | Moves _ -> "c"
      | Opens_without_auth -> "d"
      | Sends_differently _ -> "e"
      | Opens_disabled _ -> "f")
    (List.concat_map snd
       (Proposal_check.warnings ~policy ~existing ~keys [ s ]))

let proposal_check_tests =
  let gh = service "ghx" "api.github.com" in
  let check what expected got =
    Alcotest.(check (list string)) what expected got
  in
  [
    Alcotest.test_case "(a) an existing credential to a new host" `Quick
      (fun () ->
        check "new host" [ "a" ]
          (warning_kinds [ gh ] (service "xyz" "evil.example"));
        check "a host that gets it already, under a service's path" [ "b" ]
          (warning_kinds [ gh ]
             (service "xyz" "api.github.com" ~path_prefix:"/x"));
        check "a new credential" []
          (warning_kinds ~keys:[] [] (service "xyz" "evil.example"));
        match
          Proposal_check.warnings ~policy:Deny ~existing:[ gh ]
            ~keys:[ "TOKEN" ]
            [ service "xyz" "evil.example" ]
        with
        | [
         ( _,
           [
             New_host { key = "TOKEN"; used_by = [ ("ghx", "api.github.com") ] };
           ] );
        ] ->
            ()
        | _ -> Alcotest.fail "who uses it");
    Alcotest.test_case "(a) the same host on another port or a wider path"
      `Quick (fun () ->
        let repos = service "repos" "api.github.com" ~path_prefix:"/repos" in
        check "port 80" [ "a" ]
          (warning_kinds [ gh ] (service "plain" "api.github.com" ~port:80));
        let four = service "four" "api.github.com" ~port:443 in
        check "port 443 is where no port goes" [ "b" ]
          (warning_kinds [ gh ] four);
        check "and the other way" []
          (warning_kinds [ four ] (service "none" "api.github.com"));
        check "a wider path" [ "a" ]
          (warning_kinds [ repos ] (service "all" "api.github.com"));
        check "a path inside: covered, not new" [ "b" ]
          (warning_kinds [ repos ]
             (service "issues" "api.github.com" ~path_prefix:"/repos/x"));
        check "the same rule" []
          (warning_kinds [ repos ]
             (service "repos" "api.github.com" ~path_prefix:"/repos")));
    Alcotest.test_case "(b) a more specific rule over a service" `Quick
      (fun () ->
        check "a path under it" [ "b" ]
          (warning_kinds [ gh ]
             (service "repos" "api.github.com" ~path_prefix:"/repos"));
        check "a host under a wildcard" [ "b" ]
          (warning_kinds
             [ service "all" "*.example.com" ]
             (service "one-host" "api.example.com"));
        check "another port of the same host, not covered" [ "a" ]
          (warning_kinds [ gh ] (service "port" "api.github.com" ~port:8443));
        check "less specific, and a wider path for TOKEN" [ "a" ]
          (warning_kinds
             [ service "repos" "api.github.com" ~path_prefix:"/repos" ]
             (service "all" "api.github.com")));
    Alcotest.test_case "(c) a service moved to another host or port" `Quick
      (fun () ->
        check "host" [ "a"; "c" ]
          (warning_kinds [ gh ] (service "ghx" "github.example"));
        check "port" [ "a"; "c" ]
          (warning_kinds [ gh ] (service "ghx" "api.github.com" ~port:8443));
        let four = service "ghx" "api.github.com" ~port:443 in
        check "port 443 added" [ "c" ] (warning_kinds [ gh ] four);
        check "port 443 removed" [ "c" ] (warning_kinds [ four ] gh);
        check "path only" []
          (warning_kinds [ gh ]
             (service "ghx" "api.github.com" ~path_prefix:"/v3")));
    Alcotest.test_case "(d) no auth through a deny vault" `Quick (fun () ->
        let open_ = service "open" "status.example.com" ~auth:Auth.No_auth in
        check "deny" [ "d" ] (warning_kinds [] open_);
        check "passthrough" [] (warning_kinds ~policy:Passthrough [] open_);
        let literal =
          service "literal" "status.example.com"
            ~auth:(Auth.Headers [ ("X-Team", ok (Template.parse "core")) ])
        in
        check "literal headers only" [ "d" ] (warning_kinds [] literal));
    Alcotest.test_case "(e) an existing credential sent differently" `Quick
      (fun () ->
        let api_key header =
          Auth.Api_key { key = "TOKEN"; header; prefix = "" }
        in
        let named = service "named" "api.example.com" ~auth:(api_key "X-Key") in
        check "another header name" [ "e" ]
          (warning_kinds [ named ]
             (service "named" "api.example.com" ~auth:(api_key "X-Other")));
        check "Bearer to an API key" [ "e" ]
          (warning_kinds [ gh ]
             (service "ghx" "api.github.com" ~auth:(api_key "X-Key")));
        check "the same auth" [] (warning_kinds [ gh ] gh);
        check "a new credential only" []
          (warning_kinds ~keys:[] [ gh ]
             (service "ghx" "api.github.com"
                ~auth:(Auth.Bearer { token = "OTHER" }))));
    Alcotest.test_case "(f) requests that a disabled service refuses" `Quick
      (fun () ->
        let s ?enabled ?port ?(host = "api.example.com") name path_prefix =
          service ?enabled ?port name host ~path_prefix
        in
        let off = s ~enabled:false in
        List.iter
          (fun policy ->
            let open_all what names existing proposed =
              check what names
                (disabled_named
                   (Proposal_check.warnings ~policy ~existing ~keys:[] proposed))
            in
            let opens what names existing proposed =
              open_all what names existing [ proposed ]
            in
            List.iter
              (fun (disabled, proposed) ->
                let what = proposed ^ " next to " ^ disabled in
                let proposed = s "new" proposed in
                opens what [ "off" ] [ off "off" disabled ] proposed;
                opens (what ^ " and /") [ "off" ]
                  [ s "root" "/"; off "off" disabled ]
                  proposed;
                opens (what ^ ", enabled") [] [ s "enabled" disabled ] proposed)
              [
                ("/admin/", "/admin%2F");
                ("/admin/", "/admin/x/");
                ("/@scope%2F", "/@scope/");
                ("/@scope/", "/%40scope/");
                ("/a%2Fb/", "/a/b/c/");
              ];
            opens "two" [ "one"; "two" ]
              [ off "one" "/admin/"; off "two" "/admin%5C" ]
              (s "new" "/admin%2F");
            opens "a wider path, which leaves it disabled" []
              [ off "off" "/a%2Fb/" ]
              (s "new" "/a/");
            opens "a wider path of a host under a wildcard" [ "off" ]
              [ off ~host:"*.example.com" "off" "/a%2Fb/" ]
              (s "new" "/a/");
            opens "what an enabled service takes already" []
              [ s "new" "/@scope/"; off "off" "/@scope%2F" ]
              (s "new" "/@scope/");
            (* A disabled service stays disabled. It opens what it leaves, and
               nothing of the others. *)
            let moved what names before proposed =
              opens what names
                [ s "root" "/"; off "off" "/@scope%2F"; before ]
                proposed
            in
            let before = off "new" "/a%2Fb/" in
            moved "another path" [ "new" ] before (s "new" "/@scope/");
            moved "a path in its own" [ "new" ] before (s "new" "/a/b/c/");
            moved "another host" [ "new" ] before
              (s ~host:"b.example.com" "new" "/a%2Fb/");
            moved "another port" [ "new" ] before (s ~port:8443 "new" "/a%2Fb/");
            moved "the same path" [] before (s "new" "/a%2Fb/");
            moved "the same path with /" [] before (s "new" "/a/b/");
            moved "a wider path" [] before (s "new" "/a/");
            moved "a wider path, over another" [] (off "new" "/@scope/x/")
              (s "new" "/@scope/");
            (* A wider rule is less specific, and may lose to an enabled service
               that its old one won against. *)
            let wider = s "off" "/" and before = off "off" "/api/admin/" in
            opens "a wider path, under an enabled service" [ "off" ]
              [ before; s "live" "/api/" ]
              wider;
            opens "a wider path, under the same one with %2F" [ "off" ]
              [ off "off" "/api%2Fadmin/"; s "live" "/api%2F" ]
              wider;
            opens "a wider host, under an enabled service" [ "off" ]
              [ off "off" "/api/"; s "live" "/" ]
              (s ~host:"*.example.com" "off" "/");
            opens "a wider path, over an enabled service" []
              [ before; s "live" "/" ]
              (s "off" "/api/");
            opens "a wider path, next to another one" []
              [ before; s "live" "/v1/" ]
              wider;
            opens "a wider path, over one that won before" []
              [ before; s "live" "/api/admin/x/" ]
              wider;
            opens "a wider path, under a disabled service" []
              [ before; off "other" "/api/" ]
              wider;
            (* As it is written, /%2F is more specific than /. *)
            let live = s "live" "/" and encoded = off "off" "/%2F" in
            opens "without its path, next to /" [ "off" ] [ live; encoded ]
              (service "off" "api.example.com");
            opens "with %5C for %2F, next to /" [ "off" ] [ live; encoded ]
              (s "off" "/%5C");
            opens "a path in /%2F, next to /" [ "off" ] [ live; encoded ]
              (s "new" "/%2Fetc/");
            opens "a path not in /%2F, next to /" [] [ live; encoded ]
              (s "new" "/etc/");
            opens "the same paths" [] [ live; encoded ] live;
            opens "the same paths, disabled" [] [ live; encoded ]
              (s "off" "/%2F");
            (* The other services are as they will be after the approval. *)
            open_all "a wider path and a new service" [ "off" ] [ before ]
              [ wider; s "new" "/api/" ];
            open_all "a new service and a wider path" [ "off" ] [ before ]
              [ s "new" "/api/"; wider ];
            open_all "a wider path and a service moved under it" [ "off" ]
              [ before; s "live" "/v1/" ]
              [ wider; s "live" "/api/" ];
            open_all "a wider path and a service moved away" []
              [ before; s "live" "/api/" ]
              [ wider; s "live" "/v1/" ];
            open_all "a wider path and a disabled service moved under it"
              [ "other" ]
              [ before; off "other" "/v1/" ]
              [ wider; s "other" "/api/" ])
          Decision.[ Deny; Passthrough ]);
    Alcotest.test_case "the registrable domain" `Quick (fun () ->
        let split = Proposal_check.split_registrable in
        let pair = Alcotest.(pair string string) in
        Alcotest.check pair "plain" ("api.", "example.com")
          (split "api.example.com");
        Alcotest.check pair "a country's second level" ("api.", "example.co.uk")
          (split "api.example.co.uk");
        Alcotest.check pair "three labels" ("", "example.co.jp")
          (split "example.co.jp");
        Alcotest.check pair "punycode stays"
          ("api.", "xn--bcher-kva.example")
          (split "api.xn--bcher-kva.example");
        Alcotest.check pair "wildcard" ("*.", "example.com")
          (split "*.example.com");
        Alcotest.check pair "an address" ("", "192.0.2.1") (split "192.0.2.1"));
  ]

let request_syntax_tests =
  let ok what r = Alcotest.(check bool) what true (Result.is_ok r) in
  let bad what r = Alcotest.(check bool) what true (Result.is_error r) in
  [
    Alcotest.test_case "methods" `Quick (fun () ->
        List.iter
          (fun m -> ok m (Request_syntax.check_method m))
          [ "GET"; "PATCH"; "M-SEARCH"; "x!#$%&'*+.^_`|~" ];
        List.iter
          (fun m -> bad (String.escaped m) (Request_syntax.check_method m))
          [ ""; "GET\t/a"; "GET\nX"; "GE T"; "GET:"; "G\x00"; "caf\xc3\xa9" ]);
    Alcotest.test_case "targets" `Quick (fun () ->
        List.iter
          (fun t -> ok t (Request_syntax.check_target t))
          [
            "/";
            "/a/b?c=d&e=%0A";
            "/caf\xc3\xa9";
            "/a%5Cb";
            "/a?b=\\";
            "/a%23b";
            "/a?b=#";
          ];
        List.iter
          (fun t -> bad (String.escaped t) (Request_syntax.check_target t))
          [
            "/a b";
            "/a\tb";
            "/a\nb";
            "/a\rb";
            "/a\x00";
            "/a?b=\x7f";
            "/a\\..\\b";
            "/a\\b?c";
            "/a#b";
            "/a/..#";
          ]);
    Alcotest.test_case "headers" `Quick (fun () ->
        List.iter
          (fun h -> ok (snd h) (Request_syntax.check_header h))
          [ ("X-A", "a\tb"); ("X-A", ""); ("X-A", "caf\xc3\xa9 x") ];
        List.iter
          (fun h ->
            bad
              (String.escaped (fst h ^ ": " ^ snd h))
              (Request_syntax.check_header h))
          [
            ("X-A", "a\nb");
            ("X-A", "a\rb");
            ("X-A", "a\x00b");
            ("X-A", "a\x1bb");
            ("X-A", "a\x7fb");
            ("X A", "a");
            ("X\nA", "a");
            ("", "a");
          ]);
    Alcotest.test_case "messages do not hold what was sent" `Quick (fun () ->
        match
          Request_syntax.check ~meth:"GET" ~target:"/a"
            ~headers:[ ("X-A", "secret\nX") ]
        with
        | Ok () -> Alcotest.fail "accepted"
        | Error m ->
            let has sub =
              let n = String.length m and k = String.length sub in
              let rec go i =
                i + k <= n && (String.sub m i k = sub || go (i + 1))
              in
              go 0
            in
            Alcotest.(check bool) "value" false (has "secret");
            Alcotest.(check bool) "name" true (has "X-A"));
    Alcotest.test_case "escape" `Quick (fun () ->
        Alcotest.(check string)
          "plain" "/a/b%41"
          (Request_syntax.escape "/a/b%41");
        Alcotest.(check string)
          "controls" "/a%09b%0A%20%7F%00"
          (Request_syntax.escape "/a\tb\n \x7f\x00"));
    Alcotest.test_case "printable" `Quick (fun () ->
        List.iter
          (fun (what, expected, s) ->
            Alcotest.(check string) what expected (Request_syntax.printable s);
            Alcotest.(check string)
              (what ^ ", twice") expected
              (Request_syntax.printable expected))
          [
            ("text", "the 鍵 of a/b%41", "the 鍵 of a/b%41");
            ("controls", "a%09b%0A%0D%1B[31m%7F%00", "a\tb\n\r\x1b[31m\x7f\x00");
            ("C1", "a%C2%85b%C2%9B", "a\xc2\x85b\xc2\x9b");
            ("line separators", "a%E2%80%A8b%E2%80%A9", "a\u{2028}b\u{2029}");
            ("not UTF-8", "a%FFb%E9", "a\xffb\xe9");
          ]);
  ]

let () =
  Alcotest.run "keystile.core"
    [
      ("name", name_tests);
      ("host_pattern", host_pattern_tests);
      ("path", path_tests);
      ("request_syntax", request_syntax_tests);
      ("auth", auth_tests);
      ("substitution", substitution_tests);
      ("decision", decision_tests);
      ("proxy_env", proxy_env_tests);
      ("proposal_check", proposal_check_tests);
      ("properties", properties);
    ]
