(** HTML for the Web UI: the elements and attributes that [Ui] uses, written as
    functions, and rendered to a string with every text and attribute value
    escaped. See "Web UI" in site/src/content/docs/how-it-works/web-ui.md. *)

type attr
(** An attribute: a name and a value, or a name alone (a boolean attribute). *)

type node
(** An element, a text, a list of nodes, or HTML written by hand. *)

(** {1 Nodes} *)

val txt : ('a, unit, string, node) format4 -> 'a
(** A text, formatted as [Printf.sprintf] does, with [&], [<] and [>] escaped.
*)

val raw : string -> node
(** HTML written by hand, not escaped: only for markup that the code itself
    holds, never for a value that comes from a request or the store. *)

val null : node list -> node
(** The nodes one after another, with no element around them. *)

val ( +@ ) : node -> attr -> node
(** The element with one more attribute, before the others; any other node as it
    is. *)

val to_string : node -> string
(** The HTML of the node; an [html] element is preceded by the doctype. *)

val respond :
  ?status:Dream.status ->
  ?headers:(string * string) list ->
  node ->
  Dream.response Lwt.t
(** A [text/html] response with the node. *)

val escape_text : string -> string
(** [&], [<] and [>] as character references. *)

val escape_attr : string -> string
(** The characters of {!escape_text} and both quotes as character references,
    for a value between double quotes. *)

(** {1 Attributes} *)

val null_ : attr
(** No attribute: for one that is there only on a condition. *)

val string_attr : string -> ('a, unit, string, attr) format4 -> 'a
(** An attribute with the given name and a formatted value. *)

(** {1 Elements and attributes} *)

module HTML : sig
  type 'a to_attr := ('a, unit, string, attr) format4 -> 'a
  type std := attr list -> node list -> node
  type void := attr list -> node
  type 'a text := attr list -> ('a, unit, string, node) format4 -> 'a

  (** Elements with children. *)

  val a : std
  val body : std
  val button : std
  val dd : std
  val details : std
  val dialog : std
  val div : std
  val dl : std
  val dt : std
  val fieldset : std
  val form : std
  val h1 : std
  val h2 : std
  val head : std
  val header : std
  val html : std
  val label : std
  val li : std
  val main : std
  val nav : std
  val p : std
  val pre : std
  val select : std
  val span : std
  val strong : std
  val summary : std
  val table : std
  val tbody : std
  val td : std
  val th : std
  val thead : std
  val time : std
  val tr : std
  val ul : std

  (** Void elements. *)

  val br : void
  val hr : void
  val input : void
  val link : void
  val meta : void
  val wbr : void

  (** Elements that hold one text. [script] escapes it as any text: the UI only
      gives it an empty one. *)

  val option : 'a text
  val script : 'a text
  val textarea : 'a text
  val title : 'a text

  (** Attributes. A URL in [action], [href] or [src] (and [Hx.get]) is parsed
      with [Uri] and printed again, which percent-encodes the characters that do
      not belong where they are; its scheme is not checked, so [Ui] builds these
      URLs from its own paths. *)

  val action : 'a to_attr

  val autocomplete :
    [ `current_password | `new_password | `off | `username ] -> attr

  val charset : 'a to_attr
  val checked : attr
  val class_ : 'a to_attr
  val colspan : int -> attr
  val content : 'a to_attr
  val datetime : 'a to_attr
  val defer : attr
  val download : 'a to_attr
  val for_ : 'a to_attr
  val href : 'a to_attr
  val hreflang : 'a to_attr
  val http_equiv : [ `refresh ] -> attr
  val id : 'a to_attr
  val inputmode : [ `numeric ] -> attr
  val lang : 'a to_attr
  val max : 'a to_attr
  val maxlength : int -> attr
  val method_ : [ `GET | `POST | `dialog ] -> attr
  val min : 'a to_attr
  val name : 'a to_attr
  val placeholder : 'a to_attr
  val rel : 'a to_attr
  val required : attr
  val role : [ `alert | `status | `switch ] -> attr
  val rows : int -> attr
  val scope : 'a to_attr
  val selected : attr
  val spellcheck : bool -> attr
  val src : 'a to_attr
  val step : 'a to_attr
  val title_ : 'a to_attr
  val type_ : 'a to_attr
  val value : 'a to_attr
end

(** WAI-ARIA attributes. *)
module Aria : sig
  val current : [ `page | `true_ ] -> attr
  val describedby : ('a, unit, string, attr) format4 -> 'a
  val hidden : bool -> attr
  val label : ('a, unit, string, attr) format4 -> 'a
  val labelledby : ('a, unit, string, attr) format4 -> 'a
  val live : [ `polite ] -> attr
end

(** htmx attributes, written [data-hx-*]. *)
module Hx : sig
  val boost : bool -> attr
  val confirm : ('a, unit, string, attr) format4 -> 'a
  val get : ('a, unit, string, attr) format4 -> 'a
  val headers : ('a, unit, string, attr) format4 -> 'a
  val swap : ('a, unit, string, attr) format4 -> 'a
  val trigger : ('a, unit, string, attr) format4 -> 'a
end
