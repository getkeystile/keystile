type part = Text of string | Ref of string
type t = part list

let parse s =
  let n = String.length s in
  let rec go i acc text =
    let flush acc =
      if Buffer.length text = 0 then acc
      else
        let t = Text (Buffer.contents text) in
        Buffer.clear text;
        t :: acc
    in
    if i >= n then Ok (List.rev (flush acc))
    else if i + 1 < n && s.[i] = '{' && s.[i + 1] = '{' then
      match String.index_from_opt s (i + 2) '}' with
      | Some j when j + 1 < n && s.[j + 1] = '}' -> (
          let key = String.trim (String.sub s (i + 2) (j - i - 2)) in
          match Name.validate_credential_key key with
          | Ok key ->
              let acc = flush acc in
              go (j + 2) (Ref key :: acc) text
          | Error e -> Error (Printf.sprintf "invalid key %S: %s" key e))
      | _ -> Error "unterminated {{"
    else (
      Buffer.add_char text s.[i];
      go (i + 1) acc text)
  in
  go 0 [] (Buffer.create n)

let keys t =
  List.fold_left
    (fun acc -> function
      | Ref k when not (List.mem k acc) -> k :: acc | _ -> acc)
    [] t
  |> List.rev

let render t value =
  String.concat "" (List.map (function Text s -> s | Ref k -> value k) t)

let to_string t =
  String.concat ""
    (List.map (function Text s -> s | Ref k -> "{{ " ^ k ^ " }}") t)
