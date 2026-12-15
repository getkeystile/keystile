let () = assert (Keystile.version <> "")

(* The binary's links to the documents name its own tag, not main. *)
let () =
  assert (
    Keystile.docs
    = "https://github.com/getkeystile/keystile/blob/v" ^ Keystile.version
      ^ "/docs/")
