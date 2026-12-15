(* keystile skills add: writes the agent skills that this binary carries into
   a project, for agents that read .agents/skills/ or .claude/skills/. *)

(* The lines that keystile adds to the frontmatter of a skill it writes: the
   version, and the hash of the skill as shipped, which tells whether a
   person has changed it since. *)
let version_key = "  keystile-version: "
let hash_key = "  keystile-sha256: "
let sha256 s = Digestif.SHA256.(to_hex (digest_string s))

(* The shipped skill with the metadata after its first line ("---"). *)
let stamped contents =
  match String.index_opt contents '\n' with
  | None -> contents
  | Some i ->
      String.sub contents 0 (i + 1)
      ^ Printf.sprintf "metadata:\n%s%s\n%s%s\n" version_key Keystile.version
          hash_key (sha256 contents)
      ^ String.sub contents (i + 1) (String.length contents - i - 1)

(* Whether a file that keystile wrote is still as it wrote it: without the
   metadata, it hashes to the recorded hash. *)
let unchanged_by_people file =
  let lines = String.split_on_char '\n' file in
  let recorded =
    List.find_map
      (fun l ->
        if String.starts_with ~prefix:hash_key l then
          Some
            (String.sub l (String.length hash_key)
               (String.length l - String.length hash_key))
        else None)
      lines
  in
  match recorded with
  | None -> false
  | Some h ->
      let original =
        List.filter
          (fun l ->
            l <> "metadata:"
            && (not (String.starts_with ~prefix:version_key l))
            && not (String.starts_with ~prefix:hash_key l))
          lines
      in
      sha256 (String.concat "\n" original) = h

(* Where to write: .agents/skills always, .claude/skills when the project
   has .claude/ or Claude Code is on the PATH. *)
let directories ~dir =
  let on_path name =
    List.exists
      (fun d -> d <> "" && Sys.file_exists (Filename.concat d name))
      (String.split_on_char ':'
         (Option.value (Sys.getenv_opt "PATH") ~default:""))
  in
  let claude = Filename.concat dir ".claude" in
  Filename.concat dir (Filename.concat ".agents" "skills")
  ::
  (if Sys.file_exists claude || on_path "claude" then
     [ Filename.concat claude "skills" ]
   else [])

type action = Added | Updated | Unchanged | Modified

let action_string = function
  | Added -> "added"
  | Updated -> "updated"
  | Unchanged -> "unchanged"
  | Modified -> "modified"

let read path = In_channel.with_open_bin path In_channel.input_all

(* The first element of [path] below [dir] that is a symbolic link: writing
   through one could put a file anywhere. *)
let symlink_below ~dir path =
  let rec elements p acc =
    if String.length p <= String.length dir then acc
    else elements (Filename.dirname p) (p :: acc)
  in
  List.find_opt
    (fun p ->
      match Unix.lstat p with
      | { Unix.st_kind = Unix.S_LNK; _ } -> true
      | _ -> false
      | exception Unix.Unix_error _ -> false)
    (elements path [])

exception Stop of Output.error

let skills_named names =
  match
    List.filter (fun n -> not (List.mem_assoc n Keystile_skills.all)) names
  with
  | [] ->
      Ok
        (if names = [] then Keystile_skills.all
         else List.filter (fun (n, _) -> List.mem n names) Keystile_skills.all)
  | unknown ->
      Error
        (Output.input_error
           ~hint:
             ("the skills are "
             ^ String.concat ", " (List.map fst Keystile_skills.all))
           "usage"
           ("no such skill: " ^ String.concat ", " unknown))

let rec mkdir_p path =
  if not (Sys.file_exists path) then (
    mkdir_p (Filename.dirname path);
    Sys.mkdir path 0o755)

let plan ~dir skills dirs =
  List.concat_map
    (fun d ->
      List.map
        (fun (name, contents) ->
          let path = Filename.concat (Filename.concat d name) "SKILL.md" in
          (match symlink_below ~dir path with
          | Some link ->
              raise
                (Stop
                   (Output.failure "io_error"
                      (link ^ " is a symbolic link: not followed")))
          | None -> ());
          let next = stamped contents in
          let action =
            if not (Sys.file_exists path) then Added
            else
              let current = read path in
              if current = next then Unchanged
              else if
                (* As shipped, without metadata: a copy from the repository. *)
                current = contents || unchanged_by_people current
              then Updated
              else Modified
          in
          (name, path, next, action))
        skills)
    dirs

let add ~dir ~force ~names =
  let ( let* ) = Result.bind in
  let* skills = skills_named names in
  let dirs = directories ~dir in
  let* plan =
    match plan ~dir skills dirs with
    | plan -> Ok plan
    | exception Stop e -> Error e
    | exception Sys_error e -> Error (Output.failure "io_error" e)
  in
  let modified =
    List.filter_map
      (fun (_, path, _, a) -> if a = Modified then Some path else None)
      plan
  in
  if modified <> [] && not force then
    Error
      (Output.failure
         ~hint:"keep your changes elsewhere, or overwrite them with --force"
         "skill_modified"
         ("changed since keystile wrote it, so not replaced: "
         ^ String.concat ", " modified))
  else
    match
      List.iter
        (fun (_, path, next, action) ->
          if action <> Unchanged then (
            mkdir_p (Filename.dirname path);
            Out_channel.with_open_bin path (fun oc -> output_string oc next)))
        plan
    with
    | exception Sys_error e -> Error (Output.failure "io_error" e)
    | () ->
        let skills =
          List.map
            (fun (name, path, _, action) ->
              `Assoc
                [
                  ("name", `String name);
                  ("path", `String path);
                  ( "action",
                    `String
                      (action_string
                         (if action = Modified then Updated else action)) );
                ])
            plan
        in
        Ok
          ( `Assoc
              [
                ("version", `String Keystile.version);
                ("directories", `List (List.map (fun d -> `String d) dirs));
                ("skills", `List skills);
              ],
            fun () ->
              List.iter
                (fun (_, path, _, action) ->
                  Printf.printf "%-9s %s\n"
                    (action_string
                       (if action = Modified then Updated else action))
                    path)
                plan )
