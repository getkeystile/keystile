(* HTML for the Web UI. See html.mli. *)

type attribute = { name : string; value : string option }
type attr = attribute option

type node =
  | Element of { tag : string; attrs : attr list; children : node list }
  | Void of { tag : string; attrs : attr list }
  | Text of string
  | Raw of string
  | Nodes of node list

let escape ~quotes s =
  let needs = function
    | '&' | '<' | '>' -> true
    | '"' | '\'' -> quotes
    | _ -> false
  in
  if not (String.exists needs s) then s
  else
    let b = Buffer.create (String.length s + 16) in
    String.iter
      (fun c ->
        match c with
        | '&' -> Buffer.add_string b "&amp;"
        | '<' -> Buffer.add_string b "&lt;"
        | '>' -> Buffer.add_string b "&gt;"
        | '"' when quotes -> Buffer.add_string b "&quot;"
        | '\'' when quotes -> Buffer.add_string b "&#x27;"
        | c -> Buffer.add_char b c)
      s;
    Buffer.contents b

let escape_text = escape ~quotes:false
let escape_attr = escape ~quotes:true
let txt fmt = Printf.ksprintf (fun s -> Text s) fmt
let raw s = Raw s
let null nodes = Nodes nodes
let null_ = None

let string_attr name fmt =
  Printf.ksprintf (fun v -> Some { name; value = Some v }) fmt

let bool_attr name = Some { name; value = None }

(* A URL is parsed and printed again, which percent-encodes what does not
   belong in its part (spaces, quotes, <, >, ...); its scheme is not
   checked. *)
let url_attr name fmt =
  Printf.ksprintf
    (fun v ->
      let v = if v = "" then v else Uri.to_string (Uri.of_string v) in
      Some { name; value = Some v })
    fmt

let ( +@ ) node a =
  match node with
  | Element e -> Element { e with attrs = a :: e.attrs }
  | Void e -> Void { e with attrs = a :: e.attrs }
  | n -> n

let add_attrs b attrs =
  List.iter
    (function
      | None -> ()
      | Some { name; value = None } ->
          Buffer.add_char b ' ';
          Buffer.add_string b name
      | Some { name; value = Some v } ->
          Buffer.add_char b ' ';
          Buffer.add_string b name;
          Buffer.add_string b "=\"";
          Buffer.add_string b (escape_attr v);
          Buffer.add_char b '"')
    attrs

let rec add b = function
  | Element { tag; attrs; children } ->
      Buffer.add_char b '<';
      Buffer.add_string b tag;
      add_attrs b attrs;
      Buffer.add_char b '>';
      List.iter (add b) children;
      Buffer.add_string b "</";
      Buffer.add_string b tag;
      Buffer.add_char b '>'
  | Void { tag; attrs } ->
      Buffer.add_char b '<';
      Buffer.add_string b tag;
      add_attrs b attrs;
      Buffer.add_char b '>'
  | Text s -> Buffer.add_string b (escape_text s)
  | Raw s -> Buffer.add_string b s
  | Nodes nodes -> List.iter (add b) nodes

let to_string node =
  let b = Buffer.create 16384 in
  (match node with
  | Element { tag = "html"; _ } -> Buffer.add_string b "<!DOCTYPE html>\n"
  | _ -> ());
  add b node;
  Buffer.contents b

let respond ?status ?headers node = Dream.html ?status ?headers (to_string node)

