(* The Web UI: HTML rendered on the server, with htmx for deletions and the
   log. See "Web UI" in site/src/content/docs/how-it-works/web-ui.md. *)

open Lwt.Syntax
open Keystile_core
open Html
open HTML
module Store = Keystile_store.Store
module Crypto = Keystile_crypto.Crypto
module Oidc = Keystile_oidc.Oidc

type t = Api.t

let cookie_name = "keystile_session"
let session_lifetime = Ptime.Span.of_int_s (30 * 24 * 3600)
let session_idle = Ptime.Span.of_int_s (12 * 3600)

(* Assets: htmx, the style sheet, the script and the icons, embedded in the
   binary. All but htmx carry a digest of their contents in their path, so
   that browsers can keep them for good. *)

let htmx_path = "/assets/htmx-" ^ Assets.htmx_version ^ ".min.js"
let digest s = String.sub (Digest.to_hex (Digest.string s)) 0 12
let css_path = "/assets/style-" ^ digest Assets.css ^ ".css"
let js_path = "/assets/ui-" ^ digest Assets.js ^ ".js"
let favicon_path = "/assets/favicon-" ^ digest Assets.favicon ^ ".svg"

let apple_touch_icon_path =
  "/assets/apple-touch-icon-" ^ digest Assets.apple_touch_icon ^ ".png"

(* keystile's logo, docs/brand/logo.svg, inline so that it takes the page's
   --accent-fill and --text, light or dark. Its aria-label is the name of
   the link that holds it. *)
let logo = raw (String.trim Assets.logo)

(* The icons: one set of 16px strokes, in a sprite on every page. *)
let sprite =
  {|<svg class="sprite" aria-hidden="true">
<symbol id="i-vault" viewBox="0 0 16 16"><rect x="2.5" y="3" width="11" height="10" rx="1.5"/><circle cx="8" cy="8" r="2"/><path d="M8 6V5M8 11v-1"/></symbol>
<symbol id="i-service" viewBox="0 0 16 16"><path d="M2.5 5h9M9 2.5 11.5 5 9 7.5M13.5 11h-9M7 8.5 4.5 11 7 13.5"/></symbol>
<symbol id="i-key" viewBox="0 0 16 16"><circle cx="5.5" cy="10.5" r="2.5"/><path d="m7.3 8.7 5.2-5.2M10.5 5.5l1.5 1.5"/></symbol>
<symbol id="i-agent" viewBox="0 0 16 16"><rect x="2.5" y="3" width="11" height="10" rx="1.5"/><path d="m5 6.5 2 1.5-2 1.5M8.5 10H11"/></symbol>
<symbol id="i-log" viewBox="0 0 16 16"><path d="M5.5 4.5h8M5.5 8h8M5.5 11.5h8M2.5 4.5h.01M2.5 8h.01M2.5 11.5h.01"/></symbol>
<symbol id="i-sliders" viewBox="0 0 16 16"><path d="M2.5 5h6M11.5 5h2M2.5 11h2M7.5 11h6"/><circle cx="10" cy="5" r="1.5"/><circle cx="6" cy="11" r="1.5"/></symbol>
<symbol id="i-gear" viewBox="0 0 16 16"><circle cx="8" cy="8" r="2"/><path d="M8 1.75v1.5M8 12.75v1.5M1.75 8h1.5M12.75 8h1.5M3.6 3.6l1.06 1.06M11.34 11.34l1.06 1.06M3.6 12.4l1.06-1.06M11.34 4.66l1.06-1.06"/><circle cx="8" cy="8" r="4.75"/></symbol>
<symbol id="i-users" viewBox="0 0 16 16"><circle cx="6" cy="5.5" r="2.5"/><path d="M1.5 13.5c.5-2.3 2.3-3.5 4.5-3.5s4 1.2 4.5 3.5M10.5 3.2a2.5 2.5 0 0 1 0 4.6M12.2 10.3c1.2.5 2 1.6 2.3 3.2"/></symbol>
<symbol id="i-account" viewBox="0 0 16 16"><circle cx="8" cy="5.5" r="2.5"/><path d="M3 13.5c.6-2.4 2.6-3.5 5-3.5s4.4 1.1 5 3.5"/></symbol>
<symbol id="i-more" viewBox="0 0 16 16"><circle cx="3.5" cy="8" r=".75" fill="currentColor"/><circle cx="8" cy="8" r=".75" fill="currentColor"/><circle cx="12.5" cy="8" r=".75" fill="currentColor"/></symbol>
<symbol id="i-copy" viewBox="0 0 16 16"><rect x="5.5" y="5.5" width="8" height="8" rx="1.5"/><path d="M10.5 5.5v-2a1 1 0 0 0-1-1h-6a1 1 0 0 0-1 1v6a1 1 0 0 0 1 1h2"/></symbol>
<symbol id="i-check" viewBox="0 0 16 16"><path d="m3 8.5 3 3 7-7"/></symbol>
<symbol id="i-close" viewBox="0 0 16 16"><path d="m4 4 8 8M12 4l-8 8"/></symbol>
<symbol id="i-menu" viewBox="0 0 16 16"><path d="M2.5 4.5h11M2.5 8h11M2.5 11.5h11"/></symbol>
<symbol id="i-inbox" viewBox="0 0 16 16"><path d="M2.5 9.5h3l1 2h3l1-2h3"/><path d="M4 3.5h8l1.5 6v3a1 1 0 0 1-1 1h-9a1 1 0 0 1-1-1v-3z"/></symbol>
<symbol id="i-updown" viewBox="0 0 16 16"><path d="m5.5 6 2.5-2.5L10.5 6M5.5 10l2.5 2.5 2.5-2.5"/></symbol>
</svg>|}

let icon ?(cls = "icon") name =
  raw
    (Printf.sprintf
       "<svg class=\"%s\" aria-hidden=\"true\"><use href=\"#i-%s\"/></svg>"
       (escape_attr cls) (escape_attr name))

let data n = string_attr ("data-" ^ n)

(* Sessions and CSRF *)

let user_field : Store.user Dream.field = Dream.new_field ~name:"ui-user" ()
let token_field : string Dream.field = Dream.new_field ~name:"ui-token" ()
let current_user req = Option.get (Dream.field req user_field)

(* The language of the page, set by [with_prefs] on every UI route. *)
let lang_field : I18n.lang Dream.field = Dream.new_field ~name:"ui-lang" ()
let lang_of req = Option.value (Dream.field req lang_field) ~default:I18n.En
let msgs req = I18n.messages (lang_of req)

(* The theme: the OS's unless one was chosen in the account menu. *)
type theme = Auto | Light | Dark

let themes = [ Auto; Light; Dark ]
let theme_code = function Auto -> "auto" | Light -> "light" | Dark -> "dark"
let theme_of_code s = List.find_opt (fun th -> theme_code th = s) themes
let theme_field : theme Dream.field = Dream.new_field ~name:"ui-theme" ()
let theme_of req = Option.value (Dream.field req theme_field) ~default:Auto

(* The CSRF token is derived from the session token, which only the browser
   that holds the cookie knows. The cookie is SameSite=Strict as well. *)
let csrf_of_token token = Crypto.hash_token ("keystile:csrf:" ^ token)
let csrf req = csrf_of_token (Option.get (Dream.field req token_field))

(* Set on the request that does an action once it is confirmed, which is
   made inside the server: whether the browser's request was secure. *)
let secure_field : bool Dream.field = Dream.new_field ~name:"ui-secure" ()

(* Dream puts the __Host- prefix on Secure cookies, so reading, setting and
   dropping the cookie must agree on [secure]. *)
let secure (t : t) req =
  t.secure_cookies || Dream.tls req || Dream.field req secure_field = Some true

let session_token t req =
  Dream.cookie ~decrypt:false ~secure:(secure t req) req cookie_name

let set_session_cookie t req resp token =
  Dream.set_cookie ~encrypt:false ~http_only:true ~same_site:(Some `Strict)
    ~secure:(secure t req) ~path:(Some "/")
    ~max_age:(30. *. 24. *. 3600.)
    resp req cookie_name token

(* Language: a choice made in the menu, kept in a cookie, then the browser's
   Accept-Language, then English. The theme: a choice kept in a cookie, else
   the OS's. See "Web UI" in site/src/content/docs/how-it-works/web-ui.md. *)

let lang_cookie = "keystile_lang"
let theme_cookie = "keystile_theme"

let with_prefs t handler req =
  let cookie name =
    Dream.cookie ~decrypt:false ~secure:(secure t req) req name
  in
  Dream.set_field req lang_field
    (I18n.choose ~cookie:(cookie lang_cookie)
       ~accept_language:(Dream.header req "Accept-Language"));
  Dream.set_field req theme_field
    (Option.value ~default:Auto
       (Option.bind (cookie theme_cookie) theme_of_code));
  handler req

(* Where the switches return: a path on this site, never another site
   (//host or /\host, which browsers take for one) or a header with a line
   break. *)
let safe_next s =
  let n = String.length s in
  let ok =
    n > 0
    && s.[0] = '/'
    && (n = 1 || (s.[1] <> '/' && s.[1] <> '\\'))
    && String.for_all
         (fun c -> c <> '\\' && Char.code c > 0x20 && Char.code c < 0x7f)
         s
  in
  if ok then s else "/"

(* The page to come back to after switching: the page itself, or for a page
   rendered for a POST, the page whose form was sent. *)
let here_field : string Dream.field = Dream.new_field ~name:"ui-here" ()

let here req =
  match Dream.field req here_field with
  | Some h -> h
  | None -> (
      if Dream.method_ req = `GET then Dream.target req
      else
        match Dream.header req "Referer" with
        | None -> "/"
        | Some r -> (
            match String.index_from_opt r 0 ':' with
            | Some i when i + 2 < String.length r && String.sub r i 3 = "://"
              -> (
                match String.index_from_opt r (i + 3) '/' with
                | Some j -> String.sub r j (String.length r - j)
                | None -> "/")
            | _ -> "/"))

(* A value in a query: everything but letters, digits, -._~ and / is
   percent-encoded. *)
let query_value s =
  String.to_seq s
  |> Seq.map (fun c ->
      match c with
      | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~' | '/' ->
          String.make 1 c
      | c -> Printf.sprintf "%%%02X" (Char.code c))
  |> List.of_seq |> String.concat ""

(* The language and theme switches: plain links, so that they work without
   JavaScript and on the login page. Not boosted (see [display_menu]): htmx
   would leave <html lang> and <html data-theme> as they were. *)
let current_if b = if b then Aria.current `true_ else null_

let lang_links req =
  let next = query_value (safe_next (here req)) in
  List.map
    (fun l ->
      let code = I18n.code l in
      a
        [
          href "/lang/%s?next=%s" code next;
          hreflang "%s" code;
          lang "%s" code;
          current_if (l = lang_of req);
        ]
        [ txt "%s" (I18n.name l) ])
    I18n.all

let theme_links req =
  let m = msgs req in
  let next = query_value (safe_next (here req)) in
  List.map
    (fun th ->
      a
        [
          href "/theme/%s?next=%s" (theme_code th) next;
          current_if (th = theme_of req);
        ]
        [
          txt "%s"
            (match th with
            | Auto -> m.theme_auto
            | Light -> m.theme_light
            | Dark -> m.theme_dark);
        ])
    themes

(* In the account menu. *)
let switches req =
  let m = msgs req in
  (div [ class_ "menu-label" ] [ txt "%s" m.language ] :: lang_links req)
  @ hr []
    :: div [ class_ "menu-label" ] [ txt "%s" m.theme ]
    :: theme_links req

(* Under the login form, as a line of links. *)
let login_switches req =
  let m = msgs req in
  let line label_text links =
    nav
      [ Aria.label "%s" label_text ]
      (List.concat
         (List.mapi
            (fun i l ->
              if i = 0 then [ l ]
              else [ span [ class_ "sep"; Aria.hidden true ] [ txt "·" ]; l ])
            links))
  in
  div
    [ class_ "login-foot"; Hx.boost false ]
    [ line m.language (lang_links req); line m.theme (theme_links req) ]

(* Pages *)

(* Where a page sits: in a vault (on one of its pages), or in the general
   part. *)
type section = Vaults | Agents | Users | Audit | Settings | Account | Nowhere

type tab =
  | Services
  | Credentials
  | Access
  | Log
  | Members
  | Activity
  | Vault_settings
  | Proposals

(* In a vault, with the user's role there: [None] for an owner who is not a
   member, on the pages that owners see. *)
type place =
  | Outside of section
  | In_vault of {
      vault : Store.vault;
      vaults : Store.vault list;
      tab : tab;
      role : Role.vault option;
      pending : int;  (** Pending proposals, for the side bar. *)
    }

type width = Normal | Form | Narrow

let tab_path = function
  | Services -> "services"
  | Credentials -> "credentials"
  | Access -> "agents"
  | Log -> "log"
  | Members -> "members"
  | Activity -> "activity"
  | Vault_settings -> "settings"
  | Proposals -> "proposals"

let nav_link ~current path icon_name label =
  a
    [ href "%s" path; (if current then Aria.current `page else null_) ]
    [ icon icon_name; span [] [ txt "%s" label ] ]

(* The side bar: the vault's pages and the switch to another vault when the
   page is in a vault, then the general pages. *)
