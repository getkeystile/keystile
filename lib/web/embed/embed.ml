(* Prints [let <name> = "<the file's bytes>"], for a binary asset: a quoted
   string would turn its CR LF into LF. *)

let () =
  let name = Sys.argv.(1) and file = Sys.argv.(2) in
  let bytes = In_channel.with_open_bin file In_channel.input_all in
  Printf.printf "let %s = %S\n" name bytes
