(* llms.txt at the root of the repository: its form, and its links. *)

let root = "../.."
let base = "https://raw.githubusercontent.com/getkeystile/keystile/main/"
let read path = In_channel.with_open_bin path In_channel.input_all
let llms () = read (Filename.concat root "llms.txt")

(* The paths of the links to this repository, in order. *)
let paths text =
  let n = String.length base in
  let rec go i acc =
    match String.index_from_opt text i '(' with
    | None -> List.rev acc
    | Some j ->
        if j + 1 + n <= String.length text && String.sub text (j + 1) n = base
        then
          let k = String.index_from text j ')' in
          go k (String.sub text (j + 1 + n) (k - j - 1 - n) :: acc)
        else go (j + 1) acc
  in
  go 0 []

let form () =
  match String.split_on_char '\n' (llms ()) with
  | title :: "" :: summary :: _ ->
      Alcotest.(check string) "title" "# keystile" title;
      Alcotest.(check bool)
        "a summary in a blockquote" true
        (String.starts_with ~prefix:"> " summary)
  | _ -> Alcotest.fail "expected a title, a blank line and a summary"

let links () =
  List.iter
    (fun p ->
      Alcotest.(check bool) p true (Sys.file_exists (Filename.concat root p)))
    (paths (llms ()))

(* A new document or skill is listed too, and every page of each section of
   the website. *)
let complete () =
  let listed = paths (llms ()) in
  let docs =
    Sys.readdir (Filename.concat root "docs")
    |> Array.to_list
    |> List.filter (fun f -> Filename.check_suffix f ".md")
    |> List.map (fun f -> "docs/" ^ f)
  and skills =
    Sys.readdir (Filename.concat root "skills")
    |> Array.to_list
    |> List.filter (fun d ->
        Sys.file_exists (Filename.concat root ("skills/" ^ d ^ "/SKILL.md")))
    |> List.map (fun d -> "skills/" ^ d ^ "/SKILL.md")
  in
  List.iter
    (fun p -> Alcotest.(check bool) p true (List.mem p listed))
    (List.sort compare (docs @ skills));
  let pages = "site/src/content/docs/" in
  Sys.readdir (Filename.concat root pages)
  |> Array.to_list
  |> List.filter (fun d -> Sys.is_directory (Filename.concat root (pages ^ d)))
  |> List.sort compare
  |> List.iter (fun d ->
      let dir = pages ^ d ^ "/" in
      Sys.readdir (Filename.concat root dir)
      |> Array.to_list
      |> List.filter (fun f ->
          Filename.check_suffix f ".md" || Filename.check_suffix f ".mdx")
      |> List.sort compare
      |> List.iter (fun f ->
          let p = dir ^ f in
          Alcotest.(check bool) p true (List.mem p listed)))

let () =
  Alcotest.run "llms.txt"
    [
      ( "llms.txt",
        [
          Alcotest.test_case "form" `Quick form;
          Alcotest.test_case "links exist" `Quick links;
          Alcotest.test_case "every document and skill" `Quick complete;
        ] );
    ]