let sidebar (m : I18n.t) ~role place =
  let section = match place with Outside s -> s | In_vault _ -> Nowhere in
  let at_least need = Role.instance_at_least need role in
  let general =
    div
      [ class_ "nav" ]
      (List.filter_map Fun.id
         [
           Some
             (nav_link ~current:(section = Vaults) "/vaults" "vault"
                m.all_vaults);
           (if at_least Role.Member then
              Some
                (nav_link ~current:(section = Agents) "/agents" "agent" m.agents)
            else None);
           (if at_least Role.Owner then
              Some
                (nav_link ~current:(section = Users) "/users" "account" m.users)
            else None);
           (if at_least Role.Owner then
              Some (nav_link ~current:(section = Audit) "/audit" "log" m.audit)
            else None);
           (if at_least Role.Owner then
              Some
                (nav_link ~current:(section = Settings) "/settings" "gear"
                   m.settings)
            else None);
         ])
  in
  match place with
  | Outside _ -> [ general ]
  | In_vault { vault = v; vaults; tab; role = vault_role; pending } ->
      let tab_link t icon_name label =
        nav_link ~current:(t = tab)
          (Printf.sprintf "/vaults/%s/%s" v.name (tab_path t))
          icon_name label
      in
      [
        div [ class_ "side-group" ] [ txt "%s" m.vault ];
        details
          [ class_ "vault-switch" ]
          [
            summary
              [ Aria.label "%s: %s" m.vault v.name ]
              [ span [] [ txt "%s" v.name ]; icon "updown" ];
            div
              [ class_ "menu" ]
              (List.map
                 (fun (x : Store.vault) ->
                   a
                     [
                       href "/vaults/%s/%s" x.name (tab_path tab);
                       title_ "%s" x.name;
                       (if x.id = v.id then Aria.current `true_ else null_);
                     ]
                     [ span [] [ txt "%s" x.name ] ])
                 vaults
              @ [ hr []; a [ href "/vaults" ] [ txt "%s" m.all_vaults ] ]);
          ];
        div
          [ class_ "nav" ]
          [
            tab_link Services "service" m.services;
            tab_link Credentials "key" m.credentials;
            tab_link Access "users" m.access;
            tab_link Log "log" m.log;
            tab_link Members "account" m.members;
            (match vault_role with
            | Some r when Role.vault_at_least Role.Member r ->
                a
                  [
                    href "/vaults/%s/%s" v.name (tab_path Proposals);
                    (if tab = Proposals then Aria.current `page else null_);
                  ]
                  [
                    icon "inbox";
                    span [] [ txt "%s" m.proposals ];
                    (if pending = 0 then null []
                     else
                       span
                         [ class_ "badge"; Aria.hidden true ]
                         [ txt "%d" pending ]);
                    (if pending = 0 then null []
                     else
                       span
                         [ class_ "sr" ]
                         [ txt ", %s" (m.pending_count pending) ]);
                  ]
            | _ -> null []);
            (if vault_role = Some Role.Admin then
               tab_link Activity "log" m.activity
             else null []);
            (if vault_role = Some Role.Admin then
               tab_link Vault_settings "sliders" m.vault_settings
             else null []);
          ];
        div [ class_ "side-rule" ] [];
        div [ class_ "side-group" ] [ txt "%s" m.general ];
        general;
      ]

(* The menu at the top right: the account, the language, the theme and
   logging out; on the login page, only the language and the theme. Not
   boosted, for the switches (see [switches]). *)
let top_menu req ?user ~csrf_token place =
  let m = msgs req in
  match user with
  | None -> null []
  | Some (u : Store.user) ->
      details
        [ class_ "acct"; Hx.boost false ]
        [
          summary
            [
              class_ "btn-icon";
              Aria.label "%s" m.account;
              title_ "%s" m.account;
            ]
            [ icon "account" ];
          div
            [ class_ "menu" ]
            ([
               div [ class_ "who" ] [ txt "%s" u.email ];
               a
                 [
                   href "/account";
                   (if place = Outside Account then Aria.current `page
                    else null_);
                 ]
                 [ txt "%s" m.account ];
               hr [];
             ]
            @ switches req
            @ [
                hr [];
                form
                  [ method_ `POST; action "/logout" ]
                  [
                    input [ type_ "hidden"; name "csrf"; value "%s" csrf_token ];
                    button [ type_ "submit" ] [ txt "%s" m.log_out ];
                  ];
              ]);
        ]

let page req ?user ?(csrf_token = "") ?(place = Outside Nowhere)
    ?(width = Normal) title_text page_body =
  let m = msgs req in
  let theme_attr =
    match theme_of req with
    | Auto -> null_
    | th -> data "theme" "%s" (theme_code th)
  in
  let width_class =
    match width with
    | Normal -> "page"
    | Form -> "page form"
    | Narrow -> "page narrow"
  in
  let topbar ~nav_button =
    header
      [ class_ "topbar" ]
      ((if nav_button then
          [
            label
              [
                for_ "nav-open";
                class_ "btn-icon menu-btn";
                Aria.label "%s" m.menu;
                title_ "%s" m.menu;
              ]
              [ icon ~cls:"icon open" "menu"; icon ~cls:"icon close" "close" ];
          ]
        else [])
      @ [
          a [ class_ "brand"; href "/vaults" ] [ logo ];
          span [ class_ "spacer" ] [];
          top_menu req ?user ~csrf_token place;
        ])
  in
  let frame =
    match user with
    | None -> [ topbar ~nav_button:false; main [ class_ "login" ] page_body ]
    | Some (u : Store.user) ->
        [
          input [ type_ "checkbox"; id "nav-open"; Aria.label "%s" m.menu ];
          topbar ~nav_button:true;
          div
            [ class_ "frame" ]
            [
              label [ for_ "nav-open"; class_ "scrim"; Aria.hidden true ] [];
              nav
                [ class_ "sidebar"; Aria.label "%s" m.menu ]
                (sidebar m ~role:u.instance_role place);
              main
                [ class_ "main" ]
                [ div [ class_ "%s" width_class ] page_body ];
            ];
        ]
  in
  html
    [ lang "%s" (I18n.code (lang_of req)); theme_attr ]
    [
      head []
        [
          meta [ charset "utf-8" ];
          meta
            [ name "viewport"; content "width=device-width, initial-scale=1" ];
          title [] "%s · keystile" title_text;
          meta
            [
              name "htmx-config";
              content
                {|{"responseHandling":[{"code":"204","swap":false},{"code":"[2345]..","swap":true}]}|};
            ];
          link [ rel "stylesheet"; href "%s" css_path ];
          link [ rel "icon"; type_ "image/svg+xml"; href "%s" favicon_path ];
          link [ rel "apple-touch-icon"; href "%s" apple_touch_icon_path ];
          script [ src "%s" htmx_path; defer ] "";
          script [ src "%s" js_path; defer ] "";
        ];
      body
        [ Hx.headers "{\"X-CSRF-Token\": \"%s\"}" csrf_token; Hx.boost true ]
        ((raw sprite :: frame)
        @ [
            (* The confirmation before a deletion; see assets/ui.js. *)
            dialog
              [ id "confirm"; class_ "confirm"; Aria.labelledby "confirm-q" ]
              [
                form
                  [ method_ `dialog; Hx.boost false ]
                  [
                    p [ id "confirm-q"; class_ "q" ] [];
                    div
                      [ class_ "actions" ]
                      [
                        button
                          [ class_ "btn"; value "cancel" ]
                          [ txt "%s" m.cancel ];
                        button
                          [
                            class_ "btn danger-fill";
                            value "ok";
                            data "default" "%s" m.delete;
                          ]
                          [ txt "%s" m.delete ];
                      ];
                  ];
              ];
            span [ id "status"; class_ "sr"; Aria.live `polite ] [];
          ]);
    ]

(* A page rendered for a POST (a form with an error, or a token shown once)
   keeps the address of the page the form was on: htmx would otherwise show
   the address of the POST, which has no GET. *)
let render req ?(status = `OK) ?place ?width title_text page_body =
  let headers =
    if Dream.method_ req = `GET then [] else [ ("HX-Push-Url", "false") ]
  in
  respond ~status ~headers
    (page req ~user:(current_user req) ~csrf_token:(csrf req) ?place ?width
       title_text page_body)

(* Parts of pages *)

let error_box message = div [ class_ "error"; role `alert ] [ txt "%s" message ]
let error_opt = function Some e -> error_box e | None -> null []

let notice_opt = function
  | Some msg -> div [ class_ "notice"; role `status ] [ txt "%s" msg ]
  | None -> null []

(* The head of a page: where it is, the title (with a count for a list, or a
   tag), a sentence, and the page's one main action. *)
let page_head ?(ctx = []) ?count ?tag ?lede ?(extra = []) ?action title_text =
  div
    [ class_ "page-head" ]
    [
      div []
        (ctx
        @ [
            h1 []
              [
                txt "%s" title_text;
                (match count with
                | Some n -> span [ class_ "count" ] [ txt "%d" n ]
                | None -> null []);
                (match tag with
                | Some t -> span [ class_ "tag" ] [ txt "%s" t ]
                | None -> null []);
              ];
            (match lede with
            | Some l -> p [ class_ "lede" ] l
            | None -> null []);
          ]
        @ extra);
      Option.value action ~default:(null []);
    ]

(* On a narrow screen, the side bar is closed, so a vault's page says which
   vault it is in. *)
let vault_ctx (v : Store.vault) =
  span [ class_ "ctx ctx-sm" ] [ txt "%s" v.name ]

(* A box with its title in the strip on top, and a link at the end of the
   strip that is not part of the title. *)
let box ?(cls = "box") ?head ?head_action children =
  div
    [ class_ "%s" cls ]
    ((match head with
       | Some h ->
           [ div [ class_ "box-head" ] (h2 [] h :: Option.to_list head_action) ]
       | None -> [])
    @ children)

let box_body children = div [ class_ "box-body" ] children

(* The button that adds to a list, and the form it opens: the form is shown
   when the address points at it (#new), with no JavaScript, or when it was
   sent and failed, with the error. *)
let add_button ?(anchor = "new") label_text =
  a [ class_ "btn primary"; href "#%s" anchor ] [ txt "%s" label_text ]

let add_link ?(anchor = "new") label_text =
  a [ class_ "head-action"; href "#%s" anchor ] [ txt "%s" label_text ]

(* A list with nothing in it yet: what it is for, in a line. *)
let empty_state title_text hint_text =
  div
    [ class_ "empty" ]
    [ strong [] [ txt "%s" title_text ]; p [] [ txt "%s" hint_text ] ]

let mono s = span [ class_ "mono" ] [ txt "%s" s ]
let sep = span [ class_ "sep"; Aria.hidden true ] [ txt "·" ]

let csrf_input req =
  input [ type_ "hidden"; name "csrf"; value "%s" (csrf req) ]

let post_form req ?(attrs = []) ?confirm ?confirm_label path fields =
  form
    ([
       method_ `POST;
       action "%s" path;
       (match confirm with Some c -> Hx.confirm "%s" c | None -> null_);
       (match confirm_label with
       | Some l -> data "confirm-label" "%s" l
       | None -> null_);
     ]
    @ attrs)
    (csrf_input req :: fields)

(* The menu at the end of a row: [⋯], with links and POST forms. [of_] is the
   row it is for, as a screen reader says it. *)
let row_menu (m : I18n.t) ?of_ items =
  td
    [ class_ "col-menu" ]
    [
      details
        [ class_ "rowmenu" ]
        [
          summary
            [
              class_ "btn-icon";
              (match of_ with
              | Some row -> Aria.label "%s: %s" m.actions row
              | None -> Aria.label "%s" m.actions);
              title_ "%s" m.actions;
            ]
            [ icon "more" ];
          div [ class_ "menu" ] items;
        ];
    ]

(* The button of the confirmation says [label]. *)
let menu_post req ?confirm ?(danger = false) ?(fields = []) path label =
  post_form req ?confirm
    ?confirm_label:(Option.map (fun _ -> label) confirm)
    path
    (List.map
       (fun (k, v) -> input [ type_ "hidden"; name "%s" k; value "%s" v ])
       fields
    @ [
        button
          [ type_ "submit"; (if danger then class_ "danger" else null_) ]
          [ txt "%s" label ];
      ])

let menu_hr = hr []

(* Times are UTC; the full time is in the title. *)
let time_text ?(seconds = false) t =
  let (y, mo, d), ((h, mi, s), _) = Ptime.to_date_time ~tz_offset_s:0 t in
  if seconds then Printf.sprintf "%04d-%02d-%02d %02d:%02d:%02d" y mo d h mi s
  else Printf.sprintf "%04d-%02d-%02d %02d:%02d" y mo d h mi

let time_node ?seconds t =
  let full = Ptime.to_rfc3339 ~tz_offset_s:0 t in
  time
    [ datetime "%s" full; title_ "%s" full ]
    [ txt "%s" (time_text ?seconds t) ]

let time_opt (m : I18n.t) = function
  | Some t -> time_node t
  | None -> txt "%s" m.never

(* Fields *)

(* A label, the input, and a hint that the input points at. *)
let field ?(cls = "field") ?hint:h ~id:i label_text input_node =
  div
    [ class_ "%s" cls ]
    (match h with
    | Some nodes ->
        [
          label [ for_ "%s" i ] [ txt "%s" label_text ];
          input_node +@ Aria.describedby "%s-hint" i;
          div [ class_ "hint"; id "%s-hint" i ] nodes;
        ]
    | None -> [ label [ for_ "%s" i ] [ txt "%s" label_text ]; input_node ])

let text_input ?(mono = false) ?(required_ = false) ?(value_ = "") ?(extra = [])
    ~id:i n =
  input
    ([
       type_ "text";
       class_ "%s" (if mono then "input mono" else "input");
       id "%s" i;
       name "%s" n;
       value "%s" value_;
       (if required_ then required else null_);
     ]
    @ extra)

let password_input ?(autocomplete_ = `new_password) ~id:i n =
  input
    [
      type_ "password";
      class_ "input";
      id "%s" i;
      name "%s" n;
      required;
      autocomplete autocomplete_;
    ]

(* Days until a token expires; empty for never. The browser refuses the rest
   before the page that asks for the password, and [expiry_field] in any
   case. Not a number input: that sends what is no number as empty. *)
let days_input req ~id =
  text_input ~id
    ~extra:
      [
        inputmode `numeric;
        string_attr "pattern" "%s" {|\s*0*[1-9][0-9]*\s*|};
        string_attr "title" "%s" (msgs req).token_expiry_invalid;
      ]
    "days"

let number_input ~id:i ?(attrs = []) n v =
  input
    ([ type_ "number"; class_ "input"; id "%s" i; name "%s" n; value "%s" v ]
    @ attrs)

let select_input ?(mono = false) ~id:i n options_ =
  select
    [
      class_ "%s" (if mono then "input mono" else "input");
      id "%s" i;
      name "%s" n;
    ]
    options_

(* Radios drawn as buttons, for a choice among a few. *)
let choices ~label_text ~prefix n ~current items =
  div
    [ class_ "field" ]
    [
      div [ class_ "label"; id "%s-label" prefix ] [ txt "%s" label_text ];
      fieldset
        [ class_ "choices"; Aria.labelledby "%s-label" prefix ]
        (List.concat_map
           (fun (v, l) ->
             let i = prefix ^ "-" ^ v in
             [
               input
                 [
                   type_ "radio";
                   name "%s" n;
                   value "%s" v;
                   id "%s" i;
                   (if v = current then checked else null_);
                 ];
               label [ for_ "%s" i ] [ txt "%s" l ];
             ])
           items);
    ]

let actions_row ?(cls = "actions") nodes = div [ class_ "%s" cls ] nodes

let submit ?(primary = true) text_ =
  button
    [ type_ "submit"; class_ (if primary then "btn primary" else "btn") ]
    [ txt "%s" text_ ]

(* The form that [add_button] opens. *)
(* [cancel] is the page's own address: after a failed POST the form is open
   with the error, and only loading the page again closes it. *)
let create_box req ?error ?(anchor = "new") ?form_attrs ~head ~label:label_text
    ~cancel action_path fields =
  let m = msgs req in
  div
    [
      id "%s" anchor; class_ (if error = None then "create" else "create open");
    ]
    [
      post_form req ?attrs:form_attrs action_path
        [
          box
            ~head:[ txt "%s" head ]
            [
              box_body
                ((match error with Some e -> [ error_box e ] | None -> [])
                @ fields
                @ [
                    actions_row
                      [
                        submit label_text;
                        a
                          [ class_ "btn"; href "%s" cancel ]
                          [ txt "%s" m.cancel ];
                      ];
                  ]);
            ];
        ];
    ]

(* A value shown once, and a button that copies it. *)
let copy_button (m : I18n.t) target =
  button
    [
      type_ "button";
      class_ "btn-icon";
      data "copy" "%s" target;
      data "copied" "%s" m.copied;
      data "copy-failed" "%s" m.copy_failed;
      Aria.label "%s" m.copy;
      title_ "%s" m.copy;
    ]
    [ icon ~cls:"icon icon-copy" "copy"; icon ~cls:"icon icon-done" "check" ]

let copy_field m ~id:i value_ =
  div
    [ class_ "copy" ]
    [ span [ class_ "value"; id "%s" i ] [ txt "%s" value_ ]; copy_button m i ]

let code_block m ~id:i text_ =
  div
    [ class_ "code" ]
    [ pre [ id "%s" i ] [ txt "%s" text_ ]; copy_button m i ]

(* A list in a box: a table, or a line when it is empty. *)
let list_table ?(cls = "list") ~head rows =
  div
    [ class_ "table-wrap" ]
    [
      table
        [ class_ "%s" cls ]
        [ thead [ class_ "hide-sm" ] [ tr [] head ]; tbody [] rows ];
    ]

let th_ ?(cls = "") text_ = th [ class_ "%s" cls ] [ txt "%s" text_ ]

let th_menu (m : I18n.t) =
  th [ class_ "col-menu" ] [ span [ class_ "sr" ] [ txt "%s" m.actions ] ]

let error_page req ?(status = `Bad_Request) message =
  let m = msgs req in
  render req ~status m.error_title
    [
      page_head m.something_went_wrong;
      error_box message;
      a [ class_ "btn"; href "/vaults" ] [ txt "%s" m.back_to_vaults ];
    ]

let store_error req (e : Store.error) =
  let status =
    match e with
    | Not_found _ -> `Not_Found
    | Conflict _ -> `Conflict
    | Invalid _ -> `Status 422
    | Forbidden _ -> `Forbidden
    | Db _ -> `Internal_Server_Error
  in
  error_page req ~status (Store.error_message e)

(* Forms *)

let form_fields req =
  let* f = Dream.form ~csrf:false req in
  match f with `Ok fields -> Lwt.return (Some fields) | _ -> Lwt.return None

let field_value fields k = List.assoc_opt k fields
let field_or fields k = Option.value (field_value fields k) ~default:""

(* The expiry of a new token, from its days: never, if the field is empty. *)
let expiry_field (t : t) fields =
  match String.trim (field_or fields "days") with
  | "" -> Ok None
  | s -> (
      match int_of_string_opt s with
      (* More days than this overflow as seconds, to any number. *)
      | Some d when 1 <= d && d <= max_int / 86400 ->
          Option.to_result ~none:`Invalid
            (Option.map Option.some (Api.expires_after t (d * 86400)))
      | _ -> Error `Invalid)

(* Authentication *)

(* A request that htmx makes by itself (polling the log) rather than for a
   click: htmx marks the others with HX-Boosted. *)
let background req =
  Dream.header req "HX-Request" = Some "true"
  && Dream.header req "HX-Boosted" = None

let find_user (t : t) req token =
  let now = t.now () in
  let idle_since = Ptime.sub_span now session_idle in
  Store.find_ui_session ?idle_since
    ~touch:(not (background req))
    t.store ~token_hash:(Crypto.hash_token token) ~now

(* Pages behind the login: the user, and for POST the CSRF token. A write that
   the store refuses because the UI session ended meanwhile is answered as
   without one ([Api.rechecked]). *)
let logged_in (t : t) handler req =
  let check handler =
    let to_login () =
      if Dream.header req "HX-Request" = Some "true" then
        (* Not the login page inside the log table: htmx loads it whole. *)
        Dream.respond ~headers:[ ("HX-Redirect", "/login") ] ""
      else Dream.redirect req "/login"
    in
    match session_token t req with
    | None -> to_login ()
    | Some token -> (
        let* r = find_user t req token in
        match r with
        | Ok (Some u) ->
            Dream.set_field req user_field u;
            Dream.set_field req token_field token;
            Store.as_actor
              ~access:
                (Store.proven_by ~now:t.now
                   (Ui_session (Crypto.hash_token token)))
              (Api.user_actor ~auth_kind:"ui_session" u)
            @@ fun () ->
            if Dream.method_ req = `GET then handler req
            else
              let expected = csrf_of_token token in
              let header_ok = Dream.header req "X-CSRF-Token" = Some expected in
              let* form_ok =
                if header_ok then Lwt.return true
                else
                  let+ fields = form_fields req in
                  match fields with
                  | Some fields -> field_value fields "csrf" = Some expected
                  | None -> false
              in
              if form_ok then handler req
              else Dream.respond ~status:`Forbidden (msgs req).form_expired
        | Ok None -> to_login ()
        | Error e ->
            Dream.error (fun log ->
                log "UI session: %s" (Store.error_message e));
            Dream.respond ~status:`Internal_Server_Error
              (msgs req).database_error)
  in
  Api.rechecked
    ~only:(function Store.No_proof (Ui_session _) -> true | _ -> false)
    ~otherwise:(fun () -> Dream.empty `Forbidden)
    check handler

(* Store errors, with the request at hand. *)
let ok req p f =
  let* r = p in
  match r with Ok x -> f x | Error e -> store_error req e

let see_other req path = Dream.redirect ~status:`See_Other req path

(* Roles *)

let is_owner req = (current_user req).instance_role = Role.Owner

(* The vault of the path, and the user's role there, set by the route's
   [Vault]: [None] for an owner who is not a member, on the pages that owners
   see. *)
let vault_field : (Store.vault * Role.vault option) Dream.field =
  Dream.new_field ~name:"ui-vault" ()

let vault_role_of req =
  match Dream.field req vault_field with Some (_, r) -> r | None -> None

(* Whether the user's role on the vault of the page is [need] or more. *)
let can req need =
  match vault_role_of req with
  | Some r -> Role.vault_at_least need r
  | None -> false

(* The vaults in lists: every vault for an owner, else the vaults that the
   user is a member of. *)
let listed_vaults (t : t) req =
  let u = current_user req in
  Store.list_vaults
    ?member:(if u.instance_role = Role.Owner then None else Some u.id)
    t.store

(* Log in and out *)

(* The login page: the provider's button, then the password form, unless
   either is turned off. The button is not boosted: htmx cannot follow a
   redirect to the provider. *)
let login_page (t : t) req ?error ?(email = "") () =
  let m = msgs req in
  page req m.log_in
    [
      h1 [] [ txt "%s" m.log_in ];
      error_opt error;
      (match t.oidc with
      | Some o ->
          a
            [ class_ "btn primary oidc"; href "/oidc/login"; Hx.boost false ]
            [ txt "%s" (m.log_in_with o.name) ]
      | None -> null []);
      (if not t.password_login then null []
       else
         form
           [ method_ `POST; action "/login" ]
           [
             box
               [
                 box_body
                   [
                     field ~id:"f-email" m.email
                       (input
                          [
                            type_ "email";
                            class_ "input";
                            id "f-email";
                            name "email";
                            value "%s" email;
                            required;
                            autocomplete `username;
                          ]);
                     field ~id:"f-password" m.password
                       (password_input ~autocomplete_:`current_password
                          ~id:"f-password" "password");
                     submit ~primary:(t.oidc = None) m.log_in;
                   ];
               ];
           ]);
      login_switches req;
    ]

let get_login t req = respond (login_page t req ())

(* [`Refused] when what the user showed no longer holds: the password was
   changed, or the identity unlinked. *)
let start_ui_session (t : t) (u : Store.user) proof =
  let auth_kind =
    match proof with Store.Password _ -> "password" | _ -> "oidc"
  in
  let now = t.now () in
  let token = Crypto.new_token Crypto.Ui_session in
  let expires_at =
    Option.value ~default:now (Ptime.add_span now session_lifetime)
  in
  Lwt.catch
    (fun () ->
      let+ r =
        Store.as_actor ~access:(Store.proven_by ~now:t.now proof)
          (Api.user_actor ~auth_kind u) (fun () ->
            Store.create_ui_session t.store ~user_id:u.id
              ~token_hash:(Crypto.hash_token token) ~expires_at)
      in
      match r with Ok () -> Ok token | Error e -> Error (`Store e))
    (function
      | Store.Refused _ -> Lwt.return (Error `Refused) | e -> Lwt.reraise e)

let post_login (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let email = field_or fields "email"
  and password = field_or fields "password" in
  let m = msgs req in
  if not t.password_login then
    respond ~status:`Forbidden (login_page t req ~error:m.password_login_off ())
  else
    let* r = Api.password_user t req ~email ~password in
    let* r =
      match r with
      | Error _ as e -> Lwt.return e
      | Ok u ->
          Lwt.map
            (function
              | Ok token -> Ok token
              | Error `Refused -> Error `Wrong
              | Error (`Store _) as e -> e)
            (start_ui_session t u (Api.password_proof u))
    in
    match r with
    | Ok token ->
        let* resp = see_other req "/vaults" in
        set_session_cookie t req resp token;
        Lwt.return resp
    | Error (`Too_many _) ->
        respond ~status:`Too_Many_Requests
          (login_page t req ~email ~error:m.too_many_attempts ())
    | Error `Wrong ->
        respond ~status:`Unauthorized
          (login_page t req ~email ~error:m.wrong_login ())
    | Error (`Store e) ->
        respond ~status:`Internal_Server_Error
          (login_page t req ~email ~error:(Store.error_message e) ())

(* Logging in with the OpenID Connect provider. The flow's cookie is
   SameSite=Lax: the provider sends the browser back from another site, and a
   Strict cookie would not come with it. *)

let oidc_cookie = "keystile_oidc"

let oidc_failed (t : t) req ~status message =
  respond ~status (login_page t req ~error:message ())

(* The browser comes back from another site, so a Strict cookie set here
   would not come with a redirect: a page that moves on by itself does. *)
let moving_on req target =
  let m = msgs req in
  page req m.log_in
    [
      meta [ http_equiv `refresh; content "0;url=%s" target ];
      p [] [ a [ href "%s" target ] [ txt "%s" m.continue ] ];
    ]

(* Confirming it is you. A sensitive action, sent from a form, waits in the
   database for [reauth_lifetime], sealed with the data key as a login that
   waits for the provider, bound to the user and to the UI session. It is
   done once, after the user's password, or after a new login at the
   provider whose ID token says that the user authenticated just now. See
   "Confirming it is you" in site/src/content/docs/how-it-works/web-ui.md
   and ADR 044. *)

let reauth_lifetime = 300.
let now_s (t : t) = Ptime.to_float_s (t.now ())
let reauth_flows (t : t) = Api.oidc_flows t.store t.dek

let put_reauth (t : t) (p : Api.reauth) =
  let key = Crypto.base64url (Crypto.random 32) in
  let+ r =
    (reauth_flows t).put key
      {
        Oidc.state = "";
        nonce = "";
        verifier = "";
        expires = now_s t +. float_of_int Oidc.flow_lifetime;
        data = Api.Reauth p;
      }
  in
  Result.map (fun () -> key) r

let live_reauth (t : t) (p : Api.reauth) =
  p.created +. reauth_lifetime > now_s t

(* After the provider, the browser has no UI session cookie yet: a page of
   its own, with the way back. *)
let reauth_failed req ~status ~back message =
  let m = msgs req in
  respond ~status
    (page req m.reauth_title
       [
         h1 [] [ txt "%s" m.reauth_title ];
         error_box message;
         p [] [ a [ class_ "btn"; href "%s" back ] [ txt "%s" m.continue ] ];
       ])

(* The fields of an action that the page shows, so that the user sees what
   they confirm: never a password, a credential's value or a secret. *)
let summary_fields =
  [
    "name";
    "email";
    "instance_role";
    "role";
    "agent";
    "vault";
    "host";
    "port";
    "path_prefix";
    "auth_type";
    "bearer_token";
    "basic_username";
    "api_key";
    "api_header";
    "substitutions";
    "substitution_headers";
    "substitution_query_params";
    "hours";
    "days";
  ]

(* The headers of a service are shown by name: a value is a template, which
   may hold a literal secret. *)
let header_names v =
  String.split_on_char '\n' v
  |> List.filter_map (fun l ->
      match String.index_opt l ':' with
      | Some i -> Some (String.trim (String.sub l 0 i))
      | None -> None)
  |> List.filter (( <> ) "")
  |> String.concat ", "

let reauth_summary req (pend : Api.reauth) =
  let m = msgs req in
  let shown =
    List.filter_map
      (fun (k, v) ->
        let v =
          if k = "headers" then header_names v
          else
            String.split_on_char '\n' v
            |> List.map String.trim
            |> List.filter (( <> ) "")
            |> String.concat "; "
        in
        if String.trim v <> "" && (k = "headers" || List.mem k summary_fields)
        then Some (k, v)
        else None)
      pend.form
  in
  box ~cls:"box reauth-action"
    ~head:[ txt "%s" m.reauth_action ]
    [
      box_body
        [
          p [] [ mono ("POST " ^ pend.path) ];
          (if shown = [] then null []
           else
             dl []
               (List.concat_map
                  (fun (k, v) -> [ dt [] [ mono k ]; dd [] [ txt "%s" v ] ])
                  shown));
        ];
    ]

(* What an ID token says, in a line of the log: without spaces, so that it
   stays one word of the line, and without any control character. *)
let in_log s = Request_syntax.(printable (escape s))

(* The page that the provider's callback returns. It does not do the action:
   it shows it, and the user does it with the button, a POST from this page
   that [from_the_ui] checks, with the UI session's cookie again. The key of
   the confirmed action is only in this page, never in a cookie, so nothing
   but the button does it, and the page is not stored. The callback has no
   UI session, hence [page] with the CSRF token that the action keeps. *)
let reauth_finish_page (t : t) req key (pend : Api.reauth) =
  let m = msgs req in
  let provider = match t.oidc with Some o -> o.name | None -> "OIDC" in
  respond
    ~headers:[ ("Cache-Control", "no-store") ]
    (page req ~width:Narrow m.reauth_title
       [
         h1 [] [ txt "%s" m.reauth_title ];
         p [ class_ "t2" ] [ txt "%s" (m.reauth_finish_lede provider) ];
         reauth_summary req pend;
         form
           [ method_ `POST; action "/reauth/finish"; Hx.boost false ]
           [
             input [ type_ "hidden"; name "csrf"; value "%s" pend.csrf ];
             input [ type_ "hidden"; name "reauth"; value "%s" key ];
             actions_row
               [
                 submit m.reauth_do;
                 a [ class_ "btn"; href "%s" pend.back ] [ txt "%s" m.cancel ];
               ];
           ];
       ])

(* The provider logged the user in again: the user must be the one who sent
   the action, and must have authenticated after being sent there. An ID
   token without auth_time is refused: keystile asked with max_age=0, and
   then the provider must give it. *)
let oidc_reauth (t : t) req (o : Api.oidc) (id : Oidc.identity) (p : Api.reauth)
    =
  let m = msgs req in
  let* label =
    Lwt.map
      (function Ok (u : Store.user) -> u.email | Error _ -> p.reauth_user)
      (Store.get_user t.store p.reauth_user)
  in
  (* Its one write is the record of a failure. *)
  Store.as_actor ~access:Store.unchecked
    {
      Store.actor_kind = "user";
      actor_id = Some p.reauth_user;
      actor_label = label;
      auth_kind = "oidc";
      auth_id = None;
    }
  @@ fun () ->
  let fail reason message =
    Dream.warning (fun log ->
        log "OIDC confirmation refused for user %s: %s" p.reauth_user reason);
    let* () = Api.record_failed_reauth t ~user_id:p.reauth_user reason in
    reauth_failed req ~status:`Forbidden ~back:p.back message
  in
  let* u =
    Store.login_identity t.store ~issuer:id.issuer ~subject:id.subject
      ~now:(t.now ())
  in
  let asked = Option.value p.asked_provider ~default:p.created in
  match u with
  | Error e ->
      reauth_failed req ~status:`Internal_Server_Error ~back:p.back
        (Store.error_message e)
  | Ok (Some u) when u.id = p.reauth_user -> (
      match id.auth_time with
      | _ when not (live_reauth t p) -> fail "expired" m.reauth_expired
      | Some at when at >= asked -. float_of_int Oidc.leeway -> (
          let* r = put_reauth t { p with confirmed = true } in
          match r with
          | Error e ->
              reauth_failed req ~status:`Internal_Server_Error ~back:p.back e
          | Ok key -> reauth_finish_page t req key p)
      | Some _ -> fail "stale_login" (m.reauth_stale o.name)
      | None ->
          fail "no_auth_time"
            ((if t.password_login then m.reauth_no_auth_time
              else m.reauth_no_auth_time_no_password)
               o.name))
  | Ok _ -> fail "other_user" (m.reauth_other_user o.name)

let identity_proof (id : Oidc.identity) (u : Store.user) =
  Store.Identity { user_id = u.id; issuer = id.issuer; subject = id.subject }

(* The identity's user, found or just created, gets a UI session. *)
let log_in_after_oidc (t : t) req (o : Api.oidc) (id : Oidc.identity)
    (u : Store.user) drop =
  let* r = start_ui_session t u (identity_proof id u) in
  match r with
  | Error `Refused ->
      Lwt.bind
        (oidc_failed t req ~status:`Forbidden ((msgs req).not_linked o.name))
        drop
  | Error (`Store e) ->
      Lwt.bind
        (oidc_failed t req ~status:`Internal_Server_Error
           (Store.error_message e))
        drop
  | Ok token ->
      Dream.info (fun log ->
          log "OIDC login: user %s as %s at %s" u.id (in_log id.subject)
            (in_log id.issuer));
      let* resp = respond (moving_on req "/vaults") in
      set_session_cookie t req resp token;
      drop resp

(* An identity linked to no user, with --oidc-create-users: a user with the
   role no-access, never more, when the ID token has the claim and an email
   that is safe to keep, and that no other user has. Users are never matched
   by email: another user's email is refused. See ADR 045. *)
let create_oidc_user (t : t) req (o : Api.oidc) claim (id : Oidc.identity) =
  let m = msgs req in
  let refuse status reason message =
    Dream.warning (fun log ->
        log
          "OIDC login refused: %s at %s is linked to no user, and no user was \
           created: %s"
          (in_log id.subject) (in_log id.issuer) reason);
    Lwt.return (Error (status, message))
  in
  if not (Oidc.has_claim claim id) then
    refuse `Forbidden
      ("the ID token lacks " ^ in_log (Oidc.string_of_required_claim claim))
      (m.no_claim o.name)
  else
    match id.email with
    | None -> refuse `Forbidden "the ID token has no email" (m.no_email o.name)
    | Some _ when Oidc.email_verified id = Some false ->
        refuse `Forbidden "the email is not verified" (m.no_email o.name)
    | Some e when not (Oidc.usable_email e) ->
        refuse `Forbidden "the email is not one keystile keeps"
          (m.no_email o.name)
    | Some email -> (
        let user_id = Store.new_id () in
        (* A password that nobody knows: the user logs in at the provider. *)
        let* password_hash =
          Api.hash_password t (Crypto.base64url (Crypto.random 32))
        in
        let* r =
          Store.as_actor ~access:Store.unchecked
            {
              Store.actor_kind = "user";
              actor_id = Some user_id;
              actor_label = email;
              auth_kind = "oidc";
              auth_id = None;
            }
          @@ fun () ->
          Store.create_oidc_user t.store ~id:user_id ~email ~password_hash
            ~issuer:id.issuer ~subject:id.subject ~identity_email:id.email
            ~now:(t.now ())
        in
        match r with
        | Ok (`Existing u) -> Lwt.return (Ok u)
        | Ok (`Created u) ->
            Dream.info (fun log ->
                log "OIDC: created user %s (no-access) for %s at %s" u.id
                  (in_log id.subject) (in_log id.issuer));
            Lwt.return (Ok u)
        | Error (Store.Conflict _) -> (
            (* The email is another user's, or a login of the same identity
               on another server linked it first. *)
            let* again =
              Store.login_identity t.store ~issuer:id.issuer ~subject:id.subject
                ~now:(t.now ())
            in
            match again with
            | Ok (Some u) -> Lwt.return (Ok u)
            | _ ->
                refuse `Conflict "the email belongs to another user"
                  (m.email_taken o.name))
        | Error e ->
            Lwt.return (Error (`Internal_Server_Error, Store.error_message e)))

let get_oidc_callback (t : t) req =
  let m = msgs req in
  match t.oidc with
  | None -> Dream.empty `Not_Found
  | Some o -> (
      let flow =
        Dream.cookie ~decrypt:false ~secure:(secure t req) req oidc_cookie
      in
      let* r =
        Oidc.finish o.client ~now:(t.now ()) ~flow (Dream.all_queries req)
      in
      let drop resp =
        Dream.drop_cookie ~path:(Some "/") ~secure:(secure t req) resp req
          oidc_cookie;
        Lwt.return resp
      in
      match r with
      | Error e ->
          Dream.warning (fun log ->
              log "OIDC login failed: %s" (Oidc.error_message e));
          let message =
            match e with
            | `Provider _ -> m.provider_refused o.name
            | `Unavailable _ -> m.provider_unavailable o.name
            | `No_flow | `State | `Token _ -> m.oidc_failed
          in
          Lwt.bind (oidc_failed t req ~status:`Forbidden message) drop
      | Ok (id, Api.Reauth p) -> Lwt.bind (oidc_reauth t req o id p) drop
      | Ok (id, Api.Log_in) -> (
          let* u =
            Store.login_identity t.store ~issuer:id.issuer ~subject:id.subject
              ~now:(t.now ())
          in
          match u with
          | Error e ->
              Lwt.bind
                (oidc_failed t req ~status:`Internal_Server_Error
                   (Store.error_message e))
                drop
          | Ok None -> (
              let* r =
                match o.create_users with
                | None ->
                    Dream.warning (fun log ->
                        log "OIDC login refused: %s at %s is linked to no user"
                          (in_log id.subject) (in_log id.issuer));
                    Lwt.return (Error (`Forbidden, m.not_linked o.name))
                | Some claim -> create_oidc_user t req o claim id
              in
              match r with
              | Error (status, message) ->
                  Lwt.bind (oidc_failed t req ~status message) drop
              | Ok u -> log_in_after_oidc t req o id u drop)
          | Ok (Some u) -> log_in_after_oidc t req o id u drop)
      | Ok (id, Api.Link { user_id; link_url; session_hash }) -> (
          let now = t.now () in
          (* The record names the user by its email, as for other actors. *)
          let* u = Store.get_user t.store user_id in
          let label = match u with Ok u -> u.email | Error _ -> user_id in
          (* The store checks a link URL itself. Without one, the UI session
             that started the linking must still be there. *)
          let access =
            match (link_url, session_hash) with
            | Some _, _ -> Store.unchecked
            | None, h ->
                Store.proven_by ~now:t.now
                  (Ui_session (Option.value h ~default:""))
          in
          let* r =
            Lwt.catch
              (fun () ->
                Lwt_result.map_error (fun e -> `Store e)
                @@ Store.as_actor ~access
                     {
                       Store.actor_kind = "user";
                       actor_id = Some user_id;
                       actor_label = label;
                       auth_kind = "oidc";
                       auth_id = None;
                     }
                @@ fun () ->
                match link_url with
                | Some url ->
                    Store.redeem_link_url t.store ~id:url ~now ~issuer:id.issuer
                      ~subject:id.subject ~email:id.email
                | None ->
                    Store.link_identity t.store ~user_id ~issuer:id.issuer
                      ~subject:id.subject ~email:id.email)
              (function
                | Store.Refused _ -> Lwt.return (Error `Refused)
                | e -> Lwt.reraise e)
          in
          match r with
          | Error `Refused ->
              Lwt.bind (oidc_failed t req ~status:`Forbidden m.oidc_failed) drop
          | Error (`Store (Conflict _)) ->
              Lwt.bind
                (oidc_failed t req ~status:`Conflict (m.already_linked o.name))
                drop
          | Error (`Store (Not_found _)) ->
              Lwt.bind (oidc_failed t req ~status:`Gone m.link_url_invalid) drop
          | Error (`Store e) ->
              Lwt.bind
                (oidc_failed t req ~status:`Internal_Server_Error
                   (Store.error_message e))
                drop
          | Ok linked -> (
              Dream.info (fun log ->
                  log "OIDC: linked %s at %s to user %s%s" (in_log id.subject)
                    (in_log id.issuer) linked.user_id
                    (if link_url = None then "" else " with a link URL"));
              match link_url with
              | None -> Lwt.bind (respond (moving_on req "/account")) drop
              | Some _ -> (
                  (* Whoever opened the URL is now that user. *)
                  let* u = Store.get_user t.store linked.user_id in
                  match u with
                  | Ok u -> log_in_after_oidc t req o id u drop
                  | Error e ->
                      Lwt.bind
                        (oidc_failed t req ~status:`Internal_Server_Error
                           (Store.error_message e))
                        drop))))

(* Starts a flow and sends the browser to the provider. *)
let to_provider ?fresh (t : t) req (o : Api.oidc) intent ~on_error =
  let m = msgs req in
  let* r = Oidc.start ?fresh o.client ~now:(t.now ()) intent in
  match r with
  | Ok (key, uri) ->
      let* resp = see_other req (Uri.to_string uri) in
      Dream.set_cookie ~encrypt:false ~http_only:true ~same_site:(Some `Lax)
        ~secure:(secure t req) ~path:(Some "/")
        ~max_age:(float_of_int Oidc.flow_lifetime)
        resp req oidc_cookie key;
      Lwt.return resp
  | Error (`Unavailable e) ->
      Dream.warning (fun log -> log "OIDC: %s" e);
      on_error `Service_Unavailable (m.provider_unavailable o.name)

(* A link URL is <public URL>/oidc/link#<code>: the code stays out of the
   request logs. ui.js puts it into the form; without JavaScript, it is
   pasted. *)
let link_page req ?error ?(status = `OK) (o : Api.oidc) =
  let m = msgs req in
  respond ~status
    (page req m.link_title
       [
         h1 [] [ txt "%s" m.link_title ];
         p [] [ txt "%s" (m.link_lede o.name) ];
         error_opt error;
         form
           [ method_ `POST; action "/oidc/link"; Hx.boost false ]
           [
             box
               [
                 box_body
                   [
                     field ~id:"link-code" m.link_code
                       ~hint:[ txt "%s" m.link_code_hint ]
                       (input
                          [
                            type_ "text";
                            class_ "input";
                            id "link-code";
                            name "code";
                            required;
                            autocomplete `off;
                          ]);
                     submit (m.link_with o.name);
                   ];
               ];
           ];
         login_switches req;
       ])

let get_oidc_login (t : t) req =
  match t.oidc with
  | None -> Dream.empty `Not_Found
  | Some o ->
      to_provider t req o Api.Log_in ~on_error:(fun status e ->
          oidc_failed t req ~status e)

let get_oidc_link (t : t) req =
  match t.oidc with None -> Dream.empty `Not_Found | Some o -> link_page req o

let post_oidc_link (t : t) req =
  match t.oidc with
  | None -> Dream.empty `Not_Found
  | Some o -> (
      let m = msgs req in
      let* fields = form_fields req in
      let code =
        String.trim (field_or (Option.value fields ~default:[]) "code")
      in
      let* l =
        if code = "" then Lwt.return (Ok None)
        else
          Store.find_link_url t.store ~token_hash:(Crypto.hash_token code)
            ~now:(t.now ())
      in
      match l with
      | Error e ->
          link_page req o ~status:`Internal_Server_Error
            ~error:(Store.error_message e)
      | Ok None -> link_page req o ~status:`Gone ~error:m.link_url_invalid
      | Ok (Some l) ->
          to_provider t req o
            (Api.Link
               {
                 user_id = l.user_id;
                 link_url = Some l.id;
                 session_hash = None;
               })
            ~on_error:(fun status e -> link_page req o ~status ~error:e))

let post_logout (t : t) req =
  let token = Option.get (Dream.field req token_field) in
  let* _ =
    Store.delete_ui_session t.store ~token_hash:(Crypto.hash_token token)
  in
  let* resp = see_other req "/login" in
  Dream.drop_cookie ~path:(Some "/") ~secure:(secure t req) resp req cookie_name;
  Lwt.return resp

(* Vaults *)

let count_of p = Lwt.map (function Ok l -> List.length l | Error _ -> 0) p

let agents_of_vault (t : t) (v : Store.vault) =
  let* agents = Store.list_agents t.store in
  match agents with
  | Error e -> Lwt.return (Error e)
  | Ok agents ->
      let+ with_access =
        Lwt_list.filter_s
          (fun (a : Store.agent) ->
            let+ vs = Store.agent_vaults t.store ~agent_id:a.id in
            match vs with
            | Ok vs -> List.exists (fun (x : Store.vault) -> x.id = v.id) vs
            | Error _ -> false)
          agents
      in
      Ok (agents, with_access)

let policy_text (m : I18n.t) = function
  | Decision.Deny -> m.policy_deny_short
  | Decision.Passthrough -> m.policy_passthrough_short

let policy_choices (m : I18n.t) ~prefix current =
  choices ~label_text:m.unmatched_hosts_label ~prefix "policy"
    ~current:(Decision.string_of_policy current)
    [
      (Decision.string_of_policy Decision.Deny, m.policy_deny);
      (Decision.string_of_policy Decision.Passthrough, m.policy_passthrough);
    ]

let vaults_page (t : t) ?error ?form_error req =
  let m = msgs req in
  let me = current_user req in
  let owner = is_owner req in
  let creates = Role.instance_at_least Role.Member me.instance_role in
  ok req (Store.vault_roles t.store ~user_id:me.id) @@ fun roles ->
  ok req (listed_vaults t req) (fun vaults ->
      let* rows =
        Lwt_list.map_s
          (fun (v : Store.vault) ->
            let role = List.assoc_opt v.id roles in
            let* services =
              count_of (Store.list_services t.store ~vault_id:v.id)
            in
            let* credentials =
              count_of (Store.list_credentials t.store ~vault_id:v.id)
            in
            let+ agents =
              Lwt.map
                (function Ok (_, l) -> List.length l | Error _ -> 0)
                (agents_of_vault t v)
            in
            (* What is in a vault is for its members. *)
            let counts =
              match role with
              | None -> [ span [ class_ "tag" ] [ txt "%s" m.not_joined ] ]
              | Some _ ->
                  [
                    txt "%s %d" m.services services;
                    sep;
                    txt "%s %d" m.credentials credentials;
                    sep;
                    txt "%s %d" m.agents agents;
                  ]
            in
            let admin = role = Some Role.Admin in
            let first =
              (if admin then
                 [
                   a
                     [ href "/vaults/%s/settings" v.name ]
                     [ txt "%s" m.vault_settings ];
                 ]
               else [])
              @
              if owner && role = None then
                [
                  menu_post req
                    ~fields:[ ("email", me.email); ("role", "admin") ]
                    (Printf.sprintf "/vaults/%s/members" v.name)
                    m.join_vault;
                ]
              else []
            and delete =
              if owner || admin then
                [
                  menu_post req ~danger:true
                    ~confirm:(m.confirm_delete_vault v.name)
                    (Printf.sprintf "/vaults/%s/delete" v.name)
                    m.delete;
                ]
              else []
            in
            let items =
              first
              @ (if first = [] || delete = [] then [] else [ menu_hr ])
              @ delete
            in
            tr []
              [
                td
                  [ class_ "col-name" ]
                  [
                    a
                      [ class_ "name"; href "/vaults/%s/services" v.name ]
                      [ txt "%s" v.name ];
                    span [ class_ "sub" ] counts;
                    span
                      [ class_ "sub only-sm" ]
                      [
                        txt "%s: %s" m.unmatched_hosts (policy_text m v.policy);
                      ];
                  ];
                td [ class_ "hide-sm" ] [ txt "%s" (policy_text m v.policy) ];
                (match items with
                | [] -> td [ class_ "col-menu" ] []
                | items -> row_menu m items);
              ])
          vaults
      in
      render req ~place:(Outside Vaults) m.all_vaults
        [
          page_head ~count:(List.length vaults)
            ?action:(if creates then Some (add_button m.add_vault) else None)
            m.all_vaults;
          error_opt error;
          (if creates then
             create_box req ?error:form_error ~head:m.add_vault ~label:m.add
               ~cancel:"/vaults" "/vaults"
               [
                 field ~cls:"field short" ~id:"v-name" m.name_
                   ~hint:[ txt "%s" m.name_hint ]
                   (text_input ~required_:true ~id:"v-name" "name");
                 policy_choices m ~prefix:"v-policy" Decision.Deny;
               ]
           else null []);
          box
            [
              (if vaults = [] then
                 if owner then empty_state m.no_vaults m.no_vaults_hint
                 else if creates then
                   empty_state m.no_vaults_member m.no_vaults_hint
                 else empty_state m.no_vaults_member m.no_vaults_not_member
               else
                 list_table ~cls:"list fixed-sm"
                   ~head:
                     [
                       th_ ~cls:"col-name" m.name_;
                       th_ m.unmatched_hosts;
                       th_menu m;
                     ]
                   rows);
            ];
        ])

let get_vaults t req = vaults_page t req

let post_vaults (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let policy =
    match Decision.policy_of_string (field_or fields "policy") with
    | Ok p -> p
    | Error _ -> Decision.Deny
  in
  let* r =
    Store.create_vault t.store ~created_by:(current_user req).id
      ~name:(field_or fields "name") ~policy
  in
  match r with
  | Ok v -> see_other req (Printf.sprintf "/vaults/%s/services" v.name)
  | Error e -> vaults_page t ~form_error:(Store.error_message e) req

(* A page of a vault, with the vaults for the switch. *)
let vault_page (t : t) req (v : Store.vault) tab ?width title_text page_body =
  let* vaults =
    Lwt.map (function Ok vs -> vs | Error _ -> [ v ]) (listed_vaults t req)
  in
  let* pending =
    if can req Role.Member then
      Lwt.map
        (function
          | Ok l ->
              List.length
                (List.filter
                   (fun (p : Store.proposal) -> p.status = Store.Pending)
                   l)
          | Error _ -> 0)
        (Store.list_proposals t.store ~vault_id:v.id ~now:(t.now ()))
    else Lwt.return 0
  in
  render req
    ~place:
      (In_vault { vault = v; vaults; tab; role = vault_role_of req; pending })
    ?width title_text page_body

(* The vault of the path, which the route's [Vault] found. *)
let with_vault (t : t) req f =
  match Dream.field req vault_field with
  | Some (v, _) -> f v
  | None -> ok req (Store.get_vault t.store (Dream.param req "vault")) f

(* An owner who is not a member of the vault: a way to join it. *)
let join_page req (v : Store.vault) =
  let m = msgs req in
  render req ~status:`Forbidden ~place:(Outside Vaults) v.name
    [
      page_head ~ctx:[ vault_ctx v ] m.join_title;
      box
        [
          box_body
            [
              p [ class_ "t2" ] [ txt "%s" m.join_hint ];
              post_form req
                (Printf.sprintf "/vaults/%s/members" v.name)
                [
                  input
                    [
                      type_ "hidden";
                      name "email";
                      value "%s" (current_user req).email;
                    ];
                  input [ type_ "hidden"; name "role"; value "admin" ];
                  actions_row [ submit m.join_vault ];
                ];
            ];
        ];
    ]

(* Services *)

(* Where a service goes: the host, the port when one is set (without one, or
   with 443, only HTTPS on 443 matches), and the path prefix. *)
let target (s : Service.t) =
  span
    [ class_ "sub mono" ]
    [
      txt "%s%s"
        (Host_pattern.to_string s.rule.host)
        (Option.fold ~none:"" ~some:(Printf.sprintf ":%d") s.rule.port);
      (* A long host breaks before its path rather than inside it. *)
      wbr [];
      txt "%s" (Option.value s.rule.path_prefix ~default:"");
    ]

(* The kind of auth, and the credentials or headers it uses. *)
let auth_cell (m : I18n.t) (s : Service.t) =
  let monos l =
    List.concat
      (List.mapi (fun i x -> (if i > 0 then [ sep ] else []) @ [ mono x ]) l)
  in
  match s.auth with
  | Bearer { token } -> (m.auth_bearer, monos [ token ])
  | Basic { username; password } ->
      (m.auth_basic, monos (username :: Option.to_list password))
  | Api_key { key; header; _ } -> (m.auth_api_key, monos [ header; key ])
  | Headers hs -> (m.auth_headers, monos (List.map fst hs))
  | No_auth ->
      ( m.no_auth,
        match List.length s.substitutions with
        | 0 -> []
        | n -> [ txt "%s" (m.substitution_count n) ] )

let services_tab (t : t) ?error req (v : Store.vault) =
  let m = msgs req in
  let edits = can req Role.Member in
  ok req (Store.list_services t.store ~vault_id:v.id) (fun services ->
      let row (s : Store.service) =
        let sv = s.service in
        let base = Printf.sprintf "/vaults/%s/services/%s" v.name sv.name in
        let kind, uses = auth_cell m sv in
        tr
          [ (if sv.enabled then null_ else class_ "off") ]
          [
            td
              [ class_ "col-name" ]
              [
                (if edits then
                   a [ class_ "name"; href "%s/edit" base ] [ txt "%s" sv.name ]
                 else span [ class_ "name" ] [ txt "%s" sv.name ]);
                (if sv.enabled then null []
                 else span [ class_ "tag" ] [ txt "%s" m.disabled ]);
                target sv;
                span
                  [ class_ "sub only-sm" ]
                  (txt "%s" kind :: (if uses = [] then [] else sep :: uses));
              ];
            td
              [ class_ "hide-sm" ]
              [ txt "%s" kind; span [ class_ "sub" ] uses ];
            (if edits then
               row_menu m
                 [
                   a [ href "%s/edit" base ] [ txt "%s" m.edit ];
                   menu_post req (base ^ "/toggle")
                     (if sv.enabled then m.disable else m.enable);
                   menu_hr;
                   menu_post req ~danger:true
                     ~confirm:(m.confirm_delete_service sv.name)
                     (base ^ "/delete") m.delete;
                 ]
             else td [ class_ "col-menu" ] []);
          ]
      in
      vault_page t req v Services m.services
        [
          page_head
            ~ctx:[ vault_ctx v ]
            ~count:(List.length services)
            ?action:
              (if edits then
                 Some
                   (a
                      [
                        class_ "btn primary";
                        href "/vaults/%s/services/new" v.name;
                      ]
                      [ txt "%s" m.add_service ])
               else None)
            m.services;
          error_opt error;
          box
            [
              (if services = [] then
                 empty_state m.no_services m.no_services_hint
               else
                 list_table ~cls:"list fixed-sm"
                   ~head:[ th_ ~cls:"col-name" m.name_; th_ m.auth; th_menu m ]
                   (List.map row services));
            ];
        ])

let get_services t req = with_vault t req (services_tab t req)

(* The fields of the service form for a service, as service_json reads
   them. *)
let service_fields (s : Service.t) =
  let auth =
    match s.auth with
    | Bearer { token } -> [ ("auth_type", "bearer"); ("bearer_token", token) ]
    | Basic { username; password } ->
        [
          ("auth_type", "basic");
          ("basic_username", username);
          ("basic_password", Option.value password ~default:"");
        ]
    | Api_key { key; header; prefix } ->
        [
          ("auth_type", "api_key");
          ("api_key", key);
          ("api_header", header);
          ("api_prefix", prefix);
        ]
    | Headers hs ->
        [
          ("auth_type", "headers");
          ( "headers",
            String.concat "\n"
              (List.map (fun (h, tpl) -> h ^ ": " ^ Template.to_string tpl) hs)
          );
        ]
    | No_auth -> [ ("auth_type", "none") ]
  in
  [
    ("name", s.name);
    ("host", Host_pattern.to_string s.rule.host);
    ("port", Option.fold ~none:"" ~some:string_of_int s.rule.port);
    ("path_prefix", Option.value s.rule.path_prefix ~default:"");
    ( "substitutions",
      String.concat "\n"
        (List.map
           (fun (x : Substitution.t) ->
             Printf.sprintf "%s %s %s" x.key x.placeholder
               (String.concat ","
                  (List.map Substitution.string_of_surface x.surfaces)))
           s.substitutions) );
    ("substitution_headers", String.concat ", " s.substitution_headers);
    ("substitution_query_params", String.concat ", " s.substitution_query_params);
  ]
  @ (if s.enabled then [ ("enabled", "on") ] else [])
  @ auth

(* The service form works without JavaScript: every auth type has its
   fields, CSS shows those of the chosen type, and only those are read.
   [fields] are the values to show: a service's, or what was submitted when
   it failed. *)
let service_form req (v : Store.vault) ~keys ~action_path ?error fields =
  let m = msgs req in
  let f k = Option.value (List.assoc_opt k fields) ~default:"" in
  let f_or k d = Option.value (List.assoc_opt k fields) ~default:d in
  let auth_type = f_or "auth_type" "bearer" in
  let key_select ~id:i n ~optional =
    let current = f n in
    (* A key that the vault no longer has stays selectable, so that the
       form does not silently pick another one. *)
    let keys =
      if current = "" || List.mem current keys then keys else current :: keys
    in
    select_input ~mono:true ~id:i n
      ((if optional then [ option [ value "" ] "(%s)" m.none_ ] else [])
      @ List.map
          (fun k ->
            option
              [ value "%s" k; (if k = current then selected else null_) ]
              "%s" k)
          keys)
  in
  let no_keys =
    if keys = [] then
      [
        txt "%s " m.no_keys;
        a [ href "/vaults/%s/credentials" v.name ] [ txt "%s" m.set_credential ];
      ]
    else []
  in
  let key_field ?(extra_hint = []) ~id:i label_text n ~optional =
    let h = extra_hint @ no_keys in
    field ~id:i label_text
      ?hint:(if h = [] then None else Some h)
      (key_select ~id:i n ~optional)
  in
  let auth_fields kind children =
    div [ class_ "auth-fields"; data "auth" "%s" kind ] children
  in
  let enabled = fields = [] || List.mem_assoc "enabled" fields in
  post_form req action_path
    [
      error_opt error;
      box
        ~head:[ txt "%s" m.basics ]
        [
          box_body
            [
              field ~cls:"field short" ~id:"f-name" m.name_
                (text_input ~required_:true ~value_:(f "name") ~id:"f-name"
                   "name");
              field ~id:"f-host" m.host
                ~hint:[ mono "*.example.com"; txt " %s" m.host_hint ]
                (text_input ~mono:true ~required_:true ~value_:(f "host")
                   ~id:"f-host" "host");
              div
                [ class_ "row" ]
                [
                  field ~id:"f-port" m.port
                    ~hint:[ txt "%s" m.port_hint ]
                    (text_input ~mono:true ~value_:(f "port")
                       ~extra:[ inputmode `numeric ]
                       ~id:"f-port" "port");
                  field ~id:"f-path" m.path_prefix
                    ~hint:[ txt "%s" m.path_hint ]
                    (text_input ~mono:true ~value_:(f "path_prefix")
                       ~id:"f-path" "path_prefix");
                ];
              label
                [ class_ "switch" ]
                [
                  input
                    [
                      type_ "checkbox";
                      role `switch;
                      name "enabled";
                      value "on";
                      (if enabled then checked else null_);
                    ];
                  span []
                    [
                      span [ class_ "label" ] [ txt "%s" m.enabled ];
                      span [ class_ "hint" ] [ txt "%s" m.enabled_hint ];
                    ];
                ];
            ];
        ];
      box
        ~head:[ txt "%s" m.auth_section ]
        [
          box_body
            [
              fieldset
                [ class_ "choices"; Aria.label "%s" m.auth_section ]
                (List.concat_map
                   (fun (k, l) ->
                     let i = "auth-" ^ k in
                     [
                       input
                         [
                           type_ "radio";
                           name "auth_type";
                           value "%s" k;
                           id "%s" i;
                           (if k = auth_type then checked else null_);
                         ];
                       label [ for_ "%s" i ] [ txt "%s" l ];
                     ])
                   [
                     ("bearer", m.auth_bearer);
                     ("basic", m.auth_basic);
                     ("api_key", m.auth_api_key);
                     ("headers", m.auth_headers);
                     ("none", m.auth_none);
                   ]);
              auth_fields "bearer"
                [
                  key_field ~id:"f-bearer" m.credential "bearer_token"
                    ~optional:false
                    ~extra_hint:
                      [
                        span
                          [ class_ "mono" ]
                          [ txt "Authorization: Bearer <credential>" ];
                        (if keys = [] then br [] else null []);
                      ];
                ];
              auth_fields "basic"
                [
                  div
                    [ class_ "row even" ]
                    [
                      key_field ~id:"f-basic-user" m.username_credential
                        "basic_username" ~optional:false;
                      field ~id:"f-basic-password" m.password_credential
                        (key_select ~id:"f-basic-password" "basic_password"
                           ~optional:true);
                    ];
                ];
              auth_fields "api_key"
                [
                  key_field ~id:"f-api-key" m.credential "api_key"
                    ~optional:false;
                  div
                    [ class_ "row even" ]
                    [
                      field ~id:"f-api-header" m.header
                        (text_input ~mono:true
                           ~value_:(f_or "api_header" "Authorization")
                           ~id:"f-api-header" "api_header");
                      field ~id:"f-api-prefix" m.prefix
                        (text_input ~mono:true ~value_:(f "api_prefix")
                           ~id:"f-api-prefix" "api_prefix");
                    ];
                ];
              auth_fields "headers"
                [
                  field ~id:"f-headers" m.headers
                    ~hint:[ txt "%s" m.headers_hint ]
                    (textarea
                       [
                         class_ "input mono";
                         id "f-headers";
                         name "headers";
                         rows 3;
                       ]
                       "%s" (f "headers"));
                ];
              auth_fields "none" [ p [ class_ "t2" ] [ txt "%s" m.none_hint ] ];
            ];
        ];
      box
        ~head:
          [
            txt "%s" m.substitutions;
            span [ class_ "t3" ] [ txt "%s" m.optional ];
          ]
        [
          box_body
            [
              field ~id:"f-subs" m.rules
                ~hint:
                  [
                    txt "%s %s " m.rules_hint m.for_example;
                    mono "GITHUB_TOKEN __gh__ header";
                  ]
                (textarea
                   [
                     class_ "input mono";
                     id "f-subs";
                     name "substitutions";
                     rows 2;
                   ]
                   "%s" (f "substitutions"));
              field ~id:"f-sub-headers" m.substitution_headers
                ~hint:[ txt "%s" m.substitution_headers_hint ]
                (text_input ~mono:true ~value_:(f "substitution_headers")
                   ~id:"f-sub-headers" "substitution_headers");
              field ~id:"f-sub-query" m.substitution_query_params
                ~hint:[ txt "%s" m.substitution_query_params_hint ]
                (text_input ~mono:true
                   ~value_:(f "substitution_query_params")
                   ~id:"f-sub-query" "substitution_query_params");
            ];
        ];
      div
        [ class_ "form-foot" ]
        [
          a
            [ class_ "btn"; href "/vaults/%s/services" v.name ]
            [ txt "%s" m.cancel ];
          submit ~primary:true m.save;
        ];
    ]

let lines s =
  String.split_on_char '\n' s |> List.map String.trim |> List.filter (( <> ) "")

(* The form, as the JSON that the Web API takes, so that both validate the
   same way. *)
let service_json fields =
  let f = field_or fields in
  let opt k = match String.trim (f k) with "" -> `Null | s -> `String s in
  let auth =
    match f "auth_type" with
    | "basic" ->
        `Assoc
          [
            ("type", `String "basic");
            ("username", `String (f "basic_username"));
            ("password", opt "basic_password");
          ]
    | "api_key" ->
        `Assoc
          [
            ("type", `String "api_key");
            ("key", `String (f "api_key"));
            ("header", `String (f "api_header"));
            ("prefix", `String (f "api_prefix"));
          ]
    | "headers" ->
        `Assoc
          [
            ("type", `String "headers");
            ( "headers",
              `Assoc
                (List.filter_map
                   (fun l ->
                     match String.index_opt l ':' with
                     | Some i ->
                         Some
                           ( String.trim (String.sub l 0 i),
                             `String
                               (String.trim
                                  (String.sub l (i + 1)
                                     (String.length l - i - 1))) )
                     | None -> None)
                   (lines (f "headers"))) );
          ]
    | "none" -> `Assoc [ ("type", `String "none") ]
    | _ ->
        `Assoc
          [ ("type", `String "bearer"); ("token", `String (f "bearer_token")) ]
  in
  let substitutions =
    List.map
      (fun l ->
        match String.split_on_char ' ' l |> List.filter (( <> ) "") with
        | key :: placeholder :: rest ->
            `Assoc
              ([ ("key", `String key); ("placeholder", `String placeholder) ]
              @
              match rest with
              | places :: _ ->
                  [
                    ( "in",
                      `List
                        (List.map
                           (fun s -> `String (String.trim s))
                           (String.split_on_char ',' places)) );
                  ]
              | [] -> [])
        | _ -> `Assoc [ ("key", `String l) ])
      (lines (f "substitutions"))
  in
  let names k =
    `List
      (String.split_on_char ',' (f k)
      |> List.map String.trim
      |> List.filter (( <> ) "")
      |> List.map (fun s -> `String s))
  in
  let port =
    match String.trim (f "port") with
    | "" -> `Null
    | s -> (
        match int_of_string_opt s with Some p -> `Int p | None -> `String s)
  in
  `Assoc
    [
      ("name", `String (String.trim (f "name")));
      ("host", `String (String.trim (f "host")));
      ("port", port);
      ("path_prefix", opt "path_prefix");
      ("auth", auth);
      ("substitutions", `List substitutions);
      ("substitution_headers", names "substitution_headers");
      ("substitution_query_params", names "substitution_query_params");
      ("enabled", `Bool (field_value fields "enabled" = Some "on"));
    ]

