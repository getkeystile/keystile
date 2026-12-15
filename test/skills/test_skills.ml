(* The skills in skills/, as the binary carries them. *)

let lines s = String.split_on_char '\n' s

(* The frontmatter: the lines between the first two "---". *)
let frontmatter s =
  match lines s with
  | "---" :: rest ->
      let rec take acc = function
        | "---" :: _ -> Some (List.rev acc)
        | l :: rest -> take (l :: acc) rest
        | [] -> None
      in
      take [] rest
  | _ -> None

let check_skill (name, contents) =
  Alcotest.test_case name `Quick (fun () ->
      match frontmatter contents with
      | None -> Alcotest.fail "no frontmatter"
      | Some fm ->
          Alcotest.(check (option string))
            "name is the directory"
            (Some ("name: " ^ name))
            (List.find_opt (String.starts_with ~prefix:"name:") fm);
          Alcotest.(check bool)
            "has a description" true
            (List.exists (String.starts_with ~prefix:"description:") fm);
          (* keystile skills add writes the metadata itself. *)
          Alcotest.(check bool)
            "no metadata" false
            (List.exists (String.starts_with ~prefix:"metadata:") fm);
          Alcotest.(check bool)
            "one line ends the frontmatter" true
            (String.length contents > 0
            && contents.[String.length contents - 1] = '\n'))

let contains s sub =
  let n = String.length sub in
  let rec go i =
    i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
  in
  go 0

(* Each skill opens its rules with the promise about credentials. *)
let promise =
  Alcotest.test_case "the rule about credentials comes first" `Quick (fun () ->
      List.iter
        (fun (name, rule) ->
          let contents = List.assoc name Keystile_skills.all in
          Alcotest.(check bool)
            name true
            (contains contents ("## Rules\n\n- **" ^ rule)))
        [
          ("keystile-agent", "Never read, ask for, print or store a credential.");
          ("keystile-setup", "The person enters every secret themselves.");
        ])

let () =
  Alcotest.run "keystile.skills"
    [
      ("skills", List.map check_skill Keystile_skills.all);
      ("rules", [ promise ]);
      ( "set",
        [
          Alcotest.test_case "the two skills" `Quick (fun () ->
              Alcotest.(check (list string))
                "names"
                [ "keystile-agent"; "keystile-setup" ]
                (List.map fst Keystile_skills.all));
        ] );
    ]
