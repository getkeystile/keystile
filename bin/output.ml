(* What a command prints when it ends: a line for people, or with --json one
   JSON object, {"ok": true, "data": ...} or {"ok": false, "error": ...}. The
   form is a promise to scripts and agents; see site/src/content/docs/reference/cli.md. *)

type mode = { json : bool; no_input : bool }

type error = {
  code : string;
  message : string;
  hint : string option;
  status : int option;  (** The Web API's HTTP status. *)
  exit : int;
}

(* Exit codes, as in site/src/content/docs/reference/cli.md. *)
let exit_ok = 0
let exit_failure = 1
let exit_input = 2
let exit_checks_failed = 3

(* keystile run keeps 125 to 127 for itself, as env and docker run do: the
   other codes are the command's. *)
let exit_run_failure = 125
let exit_cannot_run = 126
let exit_not_found = 127

(* The EXIT STATUS of each command's --help. cmdliner's own (123 to 125) are
   not used: keystile maps its errors to these. *)
let exits =
  Cmdliner.Cmd.Exit.
    [
      info exit_ok ~doc:"on success.";
      info exit_failure
        ~doc:
          "on a failure, such as an error from the Web API (see \
           https://getkeystile.github.io/keystile/reference/cli/).";
      info exit_input
        ~doc:"on an error on the command line, or an input that is missing.";
    ]

let doctor_exits =
  exits
  @ [ Cmdliner.Cmd.Exit.info exit_checks_failed ~doc:"when a check failed." ]

let run_exits =
  Cmdliner.Cmd.Exit.
    [
      info exit_run_failure ~doc:"on an error of keystile run itself.";
      info exit_cannot_run ~doc:"when the command cannot run.";
      info exit_not_found ~doc:"when the command is not found.";
      info 0 ~max:255 ~doc:"otherwise: the command's exit status.";
    ]

let failure ?hint ?status code message =
  { code; message; hint; status; exit = exit_failure }

(* An error that the caller fixes with other arguments or input. *)
let input_error ?hint code message =
  { code; message; hint; status = None; exit = exit_input }

let error_json e =
  let opt k f = function None -> [] | Some v -> [ (k, f v) ] in
  `Assoc
    ([ ("code", `String e.code); ("message", `String e.message) ]
    @ opt "hint" (fun h -> `String h) e.hint
    @ opt "status" (fun s -> `Int s) e.status)

let print_json oc j =
  output_string oc (Yojson.Safe.to_string j);
  output_char oc '\n';
  flush oc

let human_message e =
  match e.hint with None -> e.message | Some h -> e.message ^ "; " ^ h

(* The terminal may be gone (SIGHUP), so printing to it may fail. *)
let print_human_error e =
  try Printf.eprintf "keystile: %s\n%!" (human_message e)
  with Sys_error _ -> ()

let print_error ?(json_to = stdout) mode e =
  if mode.json then (
    print_json json_to (`Assoc [ ("ok", `Bool false); ("error", error_json e) ]);
    (* Also a line for people, unless the JSON went there already. *)
    if json_to != stderr then print_human_error e)
  else print_human_error e

(* [human] prints the result for people; with --json, [data] is printed
   instead. Returns the exit code. *)
let finish ?json_to mode = function
  | Ok (data, human) ->
      if mode.json then
        print_json stdout (`Assoc [ ("ok", `Bool true); ("data", data) ])
      else human ();
      exit_ok
  | Error e ->
      print_error ?json_to mode e;
      e.exit