let vault_keys (t : t) (v : Store.vault) =
  Lwt.map
    (function
      | Ok cs -> List.map (fun (c : Store.credential) -> c.key) cs
      | Error _ -> [])
    (Store.list_credentials t.store ~vault_id:v.id)

(* The choice of a template from the catalog, above the form of a new
   service: a GET form, so that it works without JavaScript. *)
let template_form req (v : Store.vault) ~current =
  let m = msgs req in
  form
    [
      method_ `GET;
      action "/vaults/%s/services/new" v.name;
      class_ "inline-form";
    ]
    [
      field ~id:"f-template" m.template
        (select_input ~id:"f-template" "template"
           (option [ value "" ] "(%s)" m.none_
           :: List.map
                (fun (e : Keystile_catalog.entry) ->
                  let n = e.service.name in
                  option
                    [ value "%s" n; (if n = current then selected else null_) ]
                    "%s" e.title)
                Keystile_catalog.all));
      submit ~primary:false m.use_template;
    ]

(* The page of the service form: a new service, or one to edit. *)
let service_page (t : t) req (v : Store.vault) ~keys ~existing ?error
    ?(template = "") ?template_docs fields =
  let m = msgs req in
  let title_text, action_path =
    match existing with
    | None -> (m.add_service, Printf.sprintf "/vaults/%s/services" v.name)
    | Some n ->
        (m.edit_service n, Printf.sprintf "/vaults/%s/services/%s" v.name n)
  in
  vault_page t req v Services ~width:Form title_text
    [
      page_head
        ~ctx:
          [
            span
              [ class_ "ctx" ]
              [
                txt "%s" v.name;
                span [ class_ "sep" ] [ txt "/" ];
                a [ href "/vaults/%s/services" v.name ] [ txt "%s" m.services ];
              ];
          ]
        title_text;
      (if existing = None then template_form req v ~current:template
       else null []);
      (match template_docs with
      | Some (title, url) ->
          p
            [ class_ "notice" ]
            [
              txt "%s " (m.template_filled title);
              a [ href "%s" url; rel "noreferrer" ] [ txt "%s" url ];
            ]
      | None -> null []);
      service_form req v ~keys ~action_path ?error fields;
    ]

let get_new_service (t : t) req =
  with_vault t req (fun v ->
      let* keys = vault_keys t v in
      match Dream.query req "template" with
      | None | Some "" -> service_page t req v ~keys ~existing:None []
      | Some name -> (
          match Keystile_catalog.find name with
          | Some e ->
              service_page t req v ~keys ~existing:None ~template:name
                ~template_docs:(e.title, e.docs_url) (service_fields e.service)
          | None ->
              service_page t req v ~keys ~existing:None
                ~error:((msgs req).unknown_template name)
                []))

let save_service (t : t) req ~existing =
  with_vault t req (fun v ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let* keys = vault_keys t v in
      (* What was submitted, so that nothing typed is lost. *)
      let again error = service_page t req v ~keys ~existing ~error fields in
      let unnamed key = function
        | Substitution.Header -> (msgs req).unnamed_headers key
        | Substitution.Query | Substitution.Body ->
            (msgs req).unnamed_query_params key
      in
      match Json.service_of_json ~unnamed (service_json fields) with
      | Error e -> again e
      | Ok s -> (
          let* r =
            match existing with
            | None -> Store.create_service t.store ~vault_id:v.id s
            | Some n -> Store.replace_service t.store ~vault_id:v.id n s
          in
          match r with
          | Ok _ -> see_other req (Printf.sprintf "/vaults/%s/services" v.name)
          | Error e -> again (Store.error_message e)))

let post_services t req = save_service t req ~existing:None

let get_edit_service (t : t) req =
  with_vault t req (fun v ->
      ok req
        (Store.get_service t.store ~vault_id:v.id (Dream.param req "service"))
        (fun s ->
          let* keys = vault_keys t v in
          service_page t req v ~keys ~existing:(Some s.service.name)
            (service_fields s.service)))

let post_service t req =
  save_service t req ~existing:(Some (Dream.param req "service"))

let post_toggle_service (t : t) req =
  with_vault t req (fun v ->
      let name = Dream.param req "service" in
      ok req (Store.get_service t.store ~vault_id:v.id name) (fun s ->
          let sv = s.service in
          match
            Service.make ~name:sv.name
              ~host:(Host_pattern.to_string sv.rule.host)
              ?port:sv.rule.port ?path_prefix:sv.rule.path_prefix ~auth:sv.auth
              ~substitutions:sv.substitutions
              ~substitution_headers:sv.substitution_headers
              ~substitution_query_params:sv.substitution_query_params
              ~enabled:(not sv.enabled) ()
          with
          | Error e -> error_page req e
          | Ok updated ->
              ok req (Store.replace_service t.store ~vault_id:v.id name updated)
                (fun _ ->
                  see_other req (Printf.sprintf "/vaults/%s/services" v.name))))

let post_delete_service (t : t) req =
  with_vault t req (fun v ->
      ok req
        (Store.delete_service t.store ~vault_id:v.id
           (Dream.param req "service"))
        (fun () -> see_other req (Printf.sprintf "/vaults/%s/services" v.name)))

(* Credentials *)

(* The state of an OAuth credential in the list: when its access token
   expires, or why refreshing fails, with a link to set it again. *)
(* Where an OAuth credential is set again: the form that connects it, for
   one that was connected, else the one that pastes a refresh token. *)
let set_again_link (m : I18n.t) (v : Store.vault) (c : Store.credential)
    (o : Store.oauth_info) =
  let key = Uri.pct_encode ~component:`Query_value c.key in
  match o.authorize_url with
  | Some _ ->
      a
        [ href "/vaults/%s/credentials?connect=%s#connect-oauth" v.name key ]
        [ txt "%s" m.connect_again ]
  | None ->
      a
        [ href "/vaults/%s/credentials?oauth=%s#new-oauth" v.name key ]
        [ txt "%s" m.set_again ]

let oauth_state (m : I18n.t) (v : Store.vault) (c : Store.credential)
    (o : Store.oauth_info) =
  let again = set_again_link m v c o in
  match (o.stopped, o.last_error) with
  | true, e ->
      span
        [ class_ "sub err" ]
        [ txt "%s" (m.oauth_stopped (Option.value e ~default:"")); sep; again ]
  | false, Some e -> span [ class_ "sub err" ] [ txt "%s" (m.oauth_failing e) ]
  | false, None -> (
      match o.expires_at with
      | Some t ->
          span [ class_ "sub" ] [ txt "%s " m.oauth_expires; time_node t ]
      | None -> span [ class_ "sub" ] [ txt "%s" m.oauth_no_expiry ])

(* The form of an OAuth credential. [values] fill it again after an error,
   or from the credential that is set again; secrets are never filled. *)
let oauth_box req ?error (m : I18n.t) (v : Store.vault) values =
  let f k = Option.value (List.assoc_opt k values) ~default:"" in
  let token_auth = match f "token_auth" with "" -> "none" | a -> a in
  let base = Printf.sprintf "/vaults/%s/credentials" v.name in
  create_box req ?error ~anchor:"new-oauth" ~head:m.add_oauth_credential
    ~label:m.save ~cancel:base (base ^ "/oauth")
    [
      p [ class_ "hint" ] [ txt "%s" m.oauth_lede ];
      div
        [ class_ "row even" ]
        [
          field ~id:"o-key" m.key
            ~hint:[ txt "%s" m.key_hint ]
            (text_input ~mono:true ~required_:true ~id:"o-key" ~value_:(f "key")
               ~extra:[ autocomplete `off; spellcheck false ]
               "key");
          field ~id:"o-client-id" m.client_id
            (text_input ~mono:true ~required_:true ~id:"o-client-id"
               ~value_:(f "client_id")
               ~extra:[ autocomplete `off; spellcheck false ]
               "client_id");
        ];
      field ~id:"o-token-url" m.token_url
        ~hint:[ txt "%s" m.token_url_hint ]
        (text_input ~mono:true ~required_:true ~id:"o-token-url"
           ~value_:(f "token_url")
           ~extra:
             [
               type_ "url";
               autocomplete `off;
               spellcheck false;
               placeholder "https://";
             ]
           "token_url");
      div
        [ class_ "row even" ]
        [
          field ~id:"o-token-auth" m.token_auth
            (select_input ~id:"o-token-auth" "token_auth"
               (List.map
                  (fun (value_, label_) ->
                    option
                      [
                        value "%s" value_;
                        (if value_ = token_auth then selected else null_);
                      ]
                      "%s" label_)
                  [
                    ("none", m.token_auth_none);
                    ("basic", m.token_auth_basic);
                    ("post", m.token_auth_post);
                  ]));
          field ~id:"o-client-secret" m.client_secret
            ~hint:[ txt "%s" m.client_secret_hint ]
            (input
               [
                 type_ "password";
                 class_ "input mono";
                 id "o-client-secret";
                 name "client_secret";
                 autocomplete `off;
               ]);
        ];
      div
        [ class_ "row even" ]
        [
          field ~id:"o-scopes" m.scopes
            ~hint:[ txt "%s" m.scopes_hint ]
            (text_input ~mono:true ~id:"o-scopes" ~value_:(f "scopes")
               ~extra:[ autocomplete `off; spellcheck false ]
               "scopes");
          field ~id:"o-refresh-token" m.refresh_token
            ~hint:[ txt "%s" m.refresh_token_hint ]
            (input
               [
                 type_ "password";
                 class_ "input mono";
                 id "o-refresh-token";
                 name "refresh_token";
                 required;
                 autocomplete `off;
               ]);
        ];
    ]

