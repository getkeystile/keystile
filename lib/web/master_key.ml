module Crypto = Keystile_crypto.Crypto
module Store = Keystile_store.Store

let min_password_length = 12

let check_password what p =
  if String.length p < min_password_length then
    Error
      (Printf.sprintf "the %s must have at least %d characters" what
         min_password_length)
  else Ok ()

let ( let*? ) p f =
  Lwt.bind p (function Ok x -> f x | Error e -> Lwt.return (Error e))

let store_r p = Lwt.map (Result.map_error Store.error_message) p

let record (w : Crypto.wrapped_dek) : Store.master_key =
  {
    kdf = "scrypt";
    kdf_params = Crypto.format_scrypt w.params;
    salt = w.salt;
    wrapped_dek = w.sealed;
  }

let create s w = store_r (Store.create_master_key s (record w))

(* The key as it is stored, and as it is read. *)
let load s =
  let*? m = store_r (Store.get_master_key s) in
  Lwt.return
    (match m with
    | None -> Error "keystile is not initialized; run keystile init"
    | Some m when m.kdf <> "scrypt" ->
        Error (Printf.sprintf "unknown key derivation function %S" m.kdf)
    | Some m -> (
        match Crypto.parse_scrypt m.kdf_params with
        | None -> Error (Printf.sprintf "invalid parameters %S" m.kdf_params)
        | Some params ->
            Ok
              ( m,
                ({ params; salt = m.salt; sealed = m.wrapped_dek }
                  : Crypto.wrapped_dek) )))

let unlock s ~master_password =
  let*? _, w = load s in
  Lwt.return (Crypto.unwrap_dek ~password:master_password w)

let wrong = "wrong master password"

let change ?scrypt s ~current ~next =
  match check_password "new master password" next with
  | Error e -> Lwt.return (Error e)
  | Ok () -> (
      let*? old, w = load s in
      match
        Crypto.rewrap_dek ?params:scrypt ~password:current ~new_password:next w
      with
      | Error e -> Lwt.return (Error e)
      | Ok w ->
          (* Changed since [load]: [current] is no longer the password. *)
          let*? replaced =
            store_r (Store.replace_master_key s ~old (record w))
          in
          Lwt.return (if replaced then Ok () else Error wrong))
