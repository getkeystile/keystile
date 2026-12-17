(** The Web UI: pages rendered on the server, with htmx. See "Web UI" in
    [site/src/content/docs/how-it-works/web-ui.md]. *)

val cookie_name : string
(** [keystile_session]. *)

val lang_cookie : string
(** [keystile_lang]: the language chosen with the switch, [en] or [ja]. *)

val connect_cookie : string
(** [keystile_oauth_connect]: ties a connection of an OAuth credential to the
    browser that started it, while it is at the provider. *)

val theme_cookie : string
(** [keystile_theme]: [light] or [dark] chosen in the account menu. Without it
    the page follows the OS. *)

val css_path : string
(** Where the stylesheet is served; the name changes with its content. *)

val js_path : string
(** Where the small script is served; the name changes with its content. *)

val favicon_path : string
(** Where the icon of the tab is served; the name changes with its content. *)

val safe_next : string -> string
(** Where the language switch returns: the path given if it is a path on this
    site, else [/]. *)

val csrf_of_token : string -> string
(** The CSRF token of a UI session token. *)

val reauth_cookie : string
(** [keystile_reauth]: ties an action that the provider confirmed to the
    browser, from the provider's callback to [/reauth/finish]. *)

val reauth_lifetime : float
(** 300 seconds: how long an action waits to be confirmed. *)

val reauth_routes : string list
(** The POST routes whose actions wait until the user confirms it is them, with
    the password or a new login at the provider, each time. *)

val routes : Api.t -> Dream.route list

type need =
  | Instance of Keystile_core.Role.instance
      (** A user with this role on the instance, or a higher one. *)
  | Vault of { role : Keystile_core.Role.vault; owners : bool }
      (** A member of the vault in the path with this role or a higher one, or
          with [owners], any owner. A member with a lower role gets 403; an
          owner who is not a member, a page to join the vault (403); anyone else
          404. *)

val route_roles : (string * string * need) list
(** The pages behind the login: the method, the path as Dream takes it
    ([:param]), and who may open them. *)