(* The form that connects an OAuth credential through the provider's consent
   page. It is not boosted: htmx cannot follow a redirect to the provider. *)
let connect_box req ?error (m : I18n.t) (v : Store.vault) ~redirect_uri values =
  let f k = Option.value (List.assoc_opt k values) ~default:"" in
  let token_auth = match f "token_auth" with "" -> "none" | a -> a in
  let base = Printf.sprintf "/vaults/%s/credentials" v.name in
  create_box req ?error ~anchor:"connect-oauth"
    ~form_attrs:[ Hx.boost false ]
    ~head:m.connect_provider ~label:m.connect ~cancel:base (base ^ "/connect")
    [
      p [ class_ "hint" ] [ txt "%s" m.connect_lede ];
      field ~id:"k-redirect" m.redirect_url
        ~hint:[ txt "%s" m.redirect_url_hint ]
        (copy_field m ~id:"k-redirect" (Uri.to_string redirect_uri));
      div
        [ class_ "row even" ]
        [
          field ~id:"k-key" m.key
            ~hint:[ txt "%s" m.key_hint ]
            (text_input ~mono:true ~required_:true ~id:"k-key" ~value_:(f "key")
               ~extra:[ autocomplete `off; spellcheck false ]
               "key");
          field ~id:"k-client-id" m.client_id
            (text_input ~mono:true ~required_:true ~id:"k-client-id"
               ~value_:(f "client_id")
               ~extra:[ autocomplete `off; spellcheck false ]
               "client_id");
        ];
      field ~id:"k-authorize-url" m.authorize_url
        ~hint:[ txt "%s" m.authorize_url_hint ]
        (text_input ~mono:true ~required_:true ~id:"k-authorize-url"
           ~value_:(f "authorize_url")
           ~extra:
             [
               type_ "url";
               autocomplete `off;
               spellcheck false;
               placeholder "https://";
             ]
           "authorize_url");
      field ~id:"k-token-url" m.token_url
        ~hint:[ txt "%s" m.token_url_hint ]
        (text_input ~mono:true ~required_:true ~id:"k-token-url"
           ~value_:(f "token_url")
           ~extra:
             [
               type_ "url";
               autocomplete `off;
               spellcheck false;
               placeholder "https://";
             ]
           "token_url");
      div
        [ class_ "row even" ]
        [
          field ~id:"k-token-auth" m.token_auth
            (select_input ~id:"k-token-auth" "token_auth"
               (List.map
                  (fun (value_, label_) ->
                    option
                      [
                        value "%s" value_;
                        (if value_ = token_auth then selected else null_);
                      ]
                      "%s" label_)
                  [
                    ("none", m.token_auth_none);
                    ("basic", m.token_auth_basic);
                    ("post", m.token_auth_post);
                  ]));
          field ~id:"k-client-secret" m.client_secret
            ~hint:[ txt "%s" m.client_secret_hint ]
            (input
               [
                 type_ "password";
                 class_ "input mono";
                 id "k-client-secret";
                 name "client_secret";
                 autocomplete `off;
               ]);
        ];
      field ~id:"k-scopes" m.scopes
        ~hint:[ txt "%s" m.scopes_hint ]
        (text_input ~mono:true ~id:"k-scopes" ~value_:(f "scopes")
           ~extra:[ autocomplete `off; spellcheck false ]
           "scopes");
    ]

let credentials_tab (t : t) ?error ?form_error ?oauth_error ?(oauth_values = [])
    ?connect_error ?(connect_values = []) req (v : Store.vault) =
  let m = msgs req in
  let edits = can req Role.Member in
  ok req (Store.list_credentials t.store ~vault_id:v.id) (fun cs ->
      (* ?connect=KEY: the connecting form filled from that credential. *)
      let connect_values =
        match (connect_values, Dream.query req "connect") with
        | [], Some key -> (
            match
              List.find_opt (fun (c : Store.credential) -> c.key = key) cs
            with
            | Some { oauth = Some o; _ } ->
                [
                  ("key", key);
                  ("authorize_url", Option.value o.authorize_url ~default:"");
                  ("token_url", o.client.token_url);
                  ("client_id", o.client.client_id);
                  ( "token_auth",
                    Keystile_oauth.Oauth.string_of_token_auth
                      o.client.token_auth );
                  ("scopes", Option.value o.client.scopes ~default:"");
                ]
            | _ -> [])
        | values, _ -> values
      in
      (* ?oauth=KEY: the form filled from that OAuth credential. *)
      let oauth_values =
        match (oauth_values, Dream.query req "oauth") with
        | [], Some key -> (
            match
              List.find_opt (fun (c : Store.credential) -> c.key = key) cs
            with
            | Some { oauth = Some o; _ } ->
                [
                  ("key", key);
                  ("token_url", o.client.token_url);
                  ("client_id", o.client.client_id);
                  ( "token_auth",
                    Keystile_oauth.Oauth.string_of_token_auth
                      o.client.token_auth );
                  ("scopes", Option.value o.client.scopes ~default:"");
                ]
            | _ -> [])
        | values, _ -> values
      in
      vault_page t req v Credentials m.credentials
        [
          page_head
            ~ctx:[ vault_ctx v ]
            ~count:(List.length cs)
            ?action:
              (if edits then
                 Some
                   (div
                      [ class_ "actions" ]
                      ((match t.connect_callback with
                         | Some _ ->
                             [
                               a
                                 [ class_ "btn"; href "#connect-oauth" ]
                                 [ txt "%s" m.connect_provider ];
                             ]
                         | None -> [])
                      @ [
                          a
                            [ class_ "btn"; href "#new-oauth" ]
                            [ txt "%s" m.add_oauth_credential ];
                          add_button m.set_credential;
                        ]))
               else None)
            m.credentials;
          error_opt error;
          (if not edits then null []
           else
             create_box req ?error:form_error ~head:m.set_credential
               ~label:m.save
               ~cancel:(Printf.sprintf "/vaults/%s/credentials" v.name)
               (Printf.sprintf "/vaults/%s/credentials" v.name)
               [
                 div
                   [ class_ "row even" ]
                   [
                     field ~id:"c-key" m.key
                       ~hint:[ txt "%s" m.key_hint ]
                       (text_input ~mono:true ~required_:true ~id:"c-key"
                          ~extra:[ autocomplete `off; spellcheck false ]
                          "key");
                     field ~id:"c-value" m.value
                       ~hint:[ txt "%s" m.value_hint ]
                       (input
                          [
                            type_ "password";
                            class_ "input mono";
                            id "c-value";
                            name "value";
                            required;
                            autocomplete `off;
                          ]);
                   ];
               ]);
          (if not edits then null []
           else oauth_box req ?error:oauth_error m v oauth_values);
          (match t.connect_callback with
          | Some redirect_uri when edits ->
              connect_box req ?error:connect_error m v ~redirect_uri
                connect_values
          | _ -> null []);
          box
            [
              (if cs = [] then
                 empty_state m.no_credentials m.no_credentials_hint
               else
                 list_table ~cls:"list fixed-sm"
                   ~head:
                     [
                       th_ ~cls:"col-name" m.key;
                       th_ ~cls:"hide-sm" m.kind;
                       th_ m.updated;
                       th_menu m;
                     ]
                   (List.map
                      (fun (c : Store.credential) ->
                        tr []
                          [
                            td
                              [ class_ "col-name" ]
                              [
                                span [ class_ "name mono" ] [ txt "%s" c.key ];
                                (match c.oauth with
                                | Some _ ->
                                    span [ class_ "tag" ] [ txt "OAuth" ]
                                | None -> null []);
                                (* A proxy sees the type, not the client
                                   or the state. *)
                                (match c.oauth with
                                | Some o when edits -> oauth_state m v c o
                                | _ -> null []);
                                span
                                  [ class_ "sub only-sm" ]
                                  [ time_node c.updated_at ];
                              ];
                            td
                              [ class_ "hide-sm" ]
                              [
                                txt "%s"
                                  (match c.oauth with
                                  | Some _ -> "OAuth"
                                  | None -> m.static_credential);
                              ];
                            td
                              [ class_ "col-time hide-sm" ]
                              [ time_node c.updated_at ];
                            (if not edits then td [ class_ "col-menu" ] []
                             else
                               row_menu m
                                 ((match c.oauth with
                                    | Some o -> [ set_again_link m v c o ]
                                    | None -> [])
                                 @ [
                                     menu_post req ~danger:true
                                       ~confirm:
                                         (m.confirm_delete_credential c.key)
                                       (Printf.sprintf
                                          "/vaults/%s/credentials/%s/delete"
                                          v.name c.key)
                                       m.delete;
                                   ]));
                          ])
                      cs));
            ];
        ])

let get_credentials t req = with_vault t req (credentials_tab t req)

let post_credentials (t : t) req =
  with_vault t req (fun v ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let key = String.trim (field_or fields "key") in
      let value = field_or fields "value" in
      let ciphertext =
        Crypto.seal t.dek
          ~context:(Store.credential_context ~vault_id:v.id ~key)
          value
      in
      let* r = Store.set_credential t.store ~vault_id:v.id ~key ~ciphertext in
      match r with
      | Ok () -> see_other req (Printf.sprintf "/vaults/%s/credentials" v.name)
      | Error e -> credentials_tab t ~form_error:(Store.error_message e) req v)

let post_oauth_credential (t : t) req =
  with_vault t req (fun v ->
      let m = msgs req in
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let f = field_or fields in
      let key = String.trim (f "key") in
      let opt k = match f k with "" -> None | s -> Some s in
      let* r =
        Api.set_oauth_credential t ~vault:v ~key
          {
            token_url = f "token_url";
            client_id = f "client_id";
            token_auth = opt "token_auth";
            client_secret = opt "client_secret";
            scopes = opt "scopes";
            refresh_token = f "refresh_token";
          }
      in
      let again oauth_error =
        let values =
          List.map
            (fun k -> (k, if k = "key" then key else f k))
            [ "key"; "token_url"; "client_id"; "token_auth"; "scopes" ]
        in
        credentials_tab t ~oauth_error ~oauth_values:values req v
      in
      match r with
      | Ok () -> see_other req (Printf.sprintf "/vaults/%s/credentials" v.name)
      | Error (`Invalid e) -> again e
      | Error (`Refresh code) -> again (m.oauth_refresh_failed code)
      | Error (`Store e) -> again (Store.error_message e))

(* Connecting an OAuth credential. The flow's cookie is SameSite=Lax, as
   OpenID Connect's: the provider sends the browser back from another site. *)

let connect_cookie = "keystile_oauth_connect"

let post_connect_credential (t : t) req =
  if t.connect_callback = None then Dream.empty `Not_Found
  else
    with_vault t req (fun v ->
        let* fields = form_fields req in
        let fields = Option.value fields ~default:[] in
        let f = field_or fields in
        let key = String.trim (f "key") in
        let opt k = match f k with "" -> None | s -> Some s in
        let* r =
          Api.connect_start t ~user_id:(current_user req).id
            ~session_hash:
              (Crypto.hash_token (Option.get (Dream.field req token_field)))
            ~vault:v
            {
              authorize_url = f "authorize_url";
              connect_key = key;
              connect_token_url = f "token_url";
              connect_client_id = f "client_id";
              connect_token_auth = opt "token_auth";
              connect_client_secret = opt "client_secret";
              connect_scopes = opt "scopes";
            }
        in
        match r with
        | Ok (cookie_key, uri) ->
            Dream.info (fun log ->
                log "OAuth: connecting %s in vault %s" key v.name);
            let* resp = see_other req (Uri.to_string uri) in
            Dream.set_cookie ~encrypt:false ~http_only:true
              ~same_site:(Some `Lax) ~secure:(secure t req) ~path:(Some "/")
              ~max_age:(float_of_int Api.connect_lifetime)
              resp req connect_cookie cookie_key;
            Lwt.return resp
        | Error e ->
            let values =
              List.map
                (fun k -> (k, if k = "key" then key else f k))
                [
                  "key";
                  "authorize_url";
                  "token_url";
                  "client_id";
                  "token_auth";
                  "scopes";
                ]
            in
            let message =
              match e with `Invalid e -> e | `Store e -> Store.error_message e
            in
            credentials_tab t ~connect_error:message ~connect_values:values req
              v)

(* The callback of an approval: no UI session comes along, so the page holds
   the session's CSRF token and the key of the approval, and its button, a
   POST from this page with the session's cookie, finishes it. The page is not
   stored. *)
let connect_error_message (m : I18n.t) = function
  | `No_flow -> (`Forbidden, m.connect_no_flow)
  | `State -> (`Forbidden, m.connect_state)
  | `Provider code -> (`Bad_Request, m.connect_refused code)
  | `Exchange code -> (`Bad_Gateway, m.connect_exchange_failed code)
  | `No_refresh_token -> (`Bad_Gateway, m.connect_no_refresh_token)
  | `Gone -> (`Gone, m.connect_gone)
  | `Not_allowed -> (`Forbidden, m.vault_not_allowed)
  | `Store e -> (`Internal_Server_Error, Store.error_message e)

let proposal_path (b : Api.approval_back) =
  Printf.sprintf "/vaults/%s/proposals/%s" b.back_vault b.back_proposal

let approval_callback_page (t : t) req back r =
  let m = msgs req in
  ignore t;
  let back_link =
    match back with Some b -> proposal_path b | None -> "/vaults"
  in
  match r with
  | Ok (key, (f : Api.approval_flow)) ->
      Dream.info (fun log ->
          log "OAuth: the provider answered for proposal %s in vault %s"
            f.af_proposal_id f.af_vault_name);
      respond
        ~headers:[ ("Cache-Control", "no-store") ]
        (page req ~width:Narrow m.approval_finish_title
           [
             h1 [] [ txt "%s" m.approval_finish_title ];
             HTML.p
               [ class_ "t2" ]
               [ txt "%s" (m.approval_finish_lede f.af_key) ];
             form
               [
                 method_ `POST; action "%s/connected" back_link; Hx.boost false;
               ]
               [
                 input [ type_ "hidden"; name "csrf"; value "%s" f.af_csrf ];
                 input [ type_ "hidden"; name "approval"; value "%s" key ];
                 actions_row
                   [
                     submit m.approve;
                     a
                       [ class_ "btn"; href "%s" back_link ]
                       [ txt "%s" m.cancel ];
                   ];
               ];
           ])
  | Error e ->
      let status, message = connect_error_message m e in
      Dream.warning (fun log ->
          log "OAuth: approving a proposal failed at the provider: %s"
            (match e with
            | `Provider c -> "the provider sent " ^ c
            | `Store e -> Store.error_message e
            | _ -> "no flow"));
      respond ~status
        (page req m.connect_failed
           [
             h1 [] [ txt "%s" m.connect_failed ];
             error_box message;
             HTML.p [] [ txt "%s" m.approval_not_saved ];
             HTML.p []
               [
                 a
                   [ class_ "btn"; href "%s" back_link ]
                   [ txt "%s" m.back_to_proposal ];
               ];
           ])

(* The provider sends the browser back here. Its Strict session cookie does
   not come along, so the flow says who started it; the page that follows
   moves on by itself, and the cookie comes with that. *)
let get_oauth_callback (t : t) req =
  let m = msgs req in
  match t.connect_callback with
  | None -> Dream.empty `Not_Found
  | Some _ -> (
      let* approval = Api.approval_connect_callback t (Dream.all_queries req) in
      match approval with
      | Some (back, r) -> approval_callback_page t req back r
      | None ->
          let flow =
            Dream.cookie ~decrypt:false ~secure:(secure t req) req
              connect_cookie
          in
          let* vault, r = Api.connect_finish t ~flow (Dream.all_queries req) in
          let back =
            match vault with
            | Some name -> Printf.sprintf "/vaults/%s/credentials" name
            | None -> "/vaults"
          in
          let* resp =
            match r with
            | Ok key ->
                Dream.info (fun log ->
                    log "OAuth: connected %s in vault %s" key
                      (Option.value vault ~default:""));
                respond
                  (page req m.credentials
                     [
                       meta [ http_equiv `refresh; content "0;url=%s" back ];
                       p [] [ a [ href "%s" back ] [ txt "%s" m.continue ] ];
                     ])
            | Error e ->
                let status, message =
                  match e with
                  (* No cookie, and no approval waits for the state: the
                     browser may come back from an approval too late, or
                     again. *)
                  | `No_flow when flow = None ->
                      (`Forbidden, m.connect_or_approval_gone)
                  | `No_flow -> (`Forbidden, m.connect_no_flow)
                  | `State -> (`Forbidden, m.connect_state)
                  | `Provider code -> (`Bad_Request, m.connect_refused code)
                  | `Exchange code ->
                      (`Bad_Gateway, m.connect_exchange_failed code)
                  | `No_refresh_token ->
                      (`Bad_Gateway, m.connect_no_refresh_token)
                  | `Gone -> (`Gone, m.connect_gone)
                  | `Not_allowed -> (`Forbidden, m.vault_not_allowed)
                  | `Store e -> (`Internal_Server_Error, Store.error_message e)
                in
                Dream.warning (fun log ->
                    log "OAuth: connecting failed: %s"
                      (match e with
                      | `No_flow -> "no flow"
                      | `State -> "wrong state"
                      | `Provider c -> "the provider sent " ^ c
                      | `Exchange c -> "the token endpoint answered " ^ c
                      | `No_refresh_token -> "no refresh token"
                      | `Gone -> "the vault or the user is gone"
                      | `Not_allowed -> "the user may no longer set credentials"
                      | `Store e -> Store.error_message e));
                respond ~status
                  (page req m.connect_failed
                     [
                       h1 [] [ txt "%s" m.connect_failed ];
                       error_box message;
                       p []
                         [
                           a
                             [ class_ "btn"; href "%s" back ]
                             [
                               txt "%s"
                                 (if vault = None then m.continue
                                  else m.back_to_credentials);
                             ];
                         ];
                     ])
          in
          Dream.drop_cookie ~path:(Some "/") ~secure:(secure t req) resp req
            connect_cookie;
          Lwt.return resp)

let post_delete_credential (t : t) req =
  with_vault t req (fun v ->
      let* r =
        Store.delete_credential t.store ~vault_id:v.id
          ~key:(Dream.param req "key")
      in
      match r with
      | Ok () -> see_other req (Printf.sprintf "/vaults/%s/credentials" v.name)
      | Error e -> credentials_tab t ~error:(Store.error_message e) req v)

(* Access: the agents that may use a vault *)

let agent_name_cell (agent : Store.agent) =
  td
    [ class_ "col-name" ]
    [
      a [ class_ "name"; href "/agents/%s" agent.name ] [ txt "%s" agent.name ];
      (if agent.description = "" then null []
       else span [ class_ "sub" ] [ txt "%s" agent.description ]);
    ]

(* Owners manage every agent; members, the agents whose vaults they are all
   members or admins of (see [Store.manages_agent]). *)
let managed_agents (t : t) req agents =
  let user = current_user req in
  Lwt_list.filter_s
    (fun (a : Store.agent) ->
      Lwt.map
        (function Ok b -> b | Error _ -> false)
        (Store.manages_agent t.store ~user ~agent_id:a.id))
    agents

(* Access can be given only to an agent that the user manages: see
   [post_vault_agents]. *)
let vault_agents_tab (t : t) ?error req (v : Store.vault) =
  let m = msgs req in
  let edits = can req Role.Member in
  ok req (agents_of_vault t v) (fun (all, with_access) ->
      let* others =
        if not edits then Lwt.return []
        else
          managed_agents t req
            (List.filter
               (fun (a : Store.agent) ->
                 not
                   (List.exists
                      (fun (b : Store.agent) -> a.id = b.id)
                      with_access))
               all)
      in
      vault_page t req v Access m.access
        [
          page_head
            ~ctx:[ vault_ctx v ]
            ~count:(List.length with_access)
            ?action:
              (if others = [] then None else Some (add_button m.give_access))
            m.access;
          error_opt error;
          (if others = [] then null []
           else
             create_box req ~head:m.give_access ~label:m.add
               ~cancel:(Printf.sprintf "/vaults/%s/agents" v.name)
               (Printf.sprintf "/vaults/%s/agents" v.name)
               [
                 field ~cls:"field short" ~id:"a-agent" m.agent
                   (select_input ~id:"a-agent" "agent"
                      (List.map
                         (fun (a : Store.agent) ->
                           option [ value "%s" a.name ] "%s" a.name)
                         others));
               ]);
          box
            [
              (if with_access = [] then empty_state m.no_access m.no_access_hint
               else
                 list_table
                   ~head:[ th_ ~cls:"col-name" m.name_; th_menu m ]
                   (List.map
                      (fun (a : Store.agent) ->
                        tr []
                          [
                            agent_name_cell a;
                            (if not edits then td [ class_ "col-menu" ] []
                             else
                               row_menu m
                                 [
                                   menu_post req ~danger:true
                                     ~confirm:
                                       (m.confirm_remove_access ~agent:a.name
                                          ~vault:v.name)
                                     (Printf.sprintf
                                        "/vaults/%s/agents/%s/delete" v.name
                                        a.name)
                                     m.remove_access;
                                 ]);
                          ])
                      with_access));
            ];
        ])

let get_vault_agents t req = with_vault t req (vault_agents_tab t req)

