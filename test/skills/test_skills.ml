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

(* The positions where sub starts in s. *)
let find_all s sub =
  let n = String.length sub in
  let rec go i acc =
    if i + n > String.length s then List.rev acc
    else if String.sub s i n = sub then go (i + 1) (i :: acc)
    else go (i + 1) acc
  in
  go 0 []

(* Links to the repository's files name the tag of the binary that carries
   the skill, so that they keep working when the files move on main. *)
let links =
  Alcotest.test_case "links name this version's tag" `Quick (fun () ->
      let tag = "v" ^ Keystile.version ^ "/" in
      let prefixes =
        [
          "github.com/getkeystile/keystile/blob/";
          "github.com/getkeystile/keystile/tree/";
          "raw.githubusercontent.com/getkeystile/keystile/";
        ]
      in
      let count =
        List.fold_left
          (fun count (name, contents) ->
            List.fold_left
              (fun count prefix ->
                List.fold_left
                  (fun count i ->
                    let at = i + String.length prefix in
                    let rest =
                      String.sub contents at (String.length contents - at)
                    in
                    Alcotest.(check bool)
                      (Printf.sprintf "%s: %s%s" name prefix
                         (List.hd (String.split_on_char ')' rest)))
                      true
                      (String.starts_with ~prefix:tag rest);
                    count + 1)
                  count (find_all contents prefix))
              count prefixes)
          0 Keystile_skills.all
      in
      Alcotest.(check bool) "some links" true (count > 0))

let () =
  Alcotest.run "keystile.skills"
    [
      ("skills", List.map check_skill Keystile_skills.all);
      ("rules", [ promise ]);
      ("links", [ links ]);
      ( "set",
        [
          Alcotest.test_case "the two skills" `Quick (fun () ->
              Alcotest.(check (list string))
                "names"
                [ "keystile-agent"; "keystile-setup" ]
                (List.map fst Keystile_skills.all));
        ] );
    ]