module HTML = struct
  let std tag attrs children = Element { tag; attrs; children }
  let void tag attrs = Void { tag; attrs }

  let text tag attrs fmt =
    Printf.ksprintf (fun s -> Element { tag; attrs; children = [ Text s ] }) fmt

  let a = std "a"
  let body = std "body"
  let button = std "button"
  let dd = std "dd"
  let details = std "details"
  let dialog = std "dialog"
  let div = std "div"
  let dl = std "dl"
  let dt = std "dt"
  let fieldset = std "fieldset"
  let form = std "form"
  let h1 = std "h1"
  let h2 = std "h2"
  let head = std "head"
  let header = std "header"
  let html = std "html"
  let label = std "label"
  let li = std "li"
  let main = std "main"
  let nav = std "nav"
  let p = std "p"
  let pre = std "pre"
  let select = std "select"
  let span = std "span"
  let strong = std "strong"
  let summary = std "summary"
  let table = std "table"
  let tbody = std "tbody"
  let td = std "td"
  let th = std "th"
  let thead = std "thead"
  let time = std "time"
  let tr = std "tr"
  let ul = std "ul"
  let br = void "br"
  let hr = void "hr"
  let input = void "input"
  let link = void "link"
  let meta = void "meta"
  let wbr = void "wbr"
  let option attrs = text "option" attrs
  let script attrs = text "script" attrs
  let textarea attrs = text "textarea" attrs
  let title attrs = text "title" attrs
  let int_attr name n = string_attr name "%d" n
  let action fmt = url_attr "action" fmt

  let autocomplete v =
    string_attr "autocomplete" "%s"
      (match v with
      | `current_password -> "current-password"
      | `new_password -> "new-password"
      | `off -> "off"
      | `username -> "username")

  let charset fmt = string_attr "charset" fmt
  let checked = bool_attr "checked"
  let class_ fmt = string_attr "class" fmt
  let colspan = int_attr "colspan"
  let content fmt = string_attr "content" fmt
  let datetime fmt = string_attr "datetime" fmt
  let defer = bool_attr "defer"
  let download fmt = string_attr "download" fmt
  let for_ fmt = string_attr "for" fmt
  let href fmt = url_attr "href" fmt
  let hreflang fmt = string_attr "hreflang" fmt
  let http_equiv `refresh = string_attr "http-equiv" "refresh"
  let id fmt = string_attr "id" fmt
  let inputmode `numeric = string_attr "inputmode" "numeric"
  let lang fmt = string_attr "lang" fmt
  let max fmt = string_attr "max" fmt
  let maxlength = int_attr "maxlength"

  let method_ m =
    string_attr "method" "%s"
      (match m with `GET -> "get" | `POST -> "post" | `dialog -> "dialog")

  let min fmt = string_attr "min" fmt
  let name fmt = string_attr "name" fmt
  let placeholder fmt = string_attr "placeholder" fmt
  let rel fmt = string_attr "rel" fmt
  let required = bool_attr "required"

  let role r =
    string_attr "role" "%s"
      (match r with
      | `alert -> "alert"
      | `status -> "status"
      | `switch -> "switch")

  let rows = int_attr "rows"
  let scope fmt = string_attr "scope" fmt
  let selected = bool_attr "selected"
  let spellcheck b = string_attr "spellcheck" "%b" b
  let src fmt = url_attr "src" fmt
  let step fmt = string_attr "step" fmt
  let title_ fmt = string_attr "title" fmt
  let type_ fmt = string_attr "type" fmt
  let value fmt = string_attr "value" fmt
end

module Aria = struct
  let current v =
    string_attr "aria-current" "%s"
      (match v with `page -> "page" | `true_ -> "true")

  let describedby fmt = string_attr "aria-describedby" fmt
  let hidden b = string_attr "aria-hidden" "%b" b
  let label fmt = string_attr "aria-label" fmt
  let labelledby fmt = string_attr "aria-labelledby" fmt
  let live `polite = string_attr "aria-live" "polite"
end

module Hx = struct
  let boost b = string_attr "data-hx-boost" "%b" b
  let confirm fmt = string_attr "data-hx-confirm" fmt
  let get fmt = url_attr "data-hx-get" fmt
  let headers fmt = string_attr "data-hx-headers" fmt
  let swap fmt = string_attr "data-hx-swap" fmt
  let trigger fmt = string_attr "data-hx-trigger" fmt
end