(* The agent, for a user who manages it. *)
let managed_agent (t : t) req name =
  let not_managed () =
    error_page req ~status:`Forbidden (msgs req).agent_not_managed
  in
  Api.rechecked
    ~only:(function Store.Lacks (Manages _) -> true | _ -> false)
    ~otherwise:not_managed
    (fun f ->
      ok req (Store.get_agent t.store name) (fun a ->
          ok req
            (Store.manages_agent t.store ~user:(current_user req) ~agent_id:a.id)
            (fun yes ->
              if yes then Store.requiring (Manages a.id) (fun () -> f a)
              else not_managed ())))

let post_vault_agents (t : t) req =
  with_vault t req (fun v ->
      let* fields = form_fields req in
      let name =
        Option.bind fields (fun f -> field_value f "agent")
        |> Option.value ~default:""
      in
      managed_agent t req name (fun a ->
          ok req (Store.grant t.store ~agent_id:a.id ~vault_id:v.id) (fun () ->
              see_other req (Printf.sprintf "/vaults/%s/agents" v.name))))

let post_delete_vault_agent (t : t) req =
  with_vault t req (fun v ->
      ok req
        (Store.get_agent t.store (Dream.param req "agent"))
        (fun a ->
          ok req
            (Store.revoke_grant t.store ~agent_id:a.id ~vault_id:v.id
               ~now:(t.now ()))
            (fun () ->
              see_other req (Printf.sprintf "/vaults/%s/agents" v.name))))

(* Log *)

(* A request as the agent sent it; the port only when it is not the
   scheme's. *)
let request_text (l : Store.log_entry) =
  let default_port =
    (l.scheme = "https" && l.port = 443) || (l.scheme = "http" && l.port = 80)
  in
  Printf.sprintf "%s %s://%s%s%s" l.meth l.scheme l.host
    (if default_port then "" else Printf.sprintf ":%d" l.port)
    l.path

let log_rows (m : I18n.t) (logs : Store.log_entry list) =
  if logs = [] then
    [ tr [] [ td [ colspan 3; class_ "t2" ] [ txt "%s" m.no_requests ] ] ]
  else
    List.map
      (fun (l : Store.log_entry) ->
        tr []
          [
            td [ class_ "col-time" ] [ time_node ~seconds:true l.time ];
            td []
              [
                span [ class_ "mono" ] [ txt "%s" (request_text l) ];
                span
                  [ class_ "sub" ]
                  ([ txt "%s" l.agent_name ]
                  @ (match (l.session_label, l.agent_token_name) with
                    | Some s, _ ->
                        [ sep; span [ class_ "mono" ] [ txt "%s" s ] ]
                    | None, Some n -> [ sep; txt "%s" (m.via_agent_token n) ]
                    | None, None -> [])
                  @
                  match l.service_name with
                  | Some s -> [ sep; txt "%s" s ]
                  | None -> []);
              ];
            td
              [ class_ "col-result" ]
              [
                span [ class_ "mono" ] [ txt "%d" l.status ];
                txt " %s" l.decision;
                (match l.error with
                | Some e -> span [ class_ "sub" ] [ txt "%s" e ]
                | None -> null []);
              ];
          ])
      logs

let log_filter req : Store.log_filter =
  let q k = match Dream.query req k with Some "" | None -> None | s -> s in
  {
    Store.default_filter with
    service = q "service";
    agent = q "agent";
    label = q "label";
    status = Option.bind (q "status") int_of_string_opt;
    limit = 100;
  }

let log_body (t : t) req (v : Store.vault) =
  Lwt.map
    (function Ok logs -> log_rows (msgs req) logs | Error _ -> [])
    (Store.list_logs t.store ~vault_id:v.id (log_filter req))

let get_log (t : t) req =
  let m = msgs req in
  with_vault t req (fun v ->
      let* rows = log_body t req v in
      let q k = Option.value (Dream.query req k) ~default:"" in
      let query =
        Dream.target req |> fun target ->
        match String.index_opt target '?' with
        | Some i -> String.sub target i (String.length target - i)
        | None -> ""
      in
      vault_page t req v Log m.log
        [
          page_head ~ctx:[ vault_ctx v ] m.log;
          form
            [
              method_ `GET; action "/vaults/%s/log" v.name; class_ "inline-form";
            ]
            [
              field ~id:"l-service" m.service
                (text_input ~value_:(q "service") ~id:"l-service" "service");
              field ~id:"l-agent" m.agent
                (text_input ~value_:(q "agent") ~id:"l-agent" "agent");
              field ~id:"l-label" m.session_label
                (text_input ~mono:true ~value_:(q "label") ~id:"l-label" "label");
              field ~id:"l-status" m.status
                (text_input ~mono:true ~value_:(q "status")
                   ~extra:[ inputmode `numeric ]
                   ~id:"l-status" "status");
              submit ~primary:false m.filter;
            ];
          box
            [
              div
                [ class_ "table-wrap" ]
                [
                  table
                    [ class_ "list log" ]
                    [
                      thead
                        [ class_ "hide-sm" ]
                        [
                          tr []
                            [
                              th_ m.time;
                              th_ m.request;
                              th_ ~cls:"col-result" m.result;
                            ];
                        ];
                      (* Newer rows arrive every 10 seconds. *)
                      tbody
                        [
                          Hx.get "/vaults/%s/log/rows%s" v.name query;
                          Hx.trigger "every 10s";
                          Hx.swap "innerHTML";
                        ]
                        rows;
                    ];
                ];
            ];
        ])

let get_log_rows (t : t) req =
  with_vault t req (fun v ->
      let* rows = log_body t req v in
      respond (null rows))

(* The record of administrative changes: the whole of it for owners, a
   vault's part for its admins. *)

(* The automatic refreshes of OAuth credentials are left out unless the box
   is checked, or the action is asked for by name; the refreshes that stopped
   are always there. *)
let audit_filter_of req ~vault_id ~viewer : Store.audit_filter =
  let q k = match Dream.query req k with Some "" | None -> None | s -> s in
  {
    Store.audit_filter with
    audit_vault_id = vault_id;
    audit_actor = q "actor";
    audit_action = q "action";
    audit_target = q "target";
    audit_before_id = Option.bind (q "before") int_of_string_opt;
    audit_limit = 100;
    audit_viewer = viewer;
    audit_hide_refresh = q "refresh" = None && q "action" = None;
  }

let audit_target_text (e : Store.audit_event) =
  match (e.event_target_name, e.event_target_id) with
  | Some n, _ | None, Some n -> e.event_target_kind ^ " " ^ n
  | None, None -> e.event_target_kind

let audit_rows (m : I18n.t) ~with_vault events =
  if events = [] then
    [ tr [] [ td [ colspan 4; class_ "t2" ] [ txt "%s" m.no_audit ] ] ]
  else
    List.map
      (fun (e : Store.audit_event) ->
        tr []
          [
            td [ class_ "col-time" ] [ time_node ~seconds:true e.event_time ];
            td
              [ class_ "col-action" ]
              [
                span [ class_ "mono" ] [ txt "%s" e.event_action ];
                span
                  [ class_ "sub" ]
                  ([ txt "%s" (audit_target_text e) ]
                  @
                  match e.event_vault_name with
                  | Some v when with_vault -> [ sep; txt "%s %s" m.vault v ]
                  | _ -> []);
              ];
            td []
              [
                txt "%s" e.actor.actor_label;
                span [ class_ "sub" ] [ txt "%s" e.actor.auth_kind ];
              ];
            td
              [ class_ "col-changes" ]
              [
                (match e.event_changes with
                | `Assoc [] | `Null -> null []
                | j ->
                    span
                      [ class_ "mono" ]
                      [ txt "%s" (Yojson.Safe.to_string j) ]);
              ];
          ])
      events

(* The filters, the table, and a link to the older rows. On /audit, the rows
   about what is inside a vault the owner has not joined are hidden, as the
   vault's pages are. *)
let audit_view (t : t) req ~path ~vault_id ~viewer ~with_vault k =
  let m = msgs req in
  let filter = audit_filter_of req ~vault_id ~viewer in
  ok req (Store.list_audit t.store filter) @@ fun events ->
  let q k = Option.value (Dream.query req k) ~default:"" in
  let older =
    match List.rev events with
    | last :: _ when List.length events >= filter.audit_limit ->
        let query =
          Dream.to_form_urlencoded
            (List.filter
               (fun (_, v) -> v <> "")
               [
                 ("actor", q "actor");
                 ("action", q "action");
                 ("target", q "target");
                 ("refresh", q "refresh");
                 ("before", string_of_int last.event_id);
               ])
        in
        p []
          [ a [ class_ "btn"; href "%s?%s" path query ] [ txt "%s" m.older ] ]
    | _ -> null []
  in
  [
    form
      [ method_ `GET; action "%s" path; class_ "inline-form" ]
      [
        field ~id:"a-actor" m.audit_actor
          (text_input ~value_:(q "actor") ~id:"a-actor" "actor");
        field ~id:"a-action" m.audit_action
          (text_input ~mono:true ~value_:(q "action") ~id:"a-action" "action");
        field ~id:"a-target" m.audit_target
          (text_input ~value_:(q "target") ~id:"a-target" "target");
        label
          [ class_ "check" ]
          [
            input
              [
                type_ "checkbox";
                name "refresh";
                value "on";
                (if q "refresh" = "" then null_ else checked);
              ];
            txt "%s" m.audit_show_refresh;
          ];
        submit ~primary:false m.filter;
      ];
    box
      [
        div
          [ class_ "table-wrap" ]
          [
            table
              [ class_ "list log" ]
              [
                thead
                  [ class_ "hide-sm" ]
                  [
                    tr []
                      [
                        th_ m.time;
                        th_ m.audit_action;
                        th_ m.audit_actor;
                        th_ m.audit_changes;
                      ];
                  ];
                tbody [] (audit_rows m ~with_vault events);
              ];
          ];
      ];
    older;
  ]
  |> k

let get_audit (t : t) req =
  let m = msgs req in
  audit_view t req ~path:"/audit" ~vault_id:None
    ~viewer:(Some (current_user req).id) ~with_vault:true
  @@ fun body ->
  render req ~place:(Outside Audit) m.audit
    (page_head ~lede:[ txt "%s" m.audit_hint ] m.audit :: body)

let get_activity (t : t) req =
  let m = msgs req in
  with_vault t req (fun v ->
      audit_view t req
        ~path:(Printf.sprintf "/vaults/%s/activity" v.name)
        ~vault_id:(Some v.id) ~viewer:None ~with_vault:false
      @@ fun body ->
      vault_page t req v Activity m.activity
        (page_head
           ~ctx:[ vault_ctx v ]
           ~lede:[ txt "%s" m.activity_hint ]
           m.activity
        :: body))

(* Members of a vault *)

let vault_role_name (m : I18n.t) = function
  | Role.Admin -> m.vault_role_admin
  | Member -> m.vault_role_member
  | Proxy -> m.vault_role_proxy

(* Admins of the vault and owners change the members; the others see them. *)
let members_tab (t : t) ?error ?form_error req (v : Store.vault) =
  let m = msgs req in
  let me = current_user req in
  let manage = can req Role.Admin || me.instance_role = Role.Owner in
  let base = Printf.sprintf "/vaults/%s/members" v.name in
  ok req (Store.list_members t.store ~vault_id:v.id) (fun ms ->
      let row (x : Store.member) =
        let menu =
          if not manage then td [ class_ "col-menu" ] []
          else
            row_menu m
              (List.filter_map
                 (fun r ->
                   if r = x.role then None
                   else
                     Some
                       (menu_post req
                          ?confirm:
                            (if
                               x.user_id = me.id && x.role = Role.Admin
                               && me.instance_role <> Role.Owner
                             then Some m.confirm_vault_demote_self
                             else None)
                          ~fields:
                            [
                              ("email", x.email);
                              ("role", Role.string_of_vault r);
                            ]
                          base
                          (m.make_role (vault_role_name m r))))
                 Role.vaults
              @ [
                  menu_hr;
                  menu_post req ~danger:true
                    ~confirm:
                      (if x.user_id = me.id then m.confirm_leave_vault
                       else m.confirm_remove_member x.email)
                    (Printf.sprintf "%s/%s/delete" base x.user_id)
                    m.remove_member;
                ])
        in
        tr []
          [
            td
              [ class_ "col-name" ]
              [
                span [ class_ "name" ] [ txt "%s" x.email ];
                (if x.user_id = me.id then
                   span [ class_ "tag" ] [ txt "%s" m.you ]
                 else null []);
                span
                  [ class_ "sub only-sm" ]
                  [ txt "%s" (vault_role_name m x.role) ];
              ];
            td [ class_ "hide-sm" ] [ txt "%s" (vault_role_name m x.role) ];
            td [ class_ "col-time hide-sm" ] [ time_node x.created_at ];
            menu;
          ]
      in
      vault_page t req v Members m.members
        [
          page_head
            ~ctx:[ vault_ctx v ]
            ~count:(List.length ms)
            ?action:(if manage then Some (add_button m.add_member) else None)
            m.members;
          error_opt error;
          (if manage then
             create_box req ?error:form_error ~head:m.add_member ~label:m.add
               ~cancel:base base
               [
                 div
                   [ class_ "row even" ]
                   [
                     field ~id:"m-email" m.email
                       (input
                          [
                            type_ "email";
                            class_ "input";
                            id "m-email";
                            name "email";
                            required;
                            autocomplete `off;
                          ]);
                     field ~id:"m-role" m.vault_role
                       ~hint:[ txt "%s" m.vault_role_hint ]
                       (select_input ~id:"m-role" "role"
                          (List.map
                             (fun r ->
                               option
                                 [
                                   value "%s" (Role.string_of_vault r);
                                   (if r = Role.Member then selected else null_);
                                 ]
                                 "%s" (vault_role_name m r))
                             Role.vaults));
                   ];
               ]
           else null []);
          box
            [
              (if ms = [] then empty_state m.no_members m.no_members_hint
               else
                 list_table ~cls:"list fixed-sm"
                   ~head:
                     [
                       th_ ~cls:"col-name" m.email;
                       th_ m.vault_role;
                       th_ m.created;
                       th_menu m;
                     ]
                   (List.map row ms));
            ];
        ])

let get_members t req = with_vault t req (members_tab t req)

(* Adds a member or changes the role. An owner who joins goes on to the
   vault's services. *)
let post_members (t : t) req =
  with_vault t req (fun v ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let me = current_user req in
      let email = String.trim (field_or fields "email") in
      let fail e = members_tab t ~form_error:e req v in
      match Role.vault_of_string (field_or fields "role") with
      | Error e -> fail e
      | Ok role -> (
          let* u = Store.find_user_by_email t.store email in
          match u with
          | Error e -> fail (Store.error_message e)
          | Ok None -> fail (Store.error_message (Store.Not_found "user"))
          | Ok (Some u) -> (
              let joined = u.id = me.id && vault_role_of req = None in
              let* r =
                Store.set_member t.store ~vault_id:v.id ~user_id:u.id ~role
                  ~created_by:(Some me.id)
              in
              match r with
              | Error e -> fail (Store.error_message e)
              | Ok _ ->
                  see_other req
                    (Printf.sprintf "/vaults/%s/%s" v.name
                       (if joined then "services" else "members")))))

let post_delete_member (t : t) req =
  with_vault t req (fun v ->
      let user = Dream.param req "user" in
      ok req
        (Store.remove_member t.store ~vault_id:v.id ~user_id:user
           ~now:(t.now ()))
        (fun () ->
          if user = (current_user req).id then see_other req "/vaults"
          else see_other req (Printf.sprintf "/vaults/%s/members" v.name)))

(* Vault settings *)

let settings_tab (t : t) ?error req (v : Store.vault) =
  let m = msgs req in
  vault_page t req v Vault_settings ~width:Form m.vault_settings
    [
      page_head ~ctx:[ vault_ctx v ] m.vault_settings;
      error_opt error;
      post_form req
        (Printf.sprintf "/vaults/%s/settings" v.name)
        [
          box
            ~head:[ txt "%s" m.basics ]
            [
              box_body
                [
                  field ~cls:"field short" ~id:"s-name" m.name_
                    ~hint:[ txt "%s" m.name_hint ]
                    (text_input ~required_:true ~value_:v.name ~id:"s-name"
                       "name");
                  policy_choices m ~prefix:"s-policy" v.policy;
                  label
                    [ class_ "switch" ]
                    [
                      input
                        [
                          type_ "checkbox";
                          role `switch;
                          name "proposals";
                          value "on";
                          (if v.proposals_enabled then checked else null_);
                        ];
                      span []
                        [
                          span [ class_ "label" ] [ txt "%s" m.take_proposals ];
                          span
                            [ class_ "hint" ]
                            [ txt "%s" m.take_proposals_hint ];
                        ];
                    ];
                  actions_row [ submit ~primary:true m.save ];
                ];
            ];
        ];
      box ~cls:"box danger-zone"
        ~head:[ txt "%s" m.delete_vault ]
        [
          box_body
            [
              p [ class_ "t2" ] [ txt "%s" m.delete_vault_hint ];
              post_form req
                ~confirm:(m.confirm_delete_vault v.name)
                ~confirm_label:m.delete
                (Printf.sprintf "/vaults/%s/delete" v.name)
                [
                  button
                    [ type_ "submit"; class_ "btn danger" ]
                    [ txt "%s" m.delete_this_vault ];
                ];
            ];
        ];
    ]

let get_vault_settings t req = with_vault t req (settings_tab t req)

let post_vault_settings (t : t) req =
  with_vault t req (fun v ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let policy =
        Result.to_option (Decision.policy_of_string (field_or fields "policy"))
      in
      let name =
        match String.trim (field_or fields "name") with
        | "" -> None
        | n -> Some n
      in
      (* The form always has the switch: without it, proposals are off. *)
      let proposals_enabled = field_value fields "proposals" = Some "on" in
      let* r =
        Store.update_vault t.store ~vault_id:v.id ?name ?policy
          ~proposals_enabled ()
      in
      match r with
      | Ok v -> see_other req (Printf.sprintf "/vaults/%s/settings" v.name)
      | Error e -> settings_tab t ~error:(Store.error_message e) req v)

let post_delete_vault (t : t) req =
  with_vault t req (fun v ->
      ok req (Store.delete_vault t.store ~vault_id:v.id) (fun () ->
          see_other req "/vaults"))

let get_vault _t req =
  see_other req (Printf.sprintf "/vaults/%s/services" (Dream.param req "vault"))

(* Proposals *)

let status_tag (m : I18n.t) (st : Store.proposal_status) =
  span
    [ class_ "tag status-%s" (Store.string_of_proposal_status st) ]
    [ txt "%s" (m.proposal_status (Store.string_of_proposal_status st)) ]

let proposals_tab (t : t) req (v : Store.vault) =
  let m = msgs req in
  ok req
    (Store.list_proposals t.store ~vault_id:v.id ~now:(t.now ()))
    (fun proposals ->
      let row (p : Store.proposal) =
        tr []
          [
            td
              [ class_ "col-name" ]
              [
                a
                  [ class_ "name"; href "/vaults/%s/proposals/%s" v.name p.id ]
                  [ txt "%s" p.agent_name ];
                status_tag m p.status;
                span
                  [ class_ "sub mono" ]
                  [
                    txt "%s"
                      (String.concat ", "
                         (List.map (fun (s : Service.t) -> s.name) p.services
                         @ List.map
                             (fun (sl : Store.slot) -> sl.key)
                             p.credentials));
                  ];
              ];
            td [ class_ "hide-sm" ] [ time_node p.created_at ];
            td [ class_ "hide-sm" ] [ time_node p.expires_at ];
          ]
      in
      vault_page t req v Proposals m.proposals
        [
          page_head
            ~ctx:[ vault_ctx v ]
            ~count:(List.length proposals)
            ~lede:[ txt "%s" m.proposals_hint ]
            m.proposals;
          box
            [
              (if proposals = [] then
                 empty_state m.no_proposals m.proposals_hint
               else
                 list_table ~cls:"list fixed-sm"
                   ~head:
                     [
                       th_ ~cls:"col-name" m.agent;
                       th_ ~cls:"hide-sm" m.proposed_at;
                       th_ ~cls:"hide-sm" m.expires;
                     ]
                   (List.map row proposals));
            ];
        ])

let get_proposals t req = with_vault t req (proposals_tab t req)

(* A host in ASCII, as it is stored (a name in another script stays in
   punycode), with its registrable domain in bold. *)
let host_node h =
  let before, domain = Proposal_check.split_registrable h in
  span
    [ class_ "host mono" ]
    [ span [ class_ "t2" ] [ txt "%s" before ]; strong [] [ txt "%s" domain ] ]

(* What the agent wrote, apart from what keystile shows, as text. *)
let agent_text (m : I18n.t) nodes =
  div
    [ class_ "agent-text" ]
    (span [ class_ "who" ] [ txt "%s" m.written_by_agent ] :: nodes)

let said label_text value_ =
  div
    [ class_ "said-row" ]
    [
      span [ class_ "said-label" ] [ txt "%s" label_text ];
      span [ class_ "said" ] [ txt "%s" value_ ];
    ]

(* Everything a service sets, as rows of text to compare: the same settings
   give the same rows. [enabled] is what approving leaves, since a proposal
   does not set it. *)
let service_facts (m : I18n.t) ~enabled (s : Service.t) =
  let kind, _ = auth_cell m s in
  let lines = function [] -> `Text m.none_ | l -> `Lines l in
  let named label_text x = Printf.sprintf "%s: %s" label_text x in
  let auth =
    match s.auth with
    | Bearer { token } -> [ named m.credential token ]
    | Basic { username; password } ->
        named m.username_credential username
        :: Option.to_list (Option.map (named m.password_credential) password)
    | Api_key { key; header; prefix } ->
        [
          named m.header header;
          named m.prefix (Printf.sprintf "%S" prefix);
          named m.credential key;
        ]
    | Headers hs ->
        List.map (fun (h, tpl) -> named h (Template.to_string tpl)) hs
    | No_auth -> []
  in
  [
    (m.rule_host, `Host (Host_pattern.to_string s.rule.host));
    ( m.rule_port,
      `Text (Option.fold ~none:m.any_port ~some:string_of_int s.rule.port) );
    (m.rule_path, `Text (Option.value s.rule.path_prefix ~default:"/"));
    (m.auth_kind, `Text kind);
    (m.auth_details, lines auth);
    ( m.credential_keys,
      `Text
        (match Service.keys s with [] -> m.none_ | l -> String.concat ", " l) );
    ( m.substitutions,
      lines
        (List.map
           (fun (x : Substitution.t) ->
             Printf.sprintf "%s %s (%s)" x.key x.placeholder
               (String.concat ", "
                  (List.map Substitution.string_of_surface x.surfaces)))
           s.substitutions) );
    (m.substitution_headers, lines s.substitution_headers);
    (m.substitution_query_params, lines s.substitution_query_params);
    (m.enabled, `Text (if enabled then m.yes else m.no));
  ]

let fact_cell = function
  | `Host h -> td [] [ host_node h ]
  | `Text x -> td [ class_ "mono" ] [ txt "%s" x ]
  | `Lines l ->
      td
        [ class_ "mono" ]
        (List.concat
           (List.mapi
              (fun i x -> (if i > 0 then [ br [] ] else []) @ [ txt "%s" x ])
              l))
  | `Nothing -> td [ class_ "t3" ] [ txt "—" ]

let warning_text (m : I18n.t) = function
  | Proposal_check.New_host { key; used_by = [] } -> m.warn_new_host_unused key
  | New_host { key; used_by } ->
      m.warn_new_host key
        (String.concat ", "
           (List.map (fun (n, h) -> Printf.sprintf "%s (%s)" n h) used_by))
  | Covers names -> m.warn_covers (String.concat ", " names)
  | Moves { host = h1, h2; port = p1, p2 } ->
      let at h p = h ^ Option.fold ~none:"" ~some:(Printf.sprintf ":%d") p in
      m.warn_moves (at h1 p1) (at h2 p2)
  | Opens_without_auth -> m.warn_without_auth
  | Sends_differently keys -> m.warn_sends_differently (String.concat ", " keys)
  | Opens_disabled names -> m.warn_opens_disabled (String.concat ", " names)

let proposal_warnings (view : Store.proposal_view) =
  Proposal_check.warnings ~policy:view.vault.policy
    ~existing:
      (List.map (fun (s : Store.service) -> s.service) view.vault_services)
    ~keys:(List.map fst view.vault_keys)
    view.proposal.services

(* The OAuth slot of a proposal: there is at most one. *)
let oauth_slot (p : Store.proposal) =
  List.find_map
    (fun (sl : Store.slot) -> Option.map (fun o -> (sl, o)) sl.oauth)
    p.credentials

(* Whether the slot's token URL is one that no OAuth credential of the vault
   uses yet: it would get the client secret and the refresh tokens. *)
let new_token_url (view : Store.proposal_view) (o : Store.slot_oauth) =
  not (List.mem o.token_url view.vault_token_urls)

(* Whether no OAuth credential of the vault was connected through the slot's
   authorization URL: the person would log in at a host the vault does not
   know. *)
let new_authorize_url (view : Store.proposal_view) (o : Store.slot_oauth) =
  not (List.mem o.authorize_url view.vault_authorize_urls)

(* Whether approving needs the slot's box checked. *)
let slot_needs_box view o = new_token_url view o || new_authorize_url view o
let url_host u = Option.value (Uri.host (Uri.of_string u)) ~default:u

let proposal_page (t : t) req ?error ?notice (v : Store.vault)
    (view : Store.proposal_view) =
  let m = msgs req in
  let p = view.proposal in
  let pending = p.status = Store.Pending in
  let oauth = oauth_slot p in
  let no_connect = oauth <> None && t.connect_callback = None in
  (* A vault that stopped taking proposals keeps those that wait, to reject. *)
  let approvable = pending && view.vault.proposals_enabled && not no_connect in
  let fact label_text node =
    [ dt [] [ txt "%s" label_text ]; dd [] [ node ] ]
  in
  let service_box i ((s : Service.t), warnings) =
    let current =
      List.find_opt
        (fun (e : Store.service) -> e.service.name = s.name)
        view.vault_services
    in
    let enabled =
      match current with Some e -> e.service.enabled | None -> true
    in
    let after = service_facts m ~enabled s in
    let before =
      match current with
      | Some e -> List.map snd (service_facts m ~enabled e.service)
      | None -> List.map (fun _ -> `Nothing) after
    in
    box
      ~head:
        [
          txt "%s" s.name;
          span
            [ class_ "tag" ]
            [
              txt "%s"
                (if current = None then m.new_service else m.changed_service);
            ];
        ]
      [
        list_table ~cls:"list diff"
          ~head:[ th_ ""; th_ m.current; th_ m.after ]
          (List.map2
             (fun (label_text, a) b ->
               tr
                 [ (if a <> b then class_ "changed" else null_) ]
                 [
                   th [ scope "row" ] [ txt "%s" label_text ];
                   fact_cell b;
                   fact_cell a;
                 ])
             after before);
        (if warnings = [] then null []
         else
           box_body
             [
               ul
                 [ class_ "warnings" ]
                 (List.map
                    (fun w -> li [] [ txt "%s" (warning_text m w) ])
                    warnings);
               (if approvable then
                  label
                    [ class_ "ack" ]
                    [
                      input
                        [
                          type_ "checkbox";
                          name "confirm-%d" i;
                          value "on";
                          required;
                          string_attr "form" "approve";
                        ];
                      txt "%s" m.confirm_warnings;
                    ]
                else null []);
             ]);
      ]
  in
  let oauth_slot_body i (sl : Store.slot) (o : Store.slot_oauth) =
    let url u =
      div []
        [
          host_node (url_host u);
          br [];
          span [ class_ "mono t2" ] [ txt "%s" u ];
        ]
    in
    let fact label_text node =
      [ dt [] [ txt "%s" label_text ]; dd [] [ node ] ]
    in
    (* Once it is approved, the key is the connected credential's own. *)
    let replaces_static =
      approvable && List.assoc_opt sl.key view.vault_keys = Some false
    in
    let warnings =
      List.filter_map Fun.id
        [
          (if replaces_static then Some m.slot_oauth_replaces else None);
          (if new_authorize_url view o then
             Some (m.warn_new_authorize_url (url_host o.authorize_url))
           else None);
          (if new_token_url view o then
             Some (m.warn_new_token_url (url_host o.token_url))
           else None);
        ]
    in
    let warn = slot_needs_box view o in
    div
      [ class_ "oauth-slot" ]
      [
        HTML.p [ class_ "t2" ] [ txt "%s" m.slot_oauth_lede ];
        dl
          [ class_ "facts" ]
          (List.concat
             [
               fact m.authorize_url (url o.authorize_url);
               fact m.token_url (url o.token_url);
               fact m.client_id (mono o.client_id);
               fact m.token_auth
                 (txt "%s"
                    (match o.token_auth with
                    | `None -> m.token_auth_none
                    | `Basic -> m.token_auth_basic
                    | `Post -> m.token_auth_post));
               fact m.scopes
                 (mono
                    (match o.scopes with
                    | [] -> m.none_
                    | l -> String.concat " " l));
               (match t.connect_callback with
               | Some u ->
                   fact m.redirect_url
                     (copy_field m ~id:(i ^ "-redirect") (Uri.to_string u))
               | None -> []);
             ]);
        (if warnings = [] then null []
         else
           ul
             [ class_ "warnings" ]
             (List.map (fun w -> li [] [ txt "%s" w ]) warnings));
        (if approvable && warn then
           label
             [ class_ "ack" ]
             [
               input
                 [
                   type_ "checkbox";
                   name "confirm-slot-%s" sl.key;
                   value "on";
                   required;
                   string_attr "form" "approve";
                 ];
               txt "%s" m.confirm_token_url;
             ]
         else null []);
        (if approvable && o.token_auth <> `None then
           field ~id:i m.client_secret
             ~hint:[ txt "%s" m.client_secret_hint ]
             (password_input ~id:i ("secret-" ^ sl.key)
             +@ string_attr "form" "approve")
         else null []);
      ]
  in
  let slot_box (sl : Store.slot) =
    let exists = List.mem_assoc sl.key view.vault_keys in
    let i = "slot-" ^ sl.key in
    box
      ~head:[ span [ class_ "mono" ] [ txt "%s" sl.key ] ]
      [
        box_body
          [
            (match (sl.description, sl.obtain_url, sl.obtain_instructions) with
            | None, None, None -> null []
            | d, u, ins ->
                agent_text m
                  (List.filter_map Fun.id
                     [
                       Option.map (said m.description) d;
                       Option.map (said m.obtain_at) u;
                       Option.map (said m.how_to_obtain) ins;
                     ]));
            (match sl.oauth with
            | None ->
                if approvable then
                  field ~id:i m.slot_value
                    ?hint:
                      (if exists then Some [ txt "%s" m.slot_replaces ]
                       else None)
                    (password_input ~id:i ("value-" ^ sl.key)
                    +@ string_attr "form" "approve")
                else null []
            | Some o -> oauth_slot_body i sl o);
          ];
      ]
  in
  let warned = proposal_warnings view in
  vault_page t req v Proposals ~width:Form m.proposal
    [
      page_head
        ~ctx:[ vault_ctx v ]
        ~lede:[ txt "%s" (m.proposal_from p.agent_name) ]
        ~extra:[ status_tag m p.status ]
        m.proposal;
      error_opt error;
      notice_opt notice;
      notice_opt
        (if pending && not view.vault.proposals_enabled then
           Some m.vault_takes_no_proposals
         else if pending && no_connect then Some m.approve_needs_public_url
         else None);
      box
        [
          box_body
            [
              dl
                [ class_ "facts" ]
                (List.concat
                   [
                     fact m.agent (txt "%s" p.agent_name);
                     (match p.session_label with
                     | Some l ->
                         fact m.session_label
                           (span [ class_ "mono" ] [ txt "%s" l ])
                     | None -> []);
                     fact m.proposed_at (time_node p.created_at);
                     fact m.expires (time_node p.expires_at);
                     (match (p.decided_by, p.decided_at) with
                     | Some who, Some at ->
                         fact m.decided_by
                           (span [] [ txt "%s " who; time_node at ])
                     | None, Some at -> fact m.decided_by (time_node at)
                     | _ -> []);
                     (match p.reason with
                     | Some r -> fact m.reason (txt "%s" r)
                     | None -> []);
                   ]);
              (match p.message with
              | Some msg -> agent_text m [ said m.agent_message msg ]
              | None -> null []);
            ];
        ];
      (if p.services = [] then null []
       else
         div
           [ class_ "stack" ]
           (h2 [ class_ "section" ] [ txt "%s" m.proposed_services ]
           :: List.mapi service_box warned));
      (if p.credentials = [] then null []
       else
         div
           [ class_ "stack" ]
           (h2 [ class_ "section" ] [ txt "%s" m.proposed_credentials ]
           :: List.map slot_box p.credentials));
      (if pending then
         div
           [ class_ "decide" ]
           [
             (if approvable then
                (* Not boosted when it goes on to the provider, which htmx
                   cannot follow. *)
                post_form req
                  ~attrs:
                    (id "approve"
                    :: (if oauth = None then [] else [ Hx.boost false ]))
                  (Printf.sprintf "/vaults/%s/proposals/%s/approve" v.name p.id)
                  [
                    input
                      [
                        type_ "hidden"; name "version"; value "%s" view.version;
                      ];
                    submit ~primary:true
                      (if oauth = None then m.approve else m.connect_and_approve);
                  ]
              else null []);
             post_form req
               (Printf.sprintf "/vaults/%s/proposals/%s/reject" v.name p.id)
               [
                 field ~id:"reject-reason" m.reason
                   ~hint:[ txt "%s" m.reject_reason_hint ]
                   (text_input ~id:"reject-reason" "reason"
                      ~extra:[ maxlength 500 ]);
                 actions_row [ submit ~primary:false m.reject ];
               ];
           ]
       else null []);
    ]

let with_proposal (t : t) req f =
  with_vault t req (fun v ->
      ok req
        (Store.view_proposal t.store ~vault_id:v.id (Dream.param req "id")
           ~now:(t.now ()))
        (f v))

let get_proposal (t : t) req =
  let m = msgs req in
  let notice =
    match Dream.query req "done" with
    | Some "approved" -> Some m.proposal_approved
    | Some "rejected" -> Some m.proposal_rejected
    | _ -> None
  in
  with_proposal t req (fun v view -> proposal_page t req ?notice v view)

(* Approving a proposal with an OAuth slot, once the user confirmed it was
   them: what the store would refuse is said now, before the provider, and the
   browser goes there. No cookie is set: the provider's state finds the
   approval. See [Api.approval_connect_start] and ADR 046. *)
let approve_with_connect (t : t) req v (view : Store.proposal_view) ~version
    ~values (sl : Store.slot) (o : Store.slot_oauth) ~client_secret =
  let m = msgs req in
  let p = view.proposal in
  let missing =
    List.filter
      (fun (s : Store.slot) ->
        s.oauth = None && not (List.mem_assoc s.key values))
      p.credentials
  in
  if version <> view.version then
    proposal_page t req ~error:m.proposal_changed v view
  else if p.status <> Store.Pending then
    proposal_page t req
      ~error:("the proposal is " ^ Store.string_of_proposal_status p.status)
      v view
  else if missing <> [] then
    proposal_page t req
      ~error:
        ("enter a value for "
        ^ String.concat ", " (List.map (fun (s : Store.slot) -> s.key) missing)
        )
      v view
  else
    let token = Option.get (Dream.field req token_field) in
    let* r =
      Api.approval_connect_start t ~user_id:(current_user req).id
        ~session_hash:(Crypto.hash_token token) ~csrf:(csrf_of_token token)
        ~vault:v ~proposal_id:p.id ~version ~values ~key:sl.key o ~client_secret
    in
    match r with
    | Ok uri ->
        Dream.info (fun log ->
            log "OAuth: connecting %s to approve proposal %s in vault %s" sl.key
              p.id v.name);
        see_other req (Uri.to_string uri)
    | Error (`Invalid e) -> proposal_page t req ~error:e v view
    | Error (`Store e) ->
        proposal_page t req ~error:(Store.error_message e) v view

(* Approving: every service with warnings needs its box checked, here as in
   the form; the store checks the rest again in one transaction. *)
let post_approve_proposal (t : t) req =
  let m = msgs req in
  with_proposal t req (fun v view ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let unconfirmed =
        List.exists
          (fun (i, (_, warnings)) ->
            warnings <> []
            && field_value fields (Printf.sprintf "confirm-%d" i) <> Some "on")
          (List.mapi (fun i x -> (i, x)) (proposal_warnings view))
      in
      let unconfirmed_url =
        match oauth_slot view.proposal with
        | Some (sl, o) ->
            slot_needs_box view o
            && field_value fields ("confirm-slot-" ^ sl.key) <> Some "on"
        | None -> false
      in
      if unconfirmed || unconfirmed_url then
        proposal_page t req ~error:m.confirm_all v view
      else
        let values =
          List.filter_map
            (fun (sl : Store.slot) ->
              match field_value fields ("value-" ^ sl.key) with
              | Some "" | None -> None
              | Some value ->
                  Some
                    ( sl.key,
                      Crypto.seal t.dek
                        ~context:
                          (Store.credential_context ~vault_id:v.id ~key:sl.key)
                        value ))
            view.proposal.credentials
        in
        let version = field_or fields "version" in
        match oauth_slot view.proposal with
        | Some (sl, o) ->
            approve_with_connect t req v view ~version ~values sl o
              ~client_secret:
                (match field_value fields ("secret-" ^ sl.key) with
                | Some "" | None -> None
                | s -> s)
        | None -> (
            let* r =
              Store.approve_proposal t.store ~vault_id:v.id view.proposal.id
                ~version ~values ~now:(t.now ())
            in
            match r with
            | Ok (Store.Approved p) ->
                see_other req
                  (Printf.sprintf "/vaults/%s/proposals/%s?done=approved" v.name
                     p.id)
            | Ok (Stale view) ->
                proposal_page t req ~error:m.proposal_changed v view
            | Error e ->
                proposal_page t req ~error:(Store.error_message e) v view))

(* The reason is counted in characters, as the field's maxlength, and never
   cut: a cut could split a character. *)
let post_reject_proposal (t : t) req =
  let m = msgs req in
  with_proposal t req (fun v view ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let reason =
        match String.trim (field_or fields "reason") with
        | "" -> None
        | r -> Some r
      in
      match reason with
      | Some r when Api.chars r > 500 ->
          proposal_page t req ~error:m.reason_too_long v view
      | _ -> (
          let* r =
            Store.reject_proposal t.store ~vault_id:v.id view.proposal.id
              ~reason ~now:(t.now ())
          in
          match r with
          | Ok () ->
              see_other req
                (Printf.sprintf "/vaults/%s/proposals/%s?done=rejected" v.name
                   view.proposal.id)
          | Error e -> proposal_page t req ~error:(Store.error_message e) v view
          ))

(* Agents *)

(* The user's roles on vaults, by the vault's ID: what is inside a vault,
   such as which agents have access, is shown only to its members. *)
let my_roles (t : t) req =
  Store.vault_roles t.store ~user_id:(current_user req).id

let agents_page (t : t) ?error ?form_error req =
  let m = msgs req in
  ok req (my_roles t req) @@ fun roles ->
  ok req (Store.list_agents t.store) (fun agents ->
      let* agents = managed_agents t req agents in
      let* rows =
        Lwt_list.map_s
          (fun (a : Store.agent) ->
            let+ vaults =
              Lwt.map
                (function
                  | Ok vs ->
                      List.filter_map
                        (fun (v : Store.vault) ->
                          if List.mem_assoc v.id roles then Some v.name
                          else None)
                        vs
                  | Error _ -> [])
                (Store.agent_vaults t.store ~agent_id:a.id)
            in
            tr []
              [
                agent_name_cell a;
                td
                  [ class_ "hide-sm" ]
                  [
                    (if vaults = [] then
                       span [ class_ "t3" ] [ txt "%s" m.none_ ]
                     else txt "%s" (String.concat ", " vaults));
                  ];
                row_menu m
                  [
                    HTML.a [ href "/agents/%s" a.name ] [ txt "%s" m.edit ];
                    menu_hr;
                    menu_post req ~danger:true
                      ~confirm:(m.confirm_delete_agent a.name)
                      (Printf.sprintf "/agents/%s/delete" a.name)
                      m.delete;
                  ];
              ])
          agents
      in
      render req ~place:(Outside Agents) m.agents
        [
          page_head ~count:(List.length agents) ~action:(add_button m.add_agent)
            m.agents;
          error_opt error;
          create_box req ?error:form_error ~head:m.add_agent ~label:m.add
            ~cancel:"/agents" "/agents"
            [
              div
                [ class_ "row even" ]
                [
                  field ~id:"n-name" m.name_
                    ~hint:[ txt "%s" m.name_hint ]
                    (text_input ~required_:true ~id:"n-name" "name");
                  field ~id:"n-description" m.description
                    (text_input ~id:"n-description" "description");
                ];
            ];
          box
            [
              (if agents = [] then empty_state m.no_agents m.no_agents_hint
               else
                 list_table ~cls:"list fixed-sm"
                   ~head:[ th_ ~cls:"col-name" m.name_; th_ m.vault; th_menu m ]
                   rows);
            ];
        ])

let get_agents t req = agents_page t req

let post_agents (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let* r =
    Store.create_agent t.store
      ~name:(String.trim (field_or fields "name"))
      ~description:(field_or fields "description")
  in
  match r with
  | Ok a -> see_other req ("/agents/" ^ a.name)
  | Error e -> agents_page t ~form_error:(Store.error_message e) req

let vault_options (vaults : Store.vault list) =
  List.map
    (fun (v : Store.vault) -> option [ value "%s" v.name ] "%s" v.name)
    vaults

(* Whether the user may revoke a session or a run token on a vault: a proxy of
   the vault only what it made. *)
let may_revoke roles (me : Store.user) ~vault_id ~created_by =
  match List.assoc_opt vault_id roles with
  | Some role -> Store.may_revoke role ~user_id:me.id ~created_by
  | None -> false

let agent_page (t : t) ?error ?session_error ?run_token_error ?agent_token_error
    req (a : Store.agent) =
  let m = msgs req in
  let me = current_user req in
  ok req (my_roles t req) @@ fun roles ->
  (* Agent tokens are the owners' alone: others do not see them. *)
  let owner = me.instance_role = Role.Owner in
  ok req
    (if owner then Store.list_agent_tokens t.store ~agent_id:a.id ()
     else Lwt.return (Ok []))
  @@ fun agent_tokens ->
  let mine vault_id = List.mem_assoc vault_id roles in
  ok req (Store.agent_vaults t.store ~agent_id:a.id) (fun vaults ->
      let vaults = List.filter (fun (v : Store.vault) -> mine v.id) vaults in
      ok req
        (Store.list_sessions t.store ~agent_id:a.id ~now:(t.now ()) ())
        (fun sessions ->
          let sessions =
            List.filter (fun (s : Store.session) -> mine s.vault_id) sessions
          in
          ok req (Store.list_run_tokens t.store ~agent_id:a.id ())
          @@ fun run_tokens ->
          let run_tokens =
            List.filter
              (fun (r : Store.run_token) -> mine r.vault_id)
              run_tokens
          in
          let vault_name id =
            List.find_map
              (fun (v : Store.vault) -> if v.id = id then Some v.name else None)
              vaults
            |> Option.value ~default:""
          in
          (* The vaults it may use, in the head of the page. *)
          let vault_line =
            p
              [ class_ "lede" ]
              (txt "%s: " m.vault
              ::
              (if vaults = [] then [ span [ class_ "t3" ] [ txt "%s" m.none_ ] ]
               else
                 List.concat
                   (List.mapi
                      (fun i (v : Store.vault) ->
                        (if i > 0 then [ txt ", " ] else [])
                        @ [
                            HTML.a
                              [ href "/vaults/%s/agents" v.name ]
                              [ txt "%s" v.name ];
                          ])
                      vaults)))
          in
          let sessions_box =
            box
              ~head:[ txt "%s" m.active_sessions ]
              ~head_action:(add_link ~anchor:"new-session" m.create_session)
              [
                (if sessions = [] then
                   box_body [ p [ class_ "t2" ] [ txt "%s" m.no_sessions ] ]
                 else
                   list_table ~cls:"list fixed-sm"
                     ~head:
                       [
                         th_ ~cls:"col-name" m.vault;
                         th_ m.created;
                         th_ m.expires;
                         th_menu m;
                       ]
                     (List.map
                        (fun (s : Store.session) ->
                          tr []
                            [
                              td
                                [ class_ "col-name" ]
                                [
                                  span [] [ txt "%s" (vault_name s.vault_id) ];
                                  (match s.label with
                                  | Some l ->
                                      span [ class_ "sub mono" ] [ txt "%s" l ]
                                  | None -> null []);
                                  span
                                    [ class_ "sub only-sm" ]
                                    [
                                      txt "%s " m.expires;
                                      time_node s.expires_at;
                                    ];
                                ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_node s.created_at ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_node s.expires_at ];
                              (if
                                 not
                                   (may_revoke roles me ~vault_id:s.vault_id
                                      ~created_by:s.created_by)
                               then td [ class_ "col-menu" ] []
                               else
                                 row_menu m
                                   [
                                     menu_post req ~danger:true
                                       ~confirm:m.confirm_revoke_session
                                       (Printf.sprintf
                                          "/agents/%s/sessions/%s/revoke" a.name
                                          s.id)
                                       m.revoke;
                                   ]);
                            ])
                        sessions));
              ]
          in
          let new_session =
            create_box req ?error:session_error ~anchor:"new-session"
              ~head:m.create_session ~label:m.create_session
              ~cancel:("/agents/" ^ a.name)
              (Printf.sprintf "/agents/%s/sessions" a.name)
              [
                div
                  [ class_ "row even" ]
                  [
                    field ~id:"s-vault" m.vault
                      (select_input ~id:"s-vault" "vault" (vault_options vaults));
                    field ~id:"s-hours" m.hours
                      ~hint:[ txt "%s" m.hours_hint ]
                      (number_input ~id:"s-hours"
                         ~attrs:[ min "0.1"; max "168"; Html.HTML.step "any" ]
                         "hours" "24");
                  ];
              ]
          in
          let run_tokens_box =
            box
              ~head:[ txt "%s" m.run_tokens ]
              ~head_action:(add_link ~anchor:"new-run-token" m.create_run_token)
              [
                (if run_tokens = [] then
                   box_body [ p [ class_ "t2" ] [ txt "%s" m.no_run_tokens ] ]
                 else
                   list_table ~cls:"list fixed-sm"
                     ~head:
                       [
                         th_ ~cls:"col-name" m.name_;
                         th_ m.created;
                         th_ m.last_used;
                         th_ m.expires;
                         th_menu m;
                       ]
                     (List.map
                        (fun (r : Store.run_token) ->
                          tr []
                            [
                              td
                                [ class_ "col-name" ]
                                [
                                  span [ class_ "name" ] [ txt "%s" r.name ];
                                  span
                                    [ class_ "sub" ]
                                    [ txt "%s" r.vault_name ];
                                  span
                                    [ class_ "sub only-sm" ]
                                    [
                                      txt "%s " m.created;
                                      time_node r.created_at;
                                      sep;
                                      txt "%s " m.last_used;
                                      time_opt m r.last_used_at;
                                      sep;
                                      txt "%s " m.expires;
                                      time_opt m r.expires_at;
                                    ];
                                ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_node r.created_at ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_opt m r.last_used_at ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_opt m r.expires_at ];
                              (if
                                 not
                                   (may_revoke roles me ~vault_id:r.vault_id
                                      ~created_by:r.created_by)
                               then td [ class_ "col-menu" ] []
                               else
                                 row_menu m
                                   [
                                     menu_post req ~danger:true
                                       ~confirm:
                                         (m.confirm_revoke_run_token r.name)
                                       (Printf.sprintf
                                          "/agents/%s/run-tokens/%s/delete"
                                          a.name r.id)
                                       m.revoke;
                                   ]);
                            ])
                        run_tokens));
              ]
          in
          let new_run_token =
            create_box req ?error:run_token_error ~anchor:"new-run-token"
              ~head:m.create_run_token ~label:m.create_run_token
              ~cancel:("/agents/" ^ a.name)
              (Printf.sprintf "/agents/%s/run-tokens" a.name)
              [
                p [ class_ "t2" ] [ txt "%s" m.run_tokens_hint ];
                div
                  [ class_ "row three" ]
                  [
                    field ~id:"r-name" m.name_
                      (text_input ~required_:true ~id:"r-name" "name");
                    field ~id:"r-vault" m.vault
                      (select_input ~id:"r-vault" "vault" (vault_options vaults));
                    field ~id:"r-days" m.expires_after_days
                      ~hint:[ txt "%s" m.expires_hint ]
                      (days_input req ~id:"r-days");
                  ];
              ]
          in
          let agent_tokens_box =
            box
              ~head:[ txt "%s" m.agent_tokens ]
              ~head_action:
                (add_link ~anchor:"new-agent-token" m.create_agent_token)
              [
                (if agent_tokens = [] then
                   box_body [ p [ class_ "t2" ] [ txt "%s" m.no_agent_tokens ] ]
                 else
                   list_table ~cls:"list fixed-sm"
                     ~head:
                       [
                         th_ ~cls:"col-name" m.name_;
                         th_ m.created;
                         th_ m.last_used;
                         th_ m.expires;
                         th_menu m;
                       ]
                     (List.map
                        (fun (k : Store.agent_token) ->
                          tr []
                            [
                              td
                                [ class_ "col-name" ]
                                [
                                  span [ class_ "name" ] [ txt "%s" k.name ];
                                  (match k.created_by_email with
                                  | Some e ->
                                      span
                                        [ class_ "sub" ]
                                        [ txt "%s" (m.created_by e) ]
                                  | None -> null []);
                                  span
                                    [ class_ "sub only-sm" ]
                                    [
                                      txt "%s " m.created;
                                      time_node k.created_at;
                                      sep;
                                      txt "%s " m.last_used;
                                      time_opt m k.last_used_at;
                                      sep;
                                      txt "%s " m.expires;
                                      time_opt m k.expires_at;
                                    ];
                                ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_node k.created_at ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_opt m k.last_used_at ];
                              td
                                [ class_ "col-time hide-sm" ]
                                [ time_opt m k.expires_at ];
                              row_menu m
                                [
                                  menu_post req ~danger:true
                                    ~confirm:
                                      (m.confirm_revoke_agent_token k.name)
                                    (Printf.sprintf
                                       "/agents/%s/agent-tokens/%s/delete"
                                       a.name k.id)
                                    m.revoke;
                                ];
                            ])
                        agent_tokens));
              ]
          in
          let new_agent_token =
            create_box req ?error:agent_token_error ~anchor:"new-agent-token"
              ~head:m.create_agent_token ~label:m.create_agent_token
              ~cancel:("/agents/" ^ a.name)
              (Printf.sprintf "/agents/%s/agent-tokens" a.name)
              [
                p [ class_ "t2" ] [ txt "%s" m.agent_tokens_hint ];
                div
                  [ class_ "row even" ]
                  [
                    field ~id:"k-name" m.name_
                      (text_input ~required_:true ~id:"k-name" "name");
                    field ~id:"k-days" m.expires
                      (select_input ~id:"k-days" "days"
                         [
                           option [ value "" ] "%s" m.never;
                           option [ value "90" ] "%s" (m.expires_in_days 90);
                           option [ value "365" ] "%s" (m.expires_in_days 365);
                         ]);
                  ];
              ]
          in
          let delete_box =
            box ~cls:"box danger-zone"
              ~head:[ txt "%s" m.delete_agent ]
              [
                box_body
                  [
                    p [ class_ "t2" ] [ txt "%s" m.delete_agent_hint ];
                    post_form req
                      ~confirm:(m.confirm_delete_agent a.name)
                      ~confirm_label:m.delete
                      (Printf.sprintf "/agents/%s/delete" a.name)
                      [
                        button
                          [ type_ "submit"; class_ "btn danger" ]
                          [ txt "%s" m.delete_this_agent ];
                      ];
                  ];
              ]
          in
          render req ~place:(Outside Agents) a.name
            ([
               page_head
                 ~ctx:
                   [
                     span
                       [ class_ "ctx" ]
                       [ HTML.a [ href "/agents" ] [ txt "%s" m.agents ] ];
                   ]
                 ?lede:
                   (if a.description = "" then None
                    else Some [ txt "%s" a.description ])
                 ~extra:(if vaults = [] then [] else [ vault_line ])
                 a.name;
               error_opt error;
             ]
            @ (if vaults = [] then
                 (* Nothing can be made before the agent has access. *)
                 [ box [ empty_state m.no_vaults_for_agent m.no_access_yet ] ]
               else [ new_session; sessions_box; new_run_token; run_tokens_box ])
            @ (if owner then [ new_agent_token; agent_tokens_box ] else [])
            @ [ delete_box ])))

let with_agent (t : t) req f = managed_agent t req (Dream.param req "agent") f

(* A vault named in a form, that the user is a member of; any other is not
   found, as one that does not exist. *)
let my_vault (t : t) req name =
  let unknown () = store_error req (Store.Not_found ("vault " ^ name)) in
  Api.rechecked
    ~only:(function Store.Lacks (Vault _) -> true | _ -> false)
    ~otherwise:unknown
    (fun f ->
      ok req (Store.get_vault t.store name) (fun v ->
          ok req
            (Store.vault_role t.store ~vault_id:v.id
               ~user_id:(current_user req).id) (function
            | Some _ ->
                Store.requiring
                  (Vault { vault_id = v.id; role = Role.Proxy; owners = false })
                  (fun () -> f v)
            | None -> unknown ())))

let get_agent t req = with_agent t req (agent_page t req)

(* A page that shows a secret once, right after it was made: the title says
   what was made, one sentence, the value with a copy button, then how to
   use it, and the way back. *)
let once_page req ~place ~title_text ~lede ~back:(back_path, back_label) body_ =
  let m = msgs req in
  render req ~place ~width:Narrow title_text
    ([
       (* htmx keeps no copy of this page in its history cache. *)
       page_head title_text
         ~lede:
           [ txt "%s" lede; strong [ class_ "warn" ] [ txt "%s" m.once_warn ] ]
       +@ string_attr "hx-history" "false";
     ]
    @ body_
    @ [
        div
          [ class_ "after" ]
          [ a [ class_ "btn"; href "%s" back_path ] [ txt "%s" back_label ] ];
      ])

let post_agent_sessions (t : t) req =
  let m = msgs req in
  with_agent t req (fun a ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let ttl =
        match String.trim (field_or fields "hours") with
        | "" -> Api.default_ttl
        | h -> (
            match float_of_string_opt h with
            (* Out of the range of int, or nan, it could turn into any. *)
            | Some h when Float.abs h < 1e6 -> int_of_float (h *. 3600.)
            | _ -> 0)
      in
      if ttl < Api.min_ttl || ttl > Api.max_ttl then
        agent_page t ~session_error:m.session_length req a
      else
        my_vault t req (field_or fields "vault") (fun v ->
            let token = Crypto.new_token Crypto.Proxy_session in
            let now = t.now () in
            let expires_at =
              Option.get (Ptime.add_span now (Ptime.Span.of_int_s ttl))
            in
            let* r =
              Store.create_session t.store ~max_active:t.max_sessions_per_agent
                ~agent_id:a.id ~vault_id:v.id
                ~token_hash:(Crypto.hash_token token)
                ~created_by:(Some (current_user req).id) ~now ~expires_at
            in
            match r with
            | Error e ->
                agent_page t ~session_error:(Store.error_message e) req a
            | Ok _ ->
                (* The token is read into SESSION_TOKEN rather than written
                   in the commands, which would leave it in the shell's
                   history. The braces keep zsh from taking ":vault" as a
                   modifier. *)
                let proxy =
                  match t.proxy with
                  | Some (host, port) ->
                      let host =
                        if String.contains host ':' then "[" ^ host ^ "]"
                        else host
                      in
                      Some
                        (Printf.sprintf "http://${SESSION_TOKEN}:%s@%s:%d"
                           v.name host port)
                  | None -> None
                in
                let env =
                  Proxy_env.vars
                    ~proxy_url:(Option.value proxy ~default:m.proxy_off)
                    ~ca_file:"/path/to/keystile-ca.pem" ()
                  |> List.map (fun (k, value) ->
                      if Some value = proxy then
                        Printf.sprintf "export %s=\"%s\"" k value
                      else
                        String.concat "" (Proxy_env.export_lines [ (k, value) ]))
                  |> String.concat "\n"
                in
                once_page req ~place:(Outside Agents)
                  ~title_text:m.session_created
                  ~lede:(m.session_for ~agent:a.name ~vault:v.name)
                  ~back:("/agents/" ^ a.name, m.back_to a.name)
                  [
                    box [ box_body [ copy_field m ~id:"token" token ] ];
                    box
                      ~head:[ txt "%s" m.run_agent ]
                      [
                        box_body
                          [
                            p [ class_ "t2" ] [ txt "%s" m.read_token_lede ];
                            code_block m ~id:"read" "read -rs SESSION_TOKEN";
                            p [ class_ "t2" ] [ txt "%s" m.session_lede ];
                            code_block m ~id:"env" env;
                            p
                              [ class_ "t2" ]
                              [
                                txt "%s" m.ca_line;
                                HTML.a
                                  [
                                    href "/api/v1/ca.pem";
                                    download "keystile-ca.pem";
                                  ]
                                  [ txt "keystile-ca.pem" ];
                              ];
                          ];
                      ];
                  ]))

let post_agent_run_tokens (t : t) req =
  let m = msgs req in
  with_agent t req (fun a ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let name = String.trim (field_or fields "name") in
      let expiry = expiry_field t fields in
      if name = "" then agent_page t ~run_token_error:m.token_needs_name req a
      else if Result.is_error expiry then
        agent_page t ~run_token_error:m.token_expiry_invalid req a
      else
        my_vault t req (field_or fields "vault") (fun v ->
            let token = Crypto.new_token Crypto.Run in
            let* r =
              Store.create_run_token t.store ~name ~agent_id:a.id ~vault_id:v.id
                ~token_hash:(Crypto.hash_token token)
                ~created_by:(Some (current_user req).id)
                ~expires_at:(Result.get_ok expiry)
            in
            match r with
            | Error e ->
                agent_page t ~run_token_error:(Store.error_message e) req a
            | Ok _ ->
                once_page req ~place:(Outside Agents)
                  ~title_text:(m.run_token_created name) ~lede:m.run_token_lede
                  ~back:("/agents/" ^ a.name, m.back_to a.name)
                  [
                    box [ box_body [ copy_field m ~id:"token" token ] ];
                    box
                      ~head:[ txt "%s" m.run_agent ]
                      [
                        box_body
                          [
                            (* read on its own: pasted with the next line,
                               read would take that line as the token, and
                               the token would then run as a command. *)
                            p [ class_ "t2" ] [ txt "%s" m.read_token_lede ];
                            code_block m ~id:"read" "read -rs RUN_TOKEN";
                            p [ class_ "t2" ] [ txt "%s" m.run_agent_lede ];
                            code_block m ~id:"command"
                              "KEYSTILE_TOKEN=$RUN_TOKEN keystile run -- \
                               <command>";
                          ];
                      ];
                  ]))

let post_agent_agent_tokens (t : t) req =
  let m = msgs req in
  with_agent t req (fun a ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let name = String.trim (field_or fields "name") in
      let expiry = expiry_field t fields in
      if name = "" then agent_page t ~agent_token_error:m.token_needs_name req a
      else if Result.is_error expiry then
        agent_page t ~agent_token_error:m.token_expiry_invalid req a
      else
        let token = Crypto.new_token Crypto.Agent in
        let* r =
          Store.create_agent_token t.store ~agent_id:a.id ~name
            ~token_hash:(Crypto.hash_token token)
            ~created_by:(current_user req).id ~expires_at:(Result.get_ok expiry)
        in
        match r with
        | Error e ->
            agent_page t ~agent_token_error:(Store.error_message e) req a
        | Ok _ ->
            let proxy =
              match t.proxy with
              | Some (host, port) ->
                  let host =
                    if String.contains host ':' then "[" ^ host ^ "]" else host
                  in
                  Printf.sprintf
                    "HTTPS_PROXY=http://${AGENT_TOKEN}:<vault>@%s:%d" host port
              | None -> m.proxy_off
            in
            once_page req ~place:(Outside Agents)
              ~title_text:(m.agent_token_created name)
              ~lede:m.agent_token_lede
              ~back:("/agents/" ^ a.name, m.back_to a.name)
              [
                box [ box_body [ copy_field m ~id:"token" token ] ];
                box
                  ~head:[ txt "%s" m.run_agent ]
                  [
                    box_body
                      [
                        p [ class_ "t2" ] [ txt "%s" m.agent_token_use_lede ];
                        code_block m ~id:"env" proxy;
                      ];
                  ];
              ])

let post_delete_agent_token (t : t) req =
  with_agent t req (fun a ->
      ok req
        (Store.delete_agent_token t.store ~agent_id:a.id (Dream.param req "id"))
        (fun () -> see_other req ("/agents/" ^ a.name)))

(* Revoking needs [may_revoke]; a session or run token of a vault that the
   user is not a member of is not found. *)
let revoking (t : t) req ~what ~vault_id ~created_by =
  let not_allowed () =
    error_page req ~status:`Forbidden (msgs req).vault_not_allowed
  in
  Api.rechecked
    ~only:(function Store.Lacks (Revokes _) -> true | _ -> false)
    ~otherwise:not_allowed
    (fun f ->
      ok req (my_roles t req) (fun roles ->
          if may_revoke roles (current_user req) ~vault_id ~created_by then
            Store.requiring (Revokes { vault_id; created_by }) f
          else if List.mem_assoc vault_id roles then not_allowed ()
          else store_error req (Store.Not_found what)))

let post_delete_run_token (t : t) req =
  with_agent t req (fun a ->
      let id = Dream.param req "id" in
      ok req (Store.list_run_tokens t.store ~agent_id:a.id ()) (fun tokens ->
          match
            List.find_opt (fun (r : Store.run_token) -> r.id = id) tokens
          with
          | None -> store_error req (Store.Not_found "run token")
          | Some r ->
              revoking t req ~what:"run token" ~vault_id:r.vault_id
                ~created_by:r.created_by (fun () ->
                  ok req
                    (Store.delete_run_token t.store ~agent_id:a.id id
                       ~now:(t.now ()))
                    (fun () -> see_other req ("/agents/" ^ a.name)))))

let post_revoke_session (t : t) req =
  with_agent t req (fun a ->
      let id = Dream.param req "id" in
      ok req (Store.get_session t.store id) (fun s ->
          if s.agent_id <> a.id then store_error req (Store.Not_found "session")
          else
            revoking t req ~what:"session" ~vault_id:s.vault_id
              ~created_by:s.created_by (fun () ->
                ok req
                  (Store.revoke_session t.store id ~now:(t.now ()))
                  (fun () -> see_other req ("/agents/" ^ a.name)))))

let post_delete_agent (t : t) req =
  with_agent t req (fun a ->
      ok req (Store.delete_agent t.store ~agent_id:a.id) (fun () ->
          see_other req "/agents"))

(* Users *)

(* Master_key.check_password, in the language of the page. *)
let password_error req p =
  match Master_key.check_password "password" p with
  | Ok () -> None
  | Error _ ->
      Some ((msgs req).password_too_short Master_key.min_password_length)

let role_name (m : I18n.t) = function
  | Role.Owner -> m.role_owner
  | Member -> m.role_member
  | No_access -> m.role_no_access

(* [text], and how many unused link URLs that the user made end too, from
   [Store.count_link_urls]. *)
let with_link_urls (m : I18n.t) ~mine link_urls (u : Store.user) text =
  match List.assoc_opt u.id link_urls with
  | None -> text
  | Some n ->
      text ^ " " ^ (if mine then m.also_my_link_urls else m.also_link_urls) n

(* The identities linked to the user, with a menu to unlink each. *)
let identities_table req (u : Store.user) (ids : Store.identity list) ~link_urls
    ~unlink_path =
  let m = msgs req in
  let mine = u.id = (current_user req).id in
  list_table ~cls:"list fixed-sm"
    ~head:
      [
        th_ ~cls:"col-name" m.identity;
        th_ m.created;
        th_ m.last_login;
        th_menu m;
      ]
    (List.map
       (fun (i : Store.identity) ->
         let shown = Option.value i.email ~default:i.subject in
         tr []
           [
             td
               [ class_ "col-name" ]
               [
                 span [ class_ "name" ] [ txt "%s" shown ];
                 span [ class_ "sub" ] [ txt "%s" i.subject ];
               ];
             td [ class_ "col-time hide-sm" ] [ time_node i.created_at ];
             td [ class_ "col-time hide-sm" ] [ time_opt m i.last_login_at ];
             row_menu m ~of_:shown
               [
                 menu_post req ~danger:true
                   ~confirm:
                     (with_link_urls m ~mine link_urls u
                        ((if mine then m.confirm_unlink_mine
                          else m.confirm_unlink)
                           shown))
                   (unlink_path i) m.unlink;
               ];
           ])
       ids)

(* Without a provider, only for a user who still has identities. *)
let identities_box (t : t) req ?head_action u ids ~link_urls ~unlink_path =
  let m = msgs req in
  match (t.oidc, ids) with
  | None, [] -> null []
  | _ ->
      let name = match t.oidc with Some o -> o.name | None -> "OIDC" in
      box
        ~head:[ txt "%s" (m.identities_head name) ]
        ?head_action
        [
          (if ids = [] then
             box_body [ p [ class_ "t2" ] [ txt "%s" m.no_identities ] ]
           else identities_table req u ids ~link_urls ~unlink_path);
        ]

(* The link URLs for the user that still work, with a menu to revoke each;
   without a provider, only if there are any. *)
let link_urls_box (t : t) req (u : Store.user) urls =
  let m = msgs req in
  match (t.oidc, urls) with
  | None, [] -> null []
  | _ ->
      box
        ~head:[ txt "%s" m.unused_link_urls ]
        ?head_action:
          (Option.map
             (fun _ ->
               post_form req
                 ~attrs:[ class_ "head-action" ]
                 (Printf.sprintf "/users/%s/link-url" u.id)
                 [
                   button
                     [ type_ "submit"; class_ "link" ]
                     [ txt "%s" m.create_link_url ];
                 ])
             t.oidc)
        [
          (if urls = [] then
             box_body [ p [ class_ "t2" ] [ txt "%s" m.no_unused_link_urls ] ]
           else
             list_table ~cls:"list fixed-sm"
               ~head:
                 [
                   th_ ~cls:"col-name" m.creator;
                   th_ m.created;
                   th_ m.expires;
                   th_menu m;
                 ]
               (List.map
                  (fun (l : Store.link_url) ->
                    tr []
                      [
                        td
                          [ class_ "col-name" ]
                          [
                            span
                              [ class_ "hide-sm" ]
                              [ txt "%s" l.created_by_email ];
                            (* Without the head of the table. *)
                            span
                              [ class_ "only-sm" ]
                              [ txt "%s" (m.created_by l.created_by_email) ];
                            span
                              [ class_ "sub only-sm" ]
                              [ txt "%s " m.expires; time_node l.expires_at ];
                          ];
                        td
                          [ class_ "col-time hide-sm" ]
                          [ time_node l.created_at ];
                        td
                          [ class_ "col-time hide-sm" ]
                          [ time_node l.expires_at ];
                        row_menu m
                          ~of_:(m.expires ^ " " ^ time_text l.expires_at)
                          [
                            menu_post req ~danger:true
                              ~confirm:
                                (m.confirm_revoke_link_url
                                   (time_text l.expires_at))
                              (Printf.sprintf "/users/%s/link-urls/%s/delete"
                                 u.id l.id)
                              m.revoke;
                          ];
                      ])
                  urls));
        ]

(* [text], and what the user made that ends too when they are deleted or are
   no longer an owner. *)
let with_tokens (m : I18n.t) ~mine agent_tokens link_urls (u : Store.user) text
    =
  let tokens =
    List.length
      (List.filter
         (fun (k : Store.agent_token) -> k.created_by = Some u.id)
         agent_tokens)
  in
  with_link_urls m ~mine link_urls u
    (if tokens = 0 then text
     else
       text ^ " "
       ^ (if mine then m.also_my_agent_tokens else m.also_agent_tokens) tokens)

(* The roles that the user can be given, and for an owner, who loses that
   role, the question to ask first; [also] adds what else ends. *)
let other_roles (m : I18n.t) ~mine ~also (u : Store.user) =
  let confirm =
    if u.instance_role <> Role.Owner then None
    else
      Some
        (also
           (if mine then m.confirm_demote_self else m.confirm_demote u.email))
  in
  List.filter_map
    (fun r -> if r = u.instance_role then None else Some (r, confirm))
    Role.instances

let users_page (t : t) ?error ?form_error req =
  let m = msgs req in
  let me = current_user req in
  ok req (Store.list_identities t.store) (fun ids ->
      ok req (Store.list_agent_tokens t.store ()) @@ fun agent_tokens ->
      ok req (Store.count_link_urls t.store ~now:(t.now ())) @@ fun link_urls ->
      ok req (Store.list_link_urls t.store ~now:(t.now ())) @@ fun unused ->
      ok req (Store.list_users t.store) (fun users ->
          let ids_of (u : Store.user) =
            List.filter (fun (i : Store.identity) -> i.user_id = u.id) ids
          in
          render req ~place:(Outside Users) m.users
            [
              page_head ~count:(List.length users)
                ~action:(add_button m.add_user) m.users;
              error_opt error;
              create_box req ?error:form_error ~head:m.add_user ~label:m.add
                ~cancel:"/users" "/users"
                [
                  div
                    [ class_ "row even" ]
                    [
                      field ~id:"u-email" m.email
                        (input
                           [
                             type_ "email";
                             class_ "input";
                             id "u-email";
                             name "email";
                             required;
                             autocomplete `off;
                           ]);
                      field ~id:"u-password" m.password
                        ~hint:
                          [
                            txt "%s"
                              (m.password_hint Master_key.min_password_length);
                          ]
                        (password_input ~id:"u-password" "password");
                    ];
                  field ~cls:"field short" ~id:"u-role" m.instance_role
                    ~hint:[ txt "%s" m.instance_role_hint ]
                    (select_input ~id:"u-role" "instance_role"
                       (List.map
                          (fun r ->
                            option
                              [
                                value "%s" (Role.string_of_instance r);
                                (if r = Role.No_access then selected else null_);
                              ]
                              "%s" (role_name m r))
                          Role.instances));
                ];
              box
                [
                  list_table ~cls:"list fixed-sm"
                    ~head:
                      [
                        th_ ~cls:"col-name" m.email;
                        th_ m.instance_role;
                        th_ m.created;
                        th_menu m;
                      ]
                    (List.map
                       (fun (u : Store.user) ->
                         let mine = u.id = me.id in
                         let also = with_tokens m ~mine agent_tokens link_urls u
                         and unused =
                           List.length
                             (List.filter
                                (fun (l : Store.link_url) -> l.user_id = u.id)
                                unused)
                         in
                         tr []
                           [
                             td
                               [ class_ "col-name" ]
                               [
                                 a
                                   [ class_ "name"; href "/users/%s" u.id ]
                                   [ txt "%s" u.email ];
                                 (if mine then
                                    span [ class_ "tag" ] [ txt "%s" m.you ]
                                  else null []);
                                 span
                                   [ class_ "sub only-sm" ]
                                   [ txt "%s" (role_name m u.instance_role) ];
                                 (match ids_of u with
                                 | [] -> null []
                                 | l ->
                                     span
                                       [ class_ "sub" ]
                                       [
                                         txt "%s"
                                           (String.concat ", "
                                              (List.map
                                                 (fun (i : Store.identity) ->
                                                   Option.value i.email
                                                     ~default:i.subject)
                                                 l));
                                       ]);
                                 (if unused = 0 then null []
                                  else
                                    span
                                      [ class_ "sub" ]
                                      [
                                        txt "%s"
                                          (m.count_unused_link_urls unused);
                                      ]);
                               ];
                             td
                               [ class_ "hide-sm" ]
                               [ txt "%s" (role_name m u.instance_role) ];
                             td
                               [ class_ "col-time hide-sm" ]
                               [ time_node u.created_at ];
                             row_menu m ~of_:u.email
                               (List.map
                                  (fun (r, confirm) ->
                                    menu_post req ?confirm
                                      ~fields:
                                        [
                                          ( "instance_role",
                                            Role.string_of_instance r );
                                        ]
                                      (Printf.sprintf "/users/%s/role" u.id)
                                      (m.make_role (role_name m r)))
                                  (other_roles m ~mine ~also u)
                               @
                               if mine then []
                               else
                                 [
                                   menu_hr;
                                   menu_post req ~danger:true
                                     ~confirm:
                                       (also (m.confirm_delete_user u.email))
                                     (Printf.sprintf "/users/%s/delete" u.id)
                                     m.delete;
                                 ]);
                           ])
                       users);
                ];
            ]))

(* In the field "from" of a form that the users page has too: the form is on
   the user's own page, and comes back to it. *)
let from_user = "user"

(* A user: the accounts linked to them, the link URLs that wait to be used,
   their role, and deleting them. *)
let user_page (t : t) ?error req (u : Store.user) =
  let m = msgs req in
  let now = t.now () in
  let mine = u.id = (current_user req).id in
  ok req (Store.list_identities ~user_id:u.id t.store) @@ fun ids ->
  ok req (Store.list_link_urls ~user_id:u.id t.store ~now) @@ fun unused ->
  ok req (Store.list_agent_tokens t.store ()) @@ fun agent_tokens ->
  ok req (Store.count_link_urls t.store ~now) @@ fun link_urls ->
  let also = with_tokens m ~mine agent_tokens link_urls u in
  let role_box =
    box
      ~head:[ txt "%s" m.instance_role ]
      [
        box_body
          [
            p [ class_ "t2" ] [ txt "%s" m.instance_role_hint ];
            actions_row ~cls:"actions wraps"
              (List.map
                 (fun (r, confirm) ->
                   let label = m.make_role (role_name m r) in
                   post_form req ?confirm
                     ?confirm_label:(Option.map (fun _ -> label) confirm)
                     (Printf.sprintf "/users/%s/role" u.id)
                     [
                       input
                         [
                           type_ "hidden";
                           name "instance_role";
                           value "%s" (Role.string_of_instance r);
                         ];
                       input
                         [ type_ "hidden"; name "from"; value "%s" from_user ];
                       submit ~primary:false label;
                     ])
                 (other_roles m ~mine ~also u));
          ];
      ]
  and delete_box =
    box ~cls:"box danger-zone"
      ~head:[ txt "%s" m.delete_user ]
      [
        box_body
          [
            p [ class_ "t2" ] [ txt "%s" m.delete_user_hint ];
            post_form req
              ~confirm:(also (m.confirm_delete_user u.email))
              ~confirm_label:m.delete
              (Printf.sprintf "/users/%s/delete" u.id)
              [
                button
                  [ type_ "submit"; class_ "btn danger" ]
                  [ txt "%s" m.delete_this_user ];
              ];
          ];
      ]
  in
  render req ~place:(Outside Users) u.email
    [
      page_head
        ~ctx:
          [ span [ class_ "ctx" ] [ a [ href "/users" ] [ txt "%s" m.users ] ] ]
        ?tag:(if mine then Some m.you else None)
        ~lede:[ txt "%s: %s" m.instance_role (role_name m u.instance_role) ]
        u.email;
      error_opt error;
      identities_box t req u ids ~link_urls ~unlink_path:(fun i ->
          Printf.sprintf "/users/%s/identities/%s/delete" u.id i.id);
      link_urls_box t req u unused;
      role_box;
      (* Another owner deletes them. *)
      (if mine then null [] else delete_box);
    ]

let with_user (t : t) req f =
  ok req (Store.get_user t.store (Dream.param req "id")) f

let get_users t req = users_page t req
let get_user t req = with_user t req (user_page t req)

let post_users (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let password = field_or fields "password" in
  match
    ( password_error req password,
      Role.instance_of_string (field_or fields "instance_role") )
  with
  | Some e, _ | None, Error e -> users_page t ~form_error:e req
  | None, Ok instance_role -> (
      let* password_hash = Api.hash_password t password in
      let* r =
        Store.create_user t.store
          ~email:(String.trim (field_or fields "email"))
          ~password_hash ~instance_role
      in
      match r with
      | Ok _ -> see_other req "/users"
      | Error e -> users_page t ~form_error:(Store.error_message e) req)

(* An owner who gives up the role leaves the users page for good. *)
let post_user_role (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let on_user_page = field_or fields "from" = from_user in
  let failed error =
    if on_user_page then with_user t req (user_page t ~error req)
    else users_page t ~error req
  in
  match Role.instance_of_string (field_or fields "instance_role") with
  | Error e -> failed e
  | Ok role -> (
      let* r = Store.set_instance_role t.store (Dream.param req "id") role in
      match r with
      | Ok u when u.id = (current_user req).id && role <> Role.Owner ->
          see_other req "/vaults"
      | Ok u ->
          see_other req (if on_user_page then "/users/" ^ u.id else "/users")
      | Error e -> failed (Store.error_message e))

let post_user_link_url (t : t) req =
  let m = msgs req in
  with_user t req (fun u ->
      let* r = Api.new_link_url t ~created_by:(current_user req).id u in
      match r with
      | Error `No_provider -> Dream.empty `Not_Found
      | Error (`Store e) -> store_error req e
      | Ok (url, _) ->
          let name = match t.oidc with Some o -> o.name | None -> "OIDC" in
          once_page req ~place:(Outside Users)
            ~title_text:(m.link_url_created u.email)
            ~lede:(m.link_url_lede name)
            ~back:("/users/" ^ u.id, m.back_to_user)
            [ box [ box_body [ copy_field m ~id:"link-url" url ] ] ])

let post_delete_user_link_url (t : t) req =
  with_user t req (fun u ->
      let* r =
        Store.delete_link_url t.store ~user_id:u.id ~now:(t.now ())
          (Dream.param req "link")
      in
      match r with
      | Ok () -> see_other req ("/users/" ^ u.id)
      | Error (Store.Not_found _) ->
          user_page t ~error:(msgs req).link_url_gone req u
      | Error e -> store_error req e)

let post_delete_user_identity (t : t) req =
  let user_id = Dream.param req "id" in
  (* Unlinking oneself keeps this session, as on the account page. *)
  let keep_hash =
    if user_id = (current_user req).id then
      Option.map Crypto.hash_token (Dream.field req token_field)
    else None
  in
  ok req
    (Store.delete_identity t.store ?keep_hash ~user_id
       (Dream.param req "identity"))
    (fun () -> see_other req ("/users/" ^ user_id))

let post_delete_user (t : t) req =
  let id = Dream.param req "id" in
  if id = (current_user req).id then
    users_page t ~error:(msgs req).cannot_delete_yourself req
  else
    let* r = Store.delete_user t.store id in
    match r with
    | Ok () -> see_other req "/users"
    | Error e -> users_page t ~error:(Store.error_message e) req

(* Account *)

let account_page (t : t) ?error ?token_error ?message req =
  let m = msgs req in
  let u = current_user req in
  ok req (Store.list_api_tokens t.store ~user_id:u.id) (fun tokens ->
      ok req (Store.list_identities ~user_id:u.id t.store) @@ fun ids ->
      ok req
        (Store.count_link_urls t.store ~now:(t.now ()))
        (fun link_urls ->
          render req ~place:(Outside Account) m.account
            [
              page_head ~lede:[ txt "%s" u.email ] m.account;
              error_opt error;
              notice_opt message;
              post_form req "/account/password"
                [
                  box
                    ~head:[ txt "%s" m.password ]
                    [
                      box_body
                        [
                          p [ class_ "t2" ] [ txt "%s" m.password_keeps_tokens ];
                          div
                            [ class_ "row even" ]
                            [
                              field ~id:"p-current" m.current_password
                                (password_input ~autocomplete_:`current_password
                                   ~id:"p-current" "current");
                              field ~id:"p-new" m.new_password
                                ~hint:
                                  [
                                    txt "%s"
                                      (m.password_hint
                                         Master_key.min_password_length);
                                  ]
                                (password_input ~id:"p-new" "new");
                            ];
                          actions_row [ submit m.change ];
                        ];
                    ];
                ];
              create_box req ?error:token_error ~anchor:"new-token"
                ~head:m.create_token ~label:m.create_token ~cancel:"/account"
                "/account/tokens"
                [
                  div
                    [ class_ "row even" ]
                    [
                      field ~id:"k-name" m.name_
                        (text_input ~required_:true ~id:"k-name" "name");
                      field ~id:"k-days" m.expires_after_days
                        ~hint:[ txt "%s" m.expires_hint ]
                        (days_input req ~id:"k-days");
                    ];
                ];
              box
                ~head:[ txt "%s" m.api_tokens ]
                ~head_action:(add_link ~anchor:"new-token" m.create_token)
                [
                  (if tokens = [] then
                     box_body [ p [ class_ "t2" ] [ txt "%s" m.no_api_tokens ] ]
                   else
                     list_table ~cls:"list fixed-sm"
                       ~head:
                         [
                           th_ ~cls:"col-name" m.name_;
                           th_ m.created;
                           th_ m.last_used;
                           th_ m.expires;
                           th_menu m;
                         ]
                       (List.map
                          (fun (k : Store.api_token) ->
                            tr []
                              [
                                td
                                  [ class_ "col-name" ]
                                  [
                                    span [ class_ "name" ] [ txt "%s" k.name ];
                                    span
                                      [ class_ "sub only-sm" ]
                                      [
                                        txt "%s " m.created;
                                        time_node k.created_at;
                                        sep;
                                        txt "%s " m.last_used;
                                        time_opt m k.last_used_at;
                                        sep;
                                        txt "%s " m.expires;
                                        time_opt m k.expires_at;
                                      ];
                                  ];
                                td
                                  [ class_ "col-time hide-sm" ]
                                  [ time_node k.created_at ];
                                td
                                  [ class_ "col-time hide-sm" ]
                                  [ time_opt m k.last_used_at ];
                                td
                                  [ class_ "col-time hide-sm" ]
                                  [ time_opt m k.expires_at ];
                                row_menu m
                                  [
                                    menu_post req ~danger:true
                                      ~confirm:
                                        (with_link_urls m ~mine:true link_urls u
                                           (m.confirm_revoke_token k.name))
                                      (Printf.sprintf
                                         "/account/tokens/%s/delete" k.id)
                                      m.revoke;
                                  ];
                              ])
                          tokens));
                ];
              identities_box t req u ids ~link_urls
                ?head_action:
                  (Option.map
                     (fun (o : Api.oidc) ->
                       post_form req
                         ~attrs:[ Hx.boost false; class_ "head-action" ]
                         "/account/identities"
                         [
                           button
                             [ type_ "submit"; class_ "link" ]
                             [ txt "%s" (m.link_account o.name) ];
                         ])
                     t.oidc)
                ~unlink_path:(fun i ->
                  Printf.sprintf "/account/identities/%s/delete" i.id);
            ]))

let get_account t req = account_page t req

let post_account_password (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let m = msgs req in
  let u = current_user req in
  let next = field_or fields "new" in
  (* As at the login, with its limit on failures. *)
  let* current =
    Api.password_user t req ~email:u.email ~password:(field_or fields "current")
  in
  let wrong () =
    let* () = Api.record_failed_reauth t ~user_id:u.id "wrong_password" in
    account_page t ~error:m.current_password_wrong req
  in
  match current with
  | Error (`Too_many _) ->
      let* () = Api.record_failed_reauth t ~user_id:u.id "too_many_attempts" in
      account_page t ~error:m.too_many_attempts req
  | Error (`Store e) -> store_error req e
  | Error `Wrong -> wrong ()
  | Ok found when found.id <> u.id ->
      account_page t ~error:m.current_password_wrong req
  | Ok found -> (
      match password_error req next with
      | Some e -> account_page t ~error:e req
      | None -> (
          let token = Option.get (Dream.field req token_field) in
          let* r =
            Api.change_password t found
              ~keep_hash:(Some (Crypto.hash_token token))
              next
          in
          match r with
          | Ok link_urls ->
              let message =
                if link_urls = 0 then m.password_changed
                else m.password_changed ^ " " ^ m.link_urls_ended link_urls
              in
              account_page t ~message req
          | Error `Wrong -> wrong ()
          | Error (`Store e) -> store_error req e))

let post_account_tokens (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let u = current_user req in
  let name = String.trim (field_or fields "name") in
  let expiry = expiry_field t fields in
  let m = msgs req in
  if name = "" then account_page t ~token_error:m.token_needs_name req
  else if Result.is_error expiry then
    account_page t ~token_error:m.token_expiry_invalid req
  else
    let token = Crypto.new_token Crypto.Api in
    ok req
      (Store.create_api_token t.store ~user_id:u.id ~name
         ~token_hash:(Crypto.hash_token token)
         ~expires_at:(Result.get_ok expiry))
      (fun _ ->
        once_page req ~place:(Outside Account)
          ~title_text:(m.api_token_created name) ~lede:m.api_token_lede
          ~back:("/account", m.back_to_account)
          [ box [ box_body [ copy_field m ~id:"token" token ] ] ])

let post_account_identities (t : t) req =
  match t.oidc with
  | None -> Dream.empty `Not_Found
  | Some o ->
      let u = current_user req in
      to_provider t req o
        (Api.Link
           {
             user_id = u.id;
             link_url = None;
             session_hash =
               Option.map Crypto.hash_token (Dream.field req token_field);
           })
        ~on_error:(fun _ e -> account_page t ~error:e req)

let post_delete_my_identity (t : t) req =
  let u = current_user req in
  let token = Option.get (Dream.field req token_field) in
  ok req
    (Store.delete_identity t.store ~keep_hash:(Crypto.hash_token token)
       ~user_id:u.id (Dream.param req "id"))
    (fun () -> see_other req "/account")

let post_delete_token (t : t) req =
  let u = current_user req in
  ok req
    (Store.delete_api_token t.store ~user_id:u.id (Dream.param req "id"))
    (fun () -> see_other req "/account")

(* Instance settings *)

let int_setting (t : t) key default =
  Lwt.map
    (function
      | Ok (Some v) -> Option.value (int_of_string_opt v) ~default
      | _ -> default)
    (Store.get_setting t.store key)

let settings_page (t : t) ?error ?message req =
  let m = msgs req in
  let* days = int_setting t "log_retention_days" 7 in
  let* rows = int_setting t "log_max_rows_per_vault" 10_000 in
  let* audit_days = int_setting t "audit_retention_days" 365 in
  render req ~place:(Outside Settings) ~width:Form m.settings
    [
      page_head m.settings;
      error_opt error;
      notice_opt message;
      box
        ~head:[ txt "%s" m.ca_certificate ]
        [
          box_body
            [
              p [ class_ "t2" ] [ txt "%s" m.ca_trust ];
              a
                [
                  class_ "btn";
                  href "/api/v1/ca.pem";
                  download "keystile-ca.pem";
                ]
                [ txt "%s" m.ca_download ];
            ];
        ];
      post_form req "/settings/logs"
        [
          box
            ~head:[ txt "%s" m.request_log ]
            [
              box_body
                [
                  div
                    [ class_ "row even" ]
                    [
                      field ~id:"g-days" m.keep_days
                        (number_input ~id:"g-days"
                           ~attrs:[ min "0" ]
                           "log_retention_days" (string_of_int days));
                      field ~id:"g-rows" m.keep_rows
                        ~hint:[ txt "%s" m.keep_rows_hint ]
                        (number_input ~id:"g-rows"
                           ~attrs:[ min "0" ]
                           "log_max_rows_per_vault" (string_of_int rows));
                    ];
                  actions_row [ submit m.save ];
                ];
            ];
        ];
      post_form req "/settings/audit"
        [
          box
            ~head:[ txt "%s" m.audit ]
            [
              box_body
                [
                  div
                    [ class_ "row even" ]
                    [
                      field ~id:"g-audit-days" m.keep_days
                        ~hint:[ txt "%s" m.audit_days_hint ]
                        (number_input ~id:"g-audit-days"
                           ~attrs:[ min "30"; max "3650" ]
                           "audit_retention_days" (string_of_int audit_days));
                    ];
                  actions_row [ submit m.save ];
                ];
            ];
        ];
      post_form req "/settings/master-password"
        [
          box
            ~head:[ txt "%s" m.master_password ]
            [
              box_body
                [
                  p [ class_ "t2" ] [ txt "%s" m.master_password_hint ];
                  div
                    [ class_ "row even" ]
                    [
                      field ~id:"g-current" m.current_master_password
                        (password_input ~autocomplete_:`off ~id:"g-current"
                           "current");
                      field ~id:"g-new" m.new_master_password
                        ~hint:
                          [
                            txt "%s"
                              (m.password_hint Master_key.min_password_length);
                          ]
                        (password_input ~id:"g-new" "new");
                    ];
                  actions_row [ submit m.change ];
                ];
            ];
        ];
    ]

let get_settings t req = settings_page t req

let post_settings_logs (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let values =
    List.map
      (fun k -> (k, int_of_string_opt (String.trim (field_or fields k))))
      [ "log_retention_days"; "log_max_rows_per_vault" ]
  in
  if List.exists (function _, None -> true | _, Some n -> n < 0) values then
    settings_page t ~error:(msgs req).settings_whole_numbers req
  else
    ok req
      (Store.set_settings t.store
         (List.map (fun (k, n) -> (k, string_of_int (Option.get n))) values))
    @@ fun () -> settings_page t ~message:(msgs req).saved req

let post_settings_audit (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  match
    int_of_string_opt (String.trim (field_or fields "audit_retention_days"))
  with
  | Some n when 30 <= n && n <= 3650 ->
      ok req
        (Store.set_setting t.store "audit_retention_days" (string_of_int n))
      @@ fun () -> settings_page t ~message:(msgs req).saved req
  | _ -> settings_page t ~error:(msgs req).audit_days_range req

let post_master_password (t : t) req =
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let next = field_or fields "new" in
  let m = msgs req in
  match password_error req next with
  | Some e -> settings_page t ~error:e req
  | None -> (
      let* r =
        Api.change_master_password t req (current_user req)
          ~current:(field_or fields "current")
          ~next
      in
      match r with
      | Ok () -> settings_page t ~message:m.master_password_changed req
      | Error (`Too_many _) -> settings_page t ~error:m.too_many_attempts req
      | Error (`Wrong e | `Other e) -> settings_page t ~error:e req)

(* Confirming it is you: the page that asks, the gate in front of the
   sensitive routes, and the routes that answer the page. *)

(* The provider, if the user has an identity there to log in with again. *)
let reauth_provider (t : t) (u : Store.user) =
  match t.oidc with
  | None -> Lwt.return None
  | Some o -> (
      let issuer = (Oidc.config o.client).issuer in
      let+ ids = Store.list_identities ~user_id:u.id t.store in
      match ids with
      | Ok l when List.exists (fun (i : Store.identity) -> i.issuer = issuer) l
        ->
          Some o
      | _ -> None)

(* Not boosted: the action may send the browser to another site, such as
   the provider for linking an account, which htmx cannot follow. *)
let reauth_page (t : t) req ?error ?(status = `OK) ~back key (pend : Api.reauth)
    =
  let m = msgs req in
  let* provider = reauth_provider t (current_user req) in
  let pending = input [ type_ "hidden"; name "reauth"; value "%s" key ] in
  render req ~status ~width:Narrow m.reauth_title
    [
      page_head ~lede:[ txt "%s" m.reauth_lede ] m.reauth_title;
      error_opt error;
      reauth_summary req pend;
      (if (not t.password_login) && provider = None then
         error_box m.reauth_no_way
       else null []);
      (if not t.password_login then null []
       else
         post_form req
           ~attrs:[ Hx.boost false ]
           "/reauth"
           [
             pending;
             (* For password managers: whose password this is. *)
             input
               [
                 type_ "hidden";
                 autocomplete `username;
                 value "%s" (current_user req).email;
               ];
             box
               [
                 box_body
                   [
                     field ~id:"reauth-password" m.reauth_password
                       (password_input ~autocomplete_:`current_password
                          ~id:"reauth-password" "password");
                     actions_row [ submit m.reauth_confirm ];
                   ];
               ];
           ]);
      (match provider with
      | None -> null []
      | Some o ->
          (* Not boosted: htmx cannot follow a redirect to the provider. *)
          post_form req
            ~attrs:[ Hx.boost false ]
            "/reauth/oidc"
            [
              pending;
              actions_row
                [
                  submit ~primary:(not t.password_login) (m.reauth_with o.name);
                ];
            ]);
      actions_row [ a [ class_ "btn"; href "%s" back ] [ txt "%s" m.cancel ] ];
    ]

(* Set on the request that does a confirmed action. Only the server sets
   it: a browser cannot. *)
let confirmed_field : unit Dream.field = Dream.new_field ~name:"ui-confirmed" ()

(* The routes that do confirmed actions, set on every request of the UI. *)
let dispatch_field : Dream.handler Dream.field =
  Dream.new_field ~name:"ui-dispatch" ()

(* The scheme, host and port of an origin, or of a URL. *)
let origin_of s =
  let u = Uri.of_string s in
  match (Uri.scheme u, Uri.host u) with
  | Some scheme, Some host when host <> "" ->
      let scheme = String.lowercase_ascii scheme in
      let port =
        match (Uri.port u, scheme) with
        | Some p, _ -> Some p
        | None, "https" -> Some 443
        | None, "http" -> Some 80
        | None, _ -> None
      in
      Some (scheme, String.lowercase_ascii host, port)
  | _ -> None

(* Whether a POST was sent from a page of the Web UI itself. Browsers say so
   in Sec-Fetch-Site, which no page can set; older ones send Origin, which is
   compared with the UI's own origin: the request's Host with its scheme,
   and the public URL. A page on another port of the same host is another
   origin, though the same site, and its cookies are the UI's. A client that
   sends neither is not a browser, and could send any header anyway. *)
let from_the_ui (t : t) req =
  match Dream.header req "Sec-Fetch-Site" with
  | Some site -> String.lowercase_ascii (String.trim site) = "same-origin"
  | None -> (
      match Dream.header req "Origin" with
      | None -> true
      | Some o -> (
          match origin_of o with
          | None -> false
          | Some origin ->
              let scheme = if secure t req then "https" else "http" in
              let own =
                List.filter_map (Option.map origin_of)
                  [
                    Option.map
                      (fun h -> scheme ^ "://" ^ h)
                      (Dream.header req "Host");
                    t.api_url;
                  ]
                |> List.filter_map Fun.id
              in
              List.mem origin own))

(* The routes that confirm actions, and the sensitive ones, take only forms
   of the Web UI's own pages; the request that does a confirmed action is
   made inside the server. *)
let from_the_ui_only (t : t) handler req =
  if Dream.field req confirmed_field <> None || from_the_ui t req then
    handler req
  else error_page req ~status:`Forbidden (msgs req).reauth_cross_site

(* In front of a sensitive route: the action waits, and the page asks. *)
let confirm_first (t : t) handler req =
  if Dream.field req confirmed_field <> None then handler req
  else
    from_the_ui_only t
      (fun req ->
        let* fields = form_fields req in
        let u = current_user req in
        let token = Option.get (Dream.field req token_field) in
        let back = safe_next (here req) in
        let pending =
          {
            Api.reauth_user = u.id;
            session_hash = Crypto.hash_token token;
            csrf = csrf_of_token token;
            path = Dream.target req;
            form =
              List.filter
                (fun (k, _) -> k <> "csrf")
                (Option.value fields ~default:[]);
            back;
            created = now_s t;
            asked_provider = None;
            confirmed = false;
          }
        in
        let* r = put_reauth t pending in
        match r with
        | Ok key -> reauth_page t req ~back key pending
        | Error e -> error_page req ~status:`Internal_Server_Error e)
      req

(* The action of [key], if it waits for this user and this session. It is
   taken either way. *)
let take_reauth (t : t) req key =
  let u = current_user req in
  let token = Option.get (Dream.field req token_field) in
  let+ r = (reauth_flows t).take key in
  match r with
  | Ok (Some { Oidc.data = Api.Reauth p; _ })
    when p.reauth_user = u.id
         && Crypto.equal p.session_hash (Crypto.hash_token token)
         && live_reauth t p ->
      Some p
  | Ok _ -> None
  | Error e ->
      Dream.warning (fun log -> log "reading a waiting action: %s" e);
      None

let reauth_expired req = error_page req ~status:`Gone (msgs req).reauth_expired

(* Does the action: its route, with its form, as the user of this request,
   after the route's role check again. *)
let dispatch (t : t) req (p : Api.reauth) =
  let r =
    Dream.request ~method_:`POST ~target:p.path
      ~headers:[ ("Content-Type", "application/x-www-form-urlencoded") ]
      (Dream.to_form_urlencoded p.form)
  in
  Dream.set_client r (Dream.client req);
  Dream.set_field r user_field (current_user req);
  Dream.set_field r token_field (Option.get (Dream.field req token_field));
  Dream.set_field r lang_field (lang_of req);
  Dream.set_field r theme_field (theme_of req);
  Dream.set_field r secure_field (secure t req);
  Dream.set_field r here_field p.back;
  Dream.set_field r confirmed_field ();
  match Dream.field req dispatch_field with
  | Some h -> h r
  | None -> Dream.empty `Not_Found

let post_reauth (t : t) =
  from_the_ui_only t @@ fun req ->
  let m = msgs req in
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let* p = take_reauth t req (field_or fields "reauth") in
  match p with
  | None -> reauth_expired req
  | Some _ when not t.password_login ->
      error_page req ~status:`Forbidden m.password_login_off
  | Some p -> (
      let again ~status error reason =
        let* () = Api.record_failed_reauth t ~user_id:p.reauth_user reason in
        let* r = put_reauth t p in
        match r with
        | Ok key -> reauth_page t req ~status ~error ~back:p.back key p
        | Error e -> error_page req ~status:`Internal_Server_Error e
      in
      let u = current_user req in
      let* r =
        Api.password_user t req ~email:u.email
          ~password:(field_or fields "password")
      in
      match r with
      | Ok found when found.id = u.id && not p.confirmed ->
          Lwt.catch
            (fun () ->
              Store.proving (Api.password_proof found) (fun () ->
                  dispatch t req p))
            (function
              | Store.Refused r when Api.password_changed r ->
                  again ~status:`Unauthorized m.reauth_wrong "wrong_password"
              | e -> Lwt.reraise e)
      | Ok _ | Error `Wrong ->
          again ~status:`Unauthorized m.reauth_wrong "wrong_password"
      | Error (`Too_many _) ->
          again ~status:`Too_Many_Requests m.too_many_attempts
            "too_many_attempts"
      | Error (`Store e) -> store_error req e)

let post_reauth_oidc (t : t) =
  from_the_ui_only t @@ fun req ->
  let m = msgs req in
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let* p = take_reauth t req (field_or fields "reauth") in
  let* provider = reauth_provider t (current_user req) in
  match (p, provider) with
  | Some p, Some o when not p.confirmed ->
      to_provider ~fresh:true t req o
        (Api.Reauth { p with asked_provider = Some (now_s t) })
        ~on_error:(fun status e -> error_page req ~status e)
  | Some _, None -> error_page req ~status:`Forbidden m.reauth_no_way
  | _ -> reauth_expired req

let post_reauth_finish (t : t) =
  from_the_ui_only t @@ fun req ->
  let* fields = form_fields req in
  let fields = Option.value fields ~default:[] in
  let* p = take_reauth t req (field_or fields "reauth") in
  match p with
  | Some p when p.confirmed -> dispatch t req p
  | _ -> reauth_expired req

(* The button of the page after the provider, for an approval: the action
   was confirmed before the browser left (ADR 044), so it is not asked again;
   the approval must have been started by this user in this UI session, and
   is used once. Only from the UI's own pages. *)
let post_proposal_connected (t : t) =
  from_the_ui_only t @@ fun req ->
  let m = msgs req in
  with_proposal t req (fun v view ->
      let* fields = form_fields req in
      let fields = Option.value fields ~default:[] in
      let token = Option.get (Dream.field req token_field) in
      let* r =
        Api.approval_connect_finish t ~user:(current_user req)
          ~session_hash:(Crypto.hash_token token) ~vault:v
          ~proposal_id:view.proposal.id
          (field_or fields "approval")
      in
      match r with
      | Ok (Store.Approved p) ->
          Dream.info (fun log ->
              log "OAuth: approved proposal %s in vault %s" p.id v.name);
          see_other req
            (Printf.sprintf "/vaults/%s/proposals/%s?done=approved" v.name p.id)
      | Ok (Stale view) ->
          proposal_page t req ~error:m.proposal_changed_at_provider v view
      | Error `No_flow -> proposal_page t req ~error:m.approval_no_flow v view
      | Error e -> (
          Dream.warning (fun log ->
              log "OAuth: approving proposal %s failed: %s" view.proposal.id
                (match e with
                | `Exchange c -> "the token endpoint answered " ^ c
                | `No_refresh_token -> "no refresh token"
                | `Store e -> Store.error_message e
                | _ -> "refused"));
          match e with
          | `No_refresh_token ->
              proposal_page t req ~error:m.approval_no_refresh_token v view
          | _ ->
              let _, message = connect_error_message m e in
              proposal_page t req ~error:message ~notice:m.approval_not_saved v
                view))

(* Routes *)

(* The switches: GETs, since they only change how pages look. *)
let switch_back (t : t) req ~cookie value_ =
  let next = safe_next (Option.value (Dream.query req "next") ~default:"/") in
  let* resp = see_other req next in
  (match value_ with
  | Some v ->
      Dream.set_cookie ~encrypt:false ~http_only:true ~same_site:(Some `Lax)
        ~secure:(secure t req) ~path:(Some "/")
        ~max_age:(365. *. 24. *. 3600.)
        resp req cookie v
  | None ->
      Dream.drop_cookie ~http_only:true ~same_site:(Some `Lax)
        ~secure:(secure t req) ~path:(Some "/") resp req cookie);
  Lwt.return resp

let get_lang (t : t) req =
  match I18n.of_code (Dream.param req "lang") with
  | None -> Dream.empty `Not_Found
  | Some l -> switch_back t req ~cookie:lang_cookie (Some (I18n.code l))

(* "auto" drops the cookie: the page follows the OS again. *)
let get_theme (t : t) req =
  match theme_of_code (Dream.param req "theme") with
  | None -> Dream.empty `Not_Found
  | Some Auto -> switch_back t req ~cookie:theme_cookie None
  | Some th -> switch_back t req ~cookie:theme_cookie (Some (theme_code th))

let asset ~content_type body _ =
  Dream.respond
    ~headers:
      [
        ("Content-Type", content_type);
        ("Cache-Control", "public, max-age=31536000, immutable");
      ]
    body

(* The pages behind the login, with the least role on the instance that may
   open them. Others get 403; vaults they are not members of are left out of
   the lists. *)
(* Who may open a page: users with a role on the instance, or members of the
   vault of the path with a role there (or, with [owners], any owner). *)
type need =
  | Instance of Role.instance
  | Vault of { role : Role.vault; owners : bool }
  | And_handler of need * Store.expected list

let owners = Instance Role.Owner
let members = Instance Role.Member
let users = Instance Role.No_access
let vault_admins = Vault { role = Role.Admin; owners = false }
let vault_members = Vault { role = Role.Member; owners = false }
let vault_proxies = Vault { role = Role.Proxy; owners = false }
let vault_proxies_or_owners = Vault { role = Role.Proxy; owners = true }
let vault_admins_or_owners = Vault { role = Role.Admin; owners = true }

(* What the handler of a write checks besides, by itself. *)
let managing need = And_handler (need, [ Store.An_agent ])
let managing_in_a_vault = And_handler (members, [ Store.An_agent; A_vault ])
let managing_and_revoking = And_handler (members, [ Store.An_agent; A_maker ])

let table =
  [
    (`POST, "/logout", users, post_logout);
    (`GET, "/vaults", users, get_vaults);
    (`POST, "/vaults", members, post_vaults);
    (`GET, "/vaults/:vault", vault_proxies, get_vault);
    (`GET, "/vaults/:vault/services", vault_proxies, get_services);
    (`POST, "/vaults/:vault/services", vault_members, post_services);
    (`GET, "/vaults/:vault/services/new", vault_members, get_new_service);
    ( `GET,
      "/vaults/:vault/services/:service/edit",
      vault_members,
      get_edit_service );
    (`POST, "/vaults/:vault/services/:service", vault_members, post_service);
    ( `POST,
      "/vaults/:vault/services/:service/toggle",
      vault_members,
      post_toggle_service );
    ( `POST,
      "/vaults/:vault/services/:service/delete",
      vault_members,
      post_delete_service );
    (`GET, "/vaults/:vault/credentials", vault_proxies, get_credentials);
    (`POST, "/vaults/:vault/credentials", vault_members, post_credentials);
    ( `POST,
      "/vaults/:vault/credentials/oauth",
      vault_members,
      post_oauth_credential );
    ( `POST,
      "/vaults/:vault/credentials/connect",
      vault_members,
      post_connect_credential );
    ( `POST,
      "/vaults/:vault/credentials/:key/delete",
      vault_members,
      post_delete_credential );
    (`GET, "/vaults/:vault/agents", vault_proxies, get_vault_agents);
    (`POST, "/vaults/:vault/agents", managing vault_members, post_vault_agents);
    ( `POST,
      "/vaults/:vault/agents/:agent/delete",
      vault_members,
      post_delete_vault_agent );
    (`GET, "/vaults/:vault/log", vault_proxies, get_log);
    (`GET, "/vaults/:vault/log/rows", vault_proxies, get_log_rows);
    (`GET, "/vaults/:vault/members", vault_proxies_or_owners, get_members);
    (`POST, "/vaults/:vault/members", vault_admins_or_owners, post_members);
    ( `POST,
      "/vaults/:vault/members/:user/delete",
      vault_admins_or_owners,
      post_delete_member );
    (`GET, "/vaults/:vault/proposals", vault_members, get_proposals);
    (`GET, "/vaults/:vault/proposals/:id", vault_members, get_proposal);
    ( `POST,
      "/vaults/:vault/proposals/:id/approve",
      vault_members,
      post_approve_proposal );
    ( `POST,
      "/vaults/:vault/proposals/:id/connected",
      vault_members,
      post_proposal_connected );
    ( `POST,
      "/vaults/:vault/proposals/:id/reject",
      vault_members,
      post_reject_proposal );
    (`GET, "/vaults/:vault/activity", vault_admins, get_activity);
    (`GET, "/vaults/:vault/settings", vault_admins, get_vault_settings);
    (`POST, "/vaults/:vault/settings", vault_admins, post_vault_settings);
    (`POST, "/vaults/:vault/delete", vault_admins_or_owners, post_delete_vault);
    (`GET, "/agents", members, get_agents);
    (`POST, "/agents", members, post_agents);
    (`GET, "/agents/:agent", members, get_agent);
    (`POST, "/agents/:agent/sessions", managing_in_a_vault, post_agent_sessions);
    ( `POST,
      "/agents/:agent/sessions/:id/revoke",
      managing_and_revoking,
      post_revoke_session );
    ( `POST,
      "/agents/:agent/run-tokens",
      managing_in_a_vault,
      post_agent_run_tokens );
    ( `POST,
      "/agents/:agent/run-tokens/:id/delete",
      managing_and_revoking,
      post_delete_run_token );
    ( `POST,
      "/agents/:agent/agent-tokens",
      managing owners,
      post_agent_agent_tokens );
    ( `POST,
      "/agents/:agent/agent-tokens/:id/delete",
      managing owners,
      post_delete_agent_token );
    (`POST, "/agents/:agent/delete", managing members, post_delete_agent);
    (`GET, "/users", owners, get_users);
    (`POST, "/users", owners, post_users);
    (`GET, "/users/:id", owners, get_user);
    (`POST, "/users/:id/role", owners, post_user_role);
    (`POST, "/users/:id/delete", owners, post_delete_user);
    (`POST, "/users/:id/link-url", owners, post_user_link_url);
    ( `POST,
      "/users/:id/link-urls/:link/delete",
      owners,
      post_delete_user_link_url );
    ( `POST,
      "/users/:id/identities/:identity/delete",
      owners,
      post_delete_user_identity );
    (`GET, "/account", users, get_account);
    (`POST, "/account/password", users, post_account_password);
    (`POST, "/account/identities", users, post_account_identities);
    (`POST, "/account/identities/:id/delete", users, post_delete_my_identity);
    (`POST, "/account/tokens", users, post_account_tokens);
    (`POST, "/account/tokens/:id/delete", users, post_delete_token);
    (`GET, "/audit", owners, get_audit);
    (`GET, "/settings", owners, get_settings);
    (`POST, "/settings/logs", owners, post_settings_logs);
    (`POST, "/settings/audit", owners, post_settings_audit);
    (`POST, "/settings/master-password", owners, post_master_password);
    (`POST, "/reauth", users, post_reauth);
    (`POST, "/reauth/oidc", users, post_reauth_oidc);
    (`POST, "/reauth/finish", users, post_reauth_finish);
  ]

(* The routes whose actions wait until the user confirms it is them: those
   that can send a credential to a new host, make a token, or give someone
   more access. See "Confirming it is you" in
   site/src/content/docs/how-it-works/web-ui.md. *)
let reauth_routes =
  [
    "/vaults/:vault/services";
    "/vaults/:vault/services/:service";
    "/vaults/:vault/agents";
    "/vaults/:vault/members";
    "/vaults/:vault/proposals/:id/approve";
    "/agents/:agent/sessions";
    "/agents/:agent/run-tokens";
    "/agents/:agent/agent-tokens";
    "/users";
    "/users/:id/role";
    "/users/:id/link-url";
    "/account/identities";
    "/account/tokens";
  ]

let route_roles =
  List.map
    (fun (m, path, need, _) -> (Dream.method_to_string m, path, need))
    table

(* The handler, whose writes need what it is to check by itself. *)
let rec expecting need h t req =
  match need with
  | And_handler (need, expected) ->
      Store.expecting expected (fun () -> expecting need h t req)
  | Instance _ | Vault _ -> h t req

(* A role on the instance, or on the vault of the path. A vault that the
   user is not a member of is not found, as one that does not exist; an
   owner gets the way to join it. *)
let require (t : t) need handler req =
  let m = msgs req in
  let not_allowed () = error_page req ~status:`Forbidden m.not_allowed in
  let again = ref false in
  let check handler =
    (* The user was read at the login: the second time, by their role now. *)
    let* () =
      if not !again then Lwt.return_unit
      else
        let+ u = Store.get_user t.store (current_user req).id in
        Result.iter (Dream.set_field req user_field) u
    in
    again := true;
    let u = current_user req in
    let rec by = function
      | And_handler (need, _) -> by need
      | Instance need ->
          if Role.instance_at_least need u.instance_role then
            Store.requiring (Instance need) (fun () -> handler req)
          else not_allowed ()
      | Vault { role; owners } ->
          let name = Dream.param req "vault" in
          ok req (Store.get_vault t.store name) (fun v ->
              ok req (Store.vault_role t.store ~vault_id:v.id ~user_id:u.id)
                (fun r ->
                  let pass () =
                    Dream.set_field req vault_field (v, r);
                    Store.requiring
                      (Vault { vault_id = v.id; role; owners })
                      (fun () -> handler req)
                  in
                  match r with
                  | Some r when Role.vault_at_least role r -> pass ()
                  | _ when owners && u.instance_role = Role.Owner -> pass ()
                  | Some _ ->
                      error_page req ~status:`Forbidden m.vault_not_allowed
                  | None when u.instance_role = Role.Owner -> join_page req v
                  | None -> store_error req (Store.Not_found ("vault " ^ name))))
    in
    by need
  in
  Api.rechecked
    ~only:(function Store.Lacks (Instance _ | Vault _) -> true | _ -> false)
    ~otherwise:not_allowed check handler

(* A page's handler, behind its role check; a [sensitive] action waits to be
   confirmed. *)
let guarded t ~sensitive need h =
  let h = expecting need h t in
  require t need (if sensitive then confirm_first t h else h)

let behind_login t ~sensitive need h = logged_in t (guarded t ~sensitive need h)

let routes (t : t) =
  let ui h = with_prefs t (h t) in
  let sensitive m path = m = `POST && List.mem path reauth_routes in
  (* Where a confirmed action goes: its route, behind the role check, with no
     login (the request that confirms it has one). *)
  let confirmed =
    lazy
      (Dream.router
         (List.filter_map
            (fun (m, path, need, h) ->
              if sensitive m path then
                Some (Dream.post path (guarded t ~sensitive:true need h))
              else None)
            table))
  in
  [
    Dream.get htmx_path
      (asset ~content_type:"text/javascript; charset=utf-8" Assets.htmx);
    Dream.get css_path
      (asset ~content_type:"text/css; charset=utf-8" Assets.css);
    Dream.get js_path
      (asset ~content_type:"text/javascript; charset=utf-8" Assets.js);
    Dream.get favicon_path (asset ~content_type:"image/svg+xml" Assets.favicon);
    Dream.get apple_touch_icon_path
      (asset ~content_type:"image/png" Assets.apple_touch_icon);
    Dream.get "/" (fun req -> Dream.redirect req "/vaults");
    Dream.get "/lang/:lang" (get_lang t);
    Dream.get "/theme/:theme" (get_theme t);
    Dream.get "/login" (ui get_login);
    Dream.post "/login" (ui post_login);
    Dream.get "/oidc/login" (ui get_oidc_login);
    Dream.get "/oidc/callback" (ui get_oidc_callback);
    Dream.get "/oidc/link" (ui get_oidc_link);
    Dream.post "/oidc/link" (ui post_oidc_link);
    Dream.get "/oauth/callback" (ui get_oauth_callback);
  ]
  @ List.map
      (fun (m, path, need, h) ->
        let h =
          ui (fun t req ->
              Dream.set_field req dispatch_field (Lazy.force confirmed);
              behind_login t ~sensitive:(sensitive m path) need h req)
        in
        match m with `GET -> Dream.get path h | `POST -> Dream.post path h)
      table
