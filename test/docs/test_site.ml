(* The links of the binary and the skills to the website: each names a page of
   site/src/content/docs/, and its anchor a heading of that page. Released
   binaries and skills keep these links, so a page that moves breaks them. *)

let root = "../.."
let pages = Filename.concat root "site/src/content/docs"
let read path = In_channel.with_open_bin path In_channel.input_all

let is_path_char c =
  match c with 'a' .. 'z' | '0' .. '9' | '-' | '/' | '#' -> true | _ -> false

(* The path at [i] in [s], up to the first character that is not part of it. *)
let path_at s i =
  let j = ref i in
  while !j < String.length s && is_path_char s.[!j] do
    incr j
  done;
  String.sub s i (!j - i)

(* The positions where [sub] starts in [s]. *)
let find_all s sub =
  let n = String.length sub in
  let rec go i acc =
    if i + n > String.length s then List.rev acc
    else if String.sub s i n = sub then go (i + 1) (i :: acc)
    else go (i + 1) acc
  in
  go 0 []

let skip_blanks s i =
  let j = ref i in
  while !j < String.length s && String.contains " \n\t" s.[!j] do
    incr j
  done;
  !j

(* The paths of [Keystile.docs ^ "path"] in an OCaml source. *)
let paths_in_ocaml s =
  let name = "Keystile.docs" in
  List.filter_map
    (fun i ->
      let j = skip_blanks s (i + String.length name) in
      if j < String.length s && s.[j] = '^' then
        let k = skip_blanks s (j + 1) in
        if k < String.length s && s.[k] = '"' then Some (path_at s (k + 1))
        else None
      else None)
    (find_all s name)

(* The paths of the links to the website in a text. *)
let paths_in_text s =
  List.map
    (fun i -> path_at s (i + String.length Keystile.docs))
    (find_all s Keystile.docs)

let bin_paths () =
  let dir = Filename.concat root "bin" in
  Sys.readdir dir |> Array.to_list
  |> List.filter (fun f -> Filename.check_suffix f ".ml")
  |> List.sort compare
  |> List.concat_map (fun f ->
      List.map
        (fun p -> ("bin/" ^ f, p))
        (paths_in_ocaml (read (Filename.concat dir f))))

let skill_paths () =
  let dir = Filename.concat root "skills" in
  Sys.readdir dir |> Array.to_list |> List.sort compare
  |> List.filter_map (fun d ->
      let f = Filename.concat dir (d ^ "/SKILL.md") in
      if Sys.file_exists f then Some (d, f) else None)
  |> List.concat_map (fun (d, f) ->
      List.map
        (fun p -> ("skills/" ^ d ^ "/SKILL.md", p))
        (paths_in_text (read f)))

(* The file of the page at [path] ("deploy/network/"), if there is one. *)
let page_file path =
  let p =
    if String.ends_with ~suffix:"/" path then
      String.sub path 0 (String.length path - 1)
    else path
  in
  [ p ^ ".md"; p ^ ".mdx"; p ^ "/index.md"; p ^ "/index.mdx" ]
  |> List.map (Filename.concat pages)
  |> List.find_opt Sys.file_exists

(* The anchor that Starlight gives a heading: lower case, spaces as hyphens,
   other punctuation left out. *)
let slug heading =
  String.lowercase_ascii heading
  |> String.to_seq
  |> Seq.filter_map (function
    | ('a' .. 'z' | '0' .. '9' | '-') as c -> Some c
    | ' ' -> Some '-'
    | _ -> None)
  |> String.of_seq

let anchors file =
  read file |> String.split_on_char '\n'
  |> List.filter_map (fun line ->
      if String.starts_with ~prefix:"#" line then
        match String.index_opt line ' ' with
        | Some i ->
            Some (slug (String.sub line (i + 1) (String.length line - i - 1)))
        | None -> None
      else None)

let check (where, link) =
  let path, anchor =
    match String.index_opt link '#' with
    | Some i ->
        ( String.sub link 0 i,
          Some (String.sub link (i + 1) (String.length link - i - 1)) )
    | None -> (link, None)
  in
  let name = Printf.sprintf "%s: %s" where link in
  match page_file path with
  | None -> Alcotest.failf "%s: no page in site/src/content/docs/" name
  | Some file -> (
      match anchor with
      | None -> ()
      | Some a ->
          Alcotest.(check bool)
            (name ^ ": a heading of " ^ file)
            true
            (List.mem a (anchors file)))

let () =
  Alcotest.run "site links"
    [
      ( "links",
        [
          Alcotest.test_case "the website" `Quick (fun () ->
              Alcotest.(check string)
                "Keystile.docs" "https://getkeystile.github.io/keystile/"
                Keystile.docs);
          Alcotest.test_case "bin/" `Quick (fun () ->
              let links = bin_paths () in
              Alcotest.(check bool) "some links" true (List.length links >= 6);
              List.iter check links);
          Alcotest.test_case "skills/" `Quick (fun () ->
              let links = skill_paths () in
              Alcotest.(check bool) "some links" true (links <> []);
              List.iter check links);
        ] );
    ]
