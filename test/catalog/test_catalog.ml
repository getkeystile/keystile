(* The catalog of catalog/services.json, as the binary carries it. *)

open Keystile_core
module C = Keystile_catalog

let names () = List.map (fun (e : C.entry) -> e.service.name) C.all

let the_catalog =
  Alcotest.test_case "every template is a valid service" `Quick (fun () ->
      (* [C.all] fails when an entry does not validate, so this test runs
         only when every one does. *)
      Alcotest.(check (list string))
        "the first templates"
        [
          "anthropic";
          "cloudflare";
          "gemini";
          "github";
          "gitlab";
          "groq";
          "linear";
          "mistral";
          "notion";
          "openai";
          "openrouter";
          "sentry";
          "slack";
          "stripe";
          "vercel";
        ]
        (names ());
      List.iter
        (fun (e : C.entry) ->
          let j = C.to_json e in
          let open Yojson.Safe.Util in
          Alcotest.(check string)
            "docs_url" e.docs_url
            (to_string (member "docs_url" j));
          (* What the API serves, without title and docs_url, is a service
             that the API takes. *)
          let service =
            match j with
            | `Assoc kvs ->
                `Assoc
                  (List.filter
                     (fun (k, _) -> k <> "title" && k <> "docs_url")
                     kvs)
            | j -> j
          in
          match Json.service_of_json service with
          | Ok s ->
              Alcotest.(check string) "same name" e.service.name s.name;
              Alcotest.(check bool)
                "same rule" true
                (Service.same_rule s e.service)
          | Error m -> Alcotest.failf "%s: %s" e.service.name m)
        C.all;
      Alcotest.(check bool)
        "at most the limit" true
        (List.length C.all <= C.max_entries))

let entry ?(extra = []) name =
  Printf.sprintf
    {|{"name": %S, "title": "T", "docs_url": "https://example.com/auth",
       "host": "api.example.com",
       "auth": {"type": "bearer", "token": "KEY"}%s}|}
    name
    (String.concat ""
       (List.map (fun (k, v) -> Printf.sprintf ", %S: %s" k v) extra))

let refused =
  Alcotest.test_case "the rules of the catalog" `Quick (fun () ->
      let parse l = C.parse ("[" ^ String.concat "," l ^ "]") in
      let ok what l =
        match parse l with
        | Ok _ -> ()
        | Error m -> Alcotest.failf "%s: %s" what m
      in
      let bad what l =
        match parse l with
        | Ok _ -> Alcotest.failf "%s: accepted" what
        | Error _ -> ()
      in
      ok "one" [ entry "one" ];
      bad "twice" [ entry "one"; entry "one" ];
      bad "http docs"
        [
          {|{"name": "one", "title": "T", "docs_url": "http://example.com",
             "host": "api.example.com",
             "auth": {"type": "bearer", "token": "KEY"}}|};
        ];
      bad "a port" [ entry "one" ~extra:[ ("port", "443") ] ];
      bad "no credential"
        [
          {|{"name": "one", "title": "T", "docs_url": "https://example.com",
             "host": "api.example.com", "auth": {"type": "none"}}|};
        ];
      bad "wildcard host"
        [
          {|{"name": "one", "title": "T", "docs_url": "https://example.com",
             "host": "*.example.com",
             "auth": {"type": "bearer", "token": "KEY"}}|};
        ];
      bad "substitutions"
        [
          entry "one"
            ~extra:
              [
                ("substitutions", {|[{"key": "KEY", "placeholder": "__key__"}]|});
              ];
        ];
      bad "unknown field" [ entry "one" ~extra:[ ("value", {|"secret"|}) ] ];
      bad "invalid service" [ entry "One" ];
      bad "too many"
        (List.init (C.max_entries + 1) (fun i ->
             entry (Printf.sprintf "s%02d" i))))

let () =
  Alcotest.run "keystile.catalog" [ ("catalog", [ the_catalog; refused ]) ]
