(* The languages of the Web UI, and its words in each. A dictionary is a
   record, so a language that lacks a message does not compile. *)

type lang = En | Ja

let all = [ En; Ja ]
let code = function En -> "en" | Ja -> "ja"
let of_code s = List.find_opt (fun l -> code l = s) all

(* Each language names itself in the switch. *)
let name = function En -> "English" | Ja -> "日本語"

(* The best language of an Accept-Language header (RFC 9110): the one with
   the highest q, the first one on a tie. A tag matches by its primary
   subtag, so ja-JP is Japanese; q=0 means "not this one". *)
let of_accept_language header =
  let parse item =
    match String.split_on_char ';' item |> List.map String.trim with
    | [] | "" :: _ -> None
    | tag :: params ->
        let q =
          List.fold_left
            (fun q p ->
              match String.split_on_char '=' p |> List.map String.trim with
              | [ k; v ] when String.lowercase_ascii k = "q" -> (
                  match float_of_string_opt v with
                  | Some f when f >= 0. && f <= 1. -> f
                  | _ -> 0.)
              | _ -> q)
            1. params
        in
        let primary =
          String.lowercase_ascii (List.hd (String.split_on_char '-' tag))
        in
        Option.map (fun l -> (l, q)) (of_code primary)
  in
  String.split_on_char ',' header
  |> List.filter_map parse
  |> List.filter (fun (_, q) -> q > 0.)
  |> List.fold_left
       (fun best (l, q) ->
         match best with Some (_, bq) when bq >= q -> best | _ -> Some (l, q))
       None
  |> Option.map fst

(* An explicit choice, then the browser's languages, then English. *)
let choose ~cookie ~accept_language =
  match Option.bind cookie of_code with
  | Some l -> l
  | None ->
      Option.value ~default:En (Option.bind accept_language of_accept_language)

type t = {
  (* The frame: side bar, account menu *)
  menu : string;
  general : string;
  all_vaults : string;
  access : string;
  vault_settings : string;
  account : string;
  language : string;
  theme : string;
  theme_auto : string;
  theme_light : string;
  theme_dark : string;
  display : string;
  log_out : string;
  (* Errors *)
  error_title : string;
  something_went_wrong : string;
  form_expired : string;
  database_error : string;
  (* Common words *)
  name_ : string;
  name_hint : string;
  description : string;
  created : string;
  expires : string;
  last_used : string;
  create : string;
  save : string;
  change : string;
  cancel : string;
  add : string;
  edit : string;
  delete : string;
  revoke : string;
  actions : string;
  never : string;
  none_ : string;
  optional : string;
  copy : string;
  copied : string;
  copy_failed : string;
  once_warn : string;
  back_to : string -> string;
  back_to_account : string;
  back_to_vaults : string;
  expires_after_days : string;
  expires_hint : string;
  email : string;
  password : string;
  password_hint : int -> string;
  current_password : string;
  new_password : string;
  password_too_short : int -> string;
  saved : string;
  (* Log in *)
  log_in : string;
  too_many_attempts : string;
  wrong_login : string;
  log_in_with : string -> string;
  password_login_off : string;
  provider_unavailable : string -> string;
  provider_refused : string -> string;
  oidc_failed : string;
  reauth_title : string;
  reauth_lede : string;
  reauth_password : string;
  reauth_confirm : string;
  reauth_with : string -> string;
  reauth_wrong : string;
  reauth_expired : string;
  reauth_no_way : string;
  reauth_other_user : string -> string;
  reauth_stale : string -> string;
  reauth_no_auth_time : string -> string;
  reauth_no_auth_time_no_password : string -> string;
  reauth_cross_site : string;
  reauth_action : string;
  reauth_finish_lede : string -> string;
  reauth_do : string;
  not_linked : string -> string;
  no_claim : string -> string;
  no_email : string -> string;
  email_taken : string -> string;
  continue : string;
  (* Vaults *)
  vault : string;
  new_vault : string;
  no_vaults : string;
  no_vaults_hint : string;
  unmatched_hosts : string;
  unmatched_hosts_label : string;
  policy_deny : string;
  policy_passthrough : string;
  policy_deny_short : string;
  policy_passthrough_short : string;
  services : string;
  credentials : string;
  agents : string;
  log : string;
  basics : string;
  delete_vault : string;
  delete_vault_hint : string;
  delete_this_vault : string;
  confirm_delete_vault : string -> string;
  (* Services *)
  service : string;
  add_service : string;
  edit_service : string -> string;
  template : string;
  use_template : string;
  template_filled : string -> string;
  unknown_template : string -> string;
  unnamed_headers : string -> string;
  unnamed_query_params : string -> string;
  no_services : string;
  no_services_hint : string;
  auth : string;
  auth_section : string;
  auth_bearer : string;
  auth_basic : string;
  auth_api_key : string;
  auth_headers : string;
  auth_none : string;
  no_auth : string;
  substitution_count : int -> string;
  enable : string;
  disable : string;
  disabled : string;
  confirm_delete_service : string -> string;
  host : string;
  host_hint : string;
  port : string;
  port_hint : string;
  path_prefix : string;
  path_hint : string;
  enabled : string;
  enabled_hint : string;
  credential : string;
  username_credential : string;
  password_credential : string;
  no_keys : string;
  header : string;
  prefix : string;
  headers : string;
  headers_hint : string;
  none_hint : string;
  substitutions : string;
  rules : string;
  rules_hint : string;
  for_example : string;
  substitution_headers : string;
  substitution_headers_hint : string;
  substitution_query_params : string;
  substitution_query_params_hint : string;
  (* Credentials *)
  key : string;
  key_hint : string;
  value : string;
  value_hint : string;
  updated : string;
  set_credential : string;
  no_credentials : string;
  no_credentials_hint : string;
  confirm_delete_credential : string -> string;
  kind : string;
  static_credential : string;
  add_oauth_credential : string;
  oauth_lede : string;
  token_url : string;
  token_url_hint : string;
  client_id : string;
  token_auth : string;
  token_auth_none : string;
  token_auth_basic : string;
  token_auth_post : string;
  client_secret : string;
  client_secret_hint : string;
  scopes : string;
  scopes_hint : string;
  refresh_token : string;
  refresh_token_hint : string;
  oauth_expires : string;
  oauth_no_expiry : string;
  oauth_stopped : string -> string;
  oauth_failing : string -> string;
  set_again : string;
  oauth_refresh_failed : string -> string;
  connect_provider : string;
  connect_lede : string;
  authorize_url : string;
  authorize_url_hint : string;
  redirect_url : string;
  redirect_url_hint : string;
  connect : string;
  connect_again : string;
  connect_failed : string;
  connect_no_flow : string;
  connect_state : string;
  connect_refused : string -> string;
  connect_exchange_failed : string -> string;
  connect_no_refresh_token : string;
  connect_gone : string;
  back_to_credentials : string;
  (* Access *)
  agent : string;
  session_label : string;
  give_access : string;
  remove_access : string;
  no_access : string;
  no_access_hint : string;
  everyone_has_access : string;
  confirm_remove_access : agent:string -> vault:string -> string;
  (* Log *)
  status : string;
  filter : string;
  time : string;
  request : string;
  result : string;
  no_requests : string;
  (* Agents *)
  new_agent : string;
  no_agents : string;
  no_agents_hint : string;
  no_access_yet : string;
  no_vaults_for_agent : string;
  add_vault : string;
  add_agent : string;
  add_user : string;
  active_sessions : string;
  no_sessions : string;
  hours : string;
  hours_hint : string;
  create_session : string;
  session_length : string;
  session_created : string;
  session_for : agent:string -> vault:string -> string;
  session_lede : string;
  read_token_lede : string;
  proxy_off : string;
  ca_line : string;
  confirm_revoke_session : string;
  run_tokens : string;
  run_tokens_hint : string;
  no_run_tokens : string;
  create_run_token : string;
  token_needs_name : string;
  token_expiry_invalid : string;
  run_token_created : string -> string;
  run_token_lede : string;
  run_agent : string;
  run_agent_lede : string;
  confirm_revoke_run_token : string -> string;
  agent_tokens : string;
  agent_tokens_hint : string;
  no_agent_tokens : string;
  create_agent_token : string;
  agent_token_created : string -> string;
  agent_token_lede : string;
  agent_token_use_lede : string;
  confirm_revoke_agent_token : string -> string;
  expires_in_days : int -> string;
  via_agent_token : string -> string;
  created_by : string -> string;
  also_agent_tokens : int -> string;
  also_my_agent_tokens : int -> string;
  also_link_urls : int -> string;
  also_my_link_urls : int -> string;
  delete_agent : string;
  delete_agent_hint : string;
  delete_this_agent : string;
  confirm_delete_agent : string -> string;
  (* Users *)
  users : string;
  role_owner : string;
  role_member : string;
  role_no_access : string;
  instance_role : string;
  instance_role_hint : string;
  make_role : string -> string;
  delete_user : string;
  delete_user_hint : string;
  delete_this_user : string;
  not_allowed : string;
  no_vaults_not_member : string;
  no_vaults_member : string;
  confirm_demote : string -> string;
  confirm_demote_self : string;
  (* Members of a vault *)
  members : string;
  vault_role : string;
  vault_role_admin : string;
  vault_role_member : string;
  vault_role_proxy : string;
  vault_role_hint : string;
  add_member : string;
  no_members : string;
  no_members_hint : string;
  confirm_remove_member : string -> string;
  confirm_leave_vault : string;
  confirm_vault_demote_self : string;
  remove_member : string;
  join : string;
  join_vault : string;
  join_title : string;
  join_hint : string;
  not_joined : string;
  vault_not_allowed : string;
  agent_not_managed : string;
  you : string;
  cannot_delete_yourself : string;
  confirm_delete_user : string -> string;
  identities_head : string -> string;
  no_identities : string;
  link_account : string -> string;
  identity : string;
  last_login : string;
  unlink : string;
  confirm_unlink : string -> string;
  confirm_unlink_mine : string -> string;
  create_link_url : string;
  link_url_created : string -> string;
  link_url_lede : string -> string;
  back_to_user : string;
  unused_link_urls : string;
  no_unused_link_urls : string;
  count_unused_link_urls : int -> string;
  creator : string;
  confirm_revoke_link_url : string -> string;
  link_url_gone : string;
  link_title : string;
  link_lede : string -> string;
  link_code : string;
  link_code_hint : string;
  link_with : string -> string;
  link_url_invalid : string;
  already_linked : string -> string;
  (* Account *)
  api_tokens : string;
  no_api_tokens : string;
  create_token : string;
  api_token_created : string -> string;
  api_token_lede : string;
  current_password_wrong : string;
  password_changed : string;
  link_urls_ended : int -> string;
  password_keeps_tokens : string;
  confirm_revoke_token : string -> string;
  (* Instance settings *)
  settings : string;
  ca_certificate : string;
  ca_trust : string;
  ca_download : string;
  request_log : string;
  keep_days : string;
  keep_rows : string;
  keep_rows_hint : string;
  audit : string;
  audit_hint : string;
  activity : string;
  activity_hint : string;
  no_audit : string;
  audit_actor : string;
  audit_action : string;
  audit_target : string;
  audit_show_refresh : string;
  audit_changes : string;
  older : string;
  audit_days_hint : string;
  audit_days_range : string;
  master_password : string;
  master_password_hint : string;
  current_master_password : string;
  new_master_password : string;
  settings_whole_numbers : string;
  master_password_changed : string;
  proposals : string;
  proposals_hint : string;
  no_proposals : string;
  proposal : string;
  proposal_status : string -> string;
  proposal_from : string -> string;
  proposed_at : string;
  decided_by : string;
  reason : string;
  written_by_agent : string;
  agent_message : string;
  proposed_services : string;
  proposed_credentials : string;
  new_service : string;
  changed_service : string;
  current : string;
  after : string;
  rule_host : string;
  rule_port : string;
  rule_path : string;
  auth_kind : string;
  auth_details : string;
  credential_keys : string;
  yes : string;
  no : string;
  any_port : string;
  slot_value : string;
  slot_replaces : string;
  how_to_obtain : string;
  obtain_at : string;
  warn_new_host : string -> string -> string;
  warn_new_host_unused : string -> string;
  warn_covers : string -> string;
  warn_moves : string -> string -> string;
  warn_without_auth : string;
  warn_sends_differently : string -> string;
  warn_opens_disabled : string -> string;
  vault_takes_no_proposals : string;
  reason_too_long : string;
  confirm_warnings : string;
  approve : string;
  reject : string;
  reject_reason_hint : string;
  proposal_changed : string;
  proposal_approved : string;
  proposal_rejected : string;
  confirm_all : string;
  pending_count : int -> string;
  take_proposals : string;
  take_proposals_hint : string;
  slot_oauth_lede : string;
  warn_new_token_url : string -> string;
  warn_new_authorize_url : string -> string;
  slot_oauth_replaces : string;
  approval_no_refresh_token : string;
  connect_or_approval_gone : string;
  confirm_token_url : string;
  connect_and_approve : string;
  approve_needs_public_url : string;
  approval_finish_title : string;
  approval_finish_lede : string -> string;
  back_to_proposal : string;
  approval_no_flow : string;
  approval_not_saved : string;
  proposal_changed_at_provider : string;
}

let en =
  {
    menu = "Menu";
    general = "General";
    all_vaults = "All vaults";
    access = "Access";
    vault_settings = "Vault settings";
    account = "Account";
    language = "Language";
    theme = "Theme";
    theme_auto = "Match the OS";
    theme_light = "Light";
    theme_dark = "Dark";
    display = "Display";
    log_out = "Log out";
    error_title = "Error";
    something_went_wrong = "Something went wrong";
    form_expired = "The form expired; reload the page.";
    database_error = "Database error";
    name_ = "Name";
    name_hint = "Lower case letters, digits and hyphens.";
    description = "Description";
    created = "Created";
    expires = "Expires";
    last_used = "Last used";
    create = "Create";
    save = "Save";
    change = "Change";
    cancel = "Cancel";
    add = "Add";
    edit = "Edit";
    delete = "Delete";
    revoke = "Revoke";
    actions = "Actions";
    never = "Never";
    none_ = "None";
    optional = "Optional";
    copy = "Copy";
    copied = "Copied";
    copy_failed = "Could not copy. The value is selected; copy it by hand.";
    once_warn = "It cannot be shown again after you leave this page.";
    back_to = Printf.sprintf "Back to %s";
    back_to_account = "Back to Account";
    back_to_vaults = "Back to all vaults";
    expires_after_days = "Expires after (days)";
    expires_hint = "Never if empty.";
    email = "Email";
    password = "Password";
    password_hint = Printf.sprintf "At least %d characters.";
    current_password = "Current password";
    new_password = "New password";
    password_too_short =
      Printf.sprintf "The password must have at least %d characters.";
    saved = "Saved.";
    log_in = "Log in";
    too_many_attempts = "Too many failed attempts; try again later.";
    wrong_login = "Wrong email or password.";
    log_in_with = Printf.sprintf "Log in with %s";
    password_login_off = "Logging in with a password is turned off.";
    provider_unavailable =
      Printf.sprintf "%s cannot be reached; try again later.";
    provider_refused = Printf.sprintf "%s did not log you in.";
    oidc_failed = "The login could not be checked; start again.";
    reauth_title = "Confirm it's you";
    reauth_lede =
      "This action can give access to credentials or change who can use them, \
       so it waits until you confirm it's you, each time.";
    reauth_password = "Your password";
    reauth_confirm = "Confirm";
    reauth_with = Printf.sprintf "Confirm with %s";
    reauth_wrong = "Wrong password.";
    reauth_expired =
      "The action expired or was already done. If it was not done, send it \
       again.";
    reauth_no_way =
      "There is no way to confirm it's you: password login is turned off and \
       your account is linked to no provider.";
    reauth_other_user =
      Printf.sprintf
        "%s logged in another account. Nothing was changed; send the action \
         again.";
    reauth_stale =
      Printf.sprintf
        "%s did not say that you logged in again just now. Nothing was changed.";
    reauth_no_auth_time =
      Printf.sprintf
        "%s did not say when you logged in, so it cannot confirm actions. \
         Nothing was changed; send the action again and confirm with your \
         password.";
    reauth_no_auth_time_no_password =
      Printf.sprintf
        "%s did not say when you logged in, so it cannot confirm actions, and \
         password login is turned off. Nothing was changed. Ask the operator \
         to restart keystile for a while with password login on.";
    reauth_cross_site =
      "This form was not sent from a page of keystile. Nothing was changed.";
    reauth_action = "The action";
    reauth_finish_lede =
      Printf.sprintf
        "%s confirmed it's you. Check that this is the action you sent, then \
         do it.";
    reauth_do = "Do it";
    not_linked =
      Printf.sprintf
        "This %s account is not linked to a keystile user. Ask an owner to \
         link it.";
    no_claim =
      Printf.sprintf
        "This %s account is not linked to a keystile user, and the provider \
         does not say that it may have one. Ask an owner to add you.";
    no_email =
      Printf.sprintf
        "keystile could not create your user: the %s account has no verified \
         email that keystile can keep. Ask an owner to add you.";
    email_taken =
      Printf.sprintf
        "keystile could not create your user: another user has the email of \
         this %s account. Ask an owner to link the account to your user.";
    continue = "Continue";
    vault = "Vault";
    new_vault = "New vault";
    no_vaults = "No vaults yet";
    no_vaults_hint = "A vault holds credentials and the services that use them.";
    unmatched_hosts = "Unmatched hosts";
    unmatched_hosts_label = "Hosts that no service matches";
    policy_deny = "Deny";
    policy_passthrough = "Pass through without credentials";
    policy_deny_short = "Deny";
    policy_passthrough_short = "Pass through";
    services = "Services";
    credentials = "Credentials";
    agents = "Agents";
    log = "Log";
    basics = "Basics";
    delete_vault = "Delete vault";
    delete_vault_hint =
      "Its credentials, services, sessions and run tokens are deleted too.";
    delete_this_vault = "Delete this vault";
    confirm_delete_vault =
      Printf.sprintf
        "Delete the vault %s, its credentials, services, sessions and run \
         tokens?";
    service = "Service";
    add_service = "Add service";
    edit_service = Printf.sprintf "Edit service “%s”";
    template = "From a template";
    use_template = "Fill in";
    template_filled =
      Printf.sprintf
        "Filled in from the template for %s. Check the header against the \
         provider's document:";
    unknown_template = Printf.sprintf "There is no template named %s.";
    unnamed_headers =
      Printf.sprintf
        "The substitution %s replaces in headers: name them in “Headers to \
         replace in”.";
    unnamed_query_params =
      Printf.sprintf
        "The substitution %s replaces in the query: name the parameters in \
         “Query parameters to replace in”.";
    no_services = "No services yet";
    no_services_hint =
      "A service says which credential goes with requests to a host.";
    auth = "Auth";
    auth_section = "Authentication";
    auth_bearer = "Bearer";
    auth_basic = "Basic";
    auth_api_key = "API key";
    auth_headers = "Custom";
    auth_none = "None";
    no_auth = "No auth";
    substitution_count =
      (function
      | 1 -> "1 substitution"
      | n -> Printf.sprintf "%d substitutions" n);
    enable = "Enable";
    disable = "Disable";
    disabled = "Disabled";
    confirm_delete_service = Printf.sprintf "Delete the service %s?";
    host = "Host";
    host_hint = "matches its subdomains.";
    port = "Port";
    port_hint =
      "HTTPS on 443 only if empty or 443. Any other port also matches plain \
       HTTP.";
    path_prefix = "Path prefix";
    path_hint = "Every path if empty. A literal % is %25.";
    enabled = "Enabled";
    enabled_hint = "While disabled, it answers 403.";
    credential = "Credential";
    username_credential = "User name credential";
    password_credential = "Password credential";
    no_keys = "This vault has no credentials yet.";
    header = "Header";
    prefix = "Prefix";
    headers = "Headers";
    headers_hint = "One per line: Name: value with {{ KEY }}.";
    none_hint = "Requests to this host pass without credentials.";
    substitutions = "Substitutions";
    rules = "Rules";
    rules_hint =
      "One per line: key, placeholder and where (header, query or body; header \
       if left out).";
    for_example = "e.g.";
    substitution_headers = "Headers to replace in";
    substitution_headers_hint =
      "Comma-separated. Only headers whose values do not come back in \
       responses.";
    substitution_query_params = "Query parameters to replace in";
    substitution_query_params_hint = "Comma-separated, case-sensitive.";
    key = "Key";
    key_hint = "UPPER_SNAKE_CASE. Setting a key again replaces its value.";
    value = "Value";
    value_hint = "Encrypted; it cannot be read back.";
    updated = "Updated";
    set_credential = "Set a credential";
    no_credentials = "No credentials yet";
    no_credentials_hint =
      "Services pick credentials by key; their values cannot be read back.";
    confirm_delete_credential = Printf.sprintf "Delete the credential %s?";
    kind = "Type";
    static_credential = "Static";
    add_oauth_credential = "Add an OAuth credential";
    oauth_lede =
      "keystile refreshes the access token with the refresh token when it is \
       about to expire.";
    token_url = "Token URL";
    token_url_hint = "The provider's token endpoint, over HTTPS.";
    client_id = "Client ID";
    token_auth = "Client authentication";
    token_auth_none = "None (a public client)";
    token_auth_basic = "Client secret in Authorization: Basic";
    token_auth_post = "Client secret in the form";
    client_secret = "Client secret";
    client_secret_hint =
      "Only with a client secret in Basic or the form. Encrypted; it cannot be \
       read back.";
    scopes = "Scopes";
    scopes_hint = "Space-separated. Optional.";
    refresh_token = "Refresh token";
    refresh_token_hint =
      "keystile refreshes with it at once, to check it. Encrypted; it cannot \
       be read back. Set the credential again with a new one at any time.";
    oauth_expires = "Expires";
    oauth_no_expiry = "No expiry";
    oauth_stopped = Printf.sprintf "Refresh stopped: %s";
    oauth_failing = Printf.sprintf "Last refresh failed: %s";
    set_again = "Set again";
    oauth_refresh_failed =
      Printf.sprintf "The token endpoint did not refresh: %s";
    connect_provider = "Connect with a provider";
    connect_lede =
      "Your browser goes to the provider to consent, and comes back here; \
       keystile then gets the tokens and refreshes the access token as for a \
       pasted one.";
    authorize_url = "Authorization URL";
    authorize_url_hint =
      "The provider's authorization endpoint, over HTTPS. Parameters that it \
       needs to give a refresh token, such as access_type=offline, go in it.";
    redirect_url = "Redirect URL";
    redirect_url_hint = "Register this at the provider for the client.";
    connect = "Connect";
    connect_again = "Connect again";
    connect_failed = "The credential was not connected";
    connect_no_flow =
      "This connection expired, was already used, or was started in another \
       browser. Start it again.";
    connect_state = "The provider sent back a state that does not match.";
    connect_refused = Printf.sprintf "The provider refused: %s";
    connect_exchange_failed =
      Printf.sprintf "The token endpoint did not give tokens: %s";
    connect_no_refresh_token =
      "The provider gave no refresh token, so keystile could not refresh the \
       access token. Check that the client and the authorization URL ask for \
       one (offline access).";
    connect_gone = "The vault or the user was removed meanwhile.";
    back_to_credentials = "Back to the credentials";
    agent = "Agent";
    session_label = "Label";
    give_access = "Give access";
    remove_access = "Remove access";
    no_access = "No agent has access yet";
    no_access_hint = "Only agents with access can get sessions on this vault.";
    everyone_has_access = "Every agent has access, or there are no agents yet.";
    confirm_remove_access =
      (fun ~agent ~vault ->
        Printf.sprintf
          "Take the access of %s to %s away? Its run tokens and sessions on \
           this vault are revoked too, and giving the access back does not \
           bring them back."
          agent vault);
    status = "Status";
    filter = "Filter";
    time = "Time";
    request = "Request";
    result = "Result";
    no_requests = "No requests yet.";
    new_agent = "New agent";
    no_agents = "No agents yet";
    no_agents_hint = "An agent gets sessions on the vaults it has access to.";
    no_access_yet = "Add the agent on a vault's Access page.";
    no_vaults_for_agent = "No access yet";
    add_vault = "Add vault";
    add_agent = "Add agent";
    add_user = "Add user";
    active_sessions = "Active sessions";
    no_sessions = "No active sessions.";
    hours = "Hours";
    hours_hint = "5 minutes to 7 days.";
    create_session = "Create session";
    session_length = "A session lasts between 5 minutes and 7 days.";
    session_created = "Session was created";
    session_for =
      (fun ~agent ~vault ->
        Printf.sprintf "A proxy session of %s on the vault %s." agent vault);
    session_lede = "Then set:";
    read_token_lede =
      "In the shell that starts the agent, run this line alone. read waits for \
       the token: paste the token above and press Enter. It is not shown and \
       stays out of the shell's history.";
    proxy_off = "(the proxy is turned off)";
    ca_line =
      "Save the CA certificate and put its path in place of \
       /path/to/keystile-ca.pem: ";
    confirm_revoke_session = "Revoke this session?";
    run_tokens = "Run tokens";
    run_tokens_hint =
      "For keystile run. Revoking one also revokes the sessions it created.";
    no_run_tokens = "No run tokens.";
    create_run_token = "Create run token";
    token_needs_name = "A token needs a name.";
    token_expiry_invalid =
      "The expiry must be a whole number of days, 1 or more, and end before \
       the year 10000. Leave it empty for no expiry.";
    run_token_created = Printf.sprintf "Run token “%s” was created";
    run_token_lede = "Copy this token for keystile run.";
    run_agent = "Run the agent";
    run_agent_lede = "Then start the agent:";
    confirm_revoke_run_token =
      Printf.sprintf "Revoke the run token %s and the sessions it created?";
    agent_tokens = "Agent tokens";
    agent_tokens_hint =
      "For an agent that runs as a service. It works on every vault the agent \
       has access to, and the proxy URL names the vault. It stops when it is \
       revoked or expires, when the owner who made it is no longer an owner, \
       and on any vault the agent loses access to.";
    no_agent_tokens = "No agent tokens.";
    create_agent_token = "Create agent token";
    agent_token_created = Printf.sprintf "Agent token “%s” was created";
    agent_token_lede = "Copy this token into the agent's secret store.";
    agent_token_use_lede =
      "Put the vault of each request in the proxy URL, in place of <vault>:";
    confirm_revoke_agent_token =
      Printf.sprintf "Revoke the agent token %s? The agent stops at once.";
    expires_in_days = Printf.sprintf "%d days";
    via_agent_token = Printf.sprintf "agent token %s";
    created_by = Printf.sprintf "by %s";
    also_agent_tokens =
      (function
      | 1 -> "The agent token they created is revoked too."
      | n ->
          Printf.sprintf "The %d agent tokens they created are revoked too." n);
    also_my_agent_tokens =
      (function
      | 1 -> "The agent token you created is revoked too."
      | n -> Printf.sprintf "The %d agent tokens you created are revoked too." n);
    also_link_urls =
      (function
      | 1 -> "The unused link URL they created stops working too."
      | n ->
          Printf.sprintf
            "The %d unused link URLs they created stop working too." n);
    also_my_link_urls =
      (function
      | 1 -> "The unused link URL you created stops working too."
      | n ->
          Printf.sprintf "The %d unused link URLs you created stop working too."
            n);
    delete_agent = "Delete agent";
    delete_agent_hint = "Its sessions, run tokens and agent tokens end too.";
    delete_this_agent = "Delete this agent";
    confirm_delete_agent =
      Printf.sprintf "Delete the agent %s, its sessions and tokens?";
    users = "Users";
    role_owner = "Owner";
    role_member = "Member";
    role_no_access = "No access";
    instance_role = "Role";
    instance_role_hint =
      "Everyone sees the vaults they are in. Members also create vaults and \
       agents. Owners also manage users and settings, and see every vault by \
       name.";
    make_role = Printf.sprintf "Change the role to %s";
    delete_user = "Delete user";
    delete_user_hint = "Their sessions and tokens end too.";
    delete_this_user = "Delete this user";
    not_allowed = "Your role does not allow this page. An owner can change it.";
    no_vaults_not_member = "An owner or a vault's admin can add you to a vault.";
    no_vaults_member = "You are not a member of any vault";
    confirm_demote =
      Printf.sprintf
        "Take the owner role from %s? They can no longer manage users, \
         settings and other people's vaults and agents.";
    confirm_demote_self =
      "Give up the owner role? You can no longer open this page, and only \
       another owner can give the role back.";
    members = "Members";
    vault_role = "Role";
    vault_role_admin = "Admin";
    vault_role_member = "Member";
    vault_role_proxy = "Proxy";
    vault_role_hint =
      "Proxies see the vault and make sessions and run tokens for the agents \
       with access. Members also change credentials, services and access. \
       Admins also manage members and the vault's settings.";
    add_member = "Add member";
    no_members = "No members yet";
    no_members_hint = "An owner can join the vault, or add a member.";
    confirm_remove_member =
      Printf.sprintf
        "Remove %s from the vault? The sessions and run tokens they made on it \
         are revoked.";
    confirm_leave_vault =
      "Leave the vault? The sessions and run tokens you made on it are revoked.";
    confirm_vault_demote_self =
      "Give up the admin role on this vault? You can no longer manage its \
       members and settings, and only another admin or an owner can give the \
       role back.";
    remove_member = "Remove from the vault";
    join = "Join";
    join_vault = "Join as an admin";
    join_title = "You are not a member of this vault";
    join_hint =
      "Owners see what is in a vault only as its members. Joining makes you an \
       admin of the vault.";
    not_joined = "Not joined";
    vault_not_allowed =
      "Your role on this vault does not allow this. An admin of the vault can \
       change it.";
    agent_not_managed =
      "You do not manage this agent. Owners do, and so do users who are \
       members or admins of every vault it has access to. If it has access to \
       none, keystile members do.";
    you = "You";
    cannot_delete_yourself = "You cannot delete yourself; another owner can.";
    confirm_delete_user = Printf.sprintf "Delete the user %s?";
    identities_head = Printf.sprintf "%s accounts";
    no_identities = "No account is linked.";
    link_account = Printf.sprintf "Link a %s account";
    identity = "Account";
    last_login = "Last login";
    unlink = "Unlink";
    confirm_unlink =
      Printf.sprintf "Unlink %s? The user's sessions in the Web UI end.";
    confirm_unlink_mine =
      Printf.sprintf "Unlink %s? Your other sessions in the Web UI end.";
    create_link_url = "Create link URL";
    link_url_created = Printf.sprintf "Link URL for %s";
    link_url_lede =
      Printf.sprintf
        "It works once, for 24 hours: whoever opens it and logs in with %s is \
         linked to this user. Send it only to them.";
    back_to_user = "Back to the user";
    unused_link_urls = "Unused link URLs";
    no_unused_link_urls = "No unused link URLs.";
    count_unused_link_urls =
      (function
      | 1 -> "1 unused link URL"
      | n -> Printf.sprintf "%d unused link URLs" n);
    creator = "Created by";
    confirm_revoke_link_url =
      Printf.sprintf "Revoke the link URL that expires at %s?";
    link_url_gone = "This link URL was already used or revoked, or it expired.";
    link_title = "Link your account";
    link_lede =
      Printf.sprintf
        "Log in with %s to link that account to your keystile user.";
    link_code = "Code";
    link_code_hint = "The part of the link URL after #.";
    link_with = Printf.sprintf "Link with %s";
    link_url_invalid =
      "This link URL no longer works. Ask an owner for a new one.";
    already_linked =
      Printf.sprintf "This %s account is already linked to a user.";
    api_tokens = "API tokens";
    no_api_tokens = "No API tokens.";
    create_token = "Create token";
    api_token_created = Printf.sprintf "API token “%s” was created";
    api_token_lede = "Copy this token for the Web API, the CLI or Terraform.";
    current_password_wrong = "The current password is wrong.";
    password_changed =
      "The password was changed; other sessions were logged out.";
    link_urls_ended =
      (function
      | 1 ->
          "The unused link URL you created stopped working too. Create and \
           send a new one if needed."
      | n ->
          Printf.sprintf
            "The %d unused link URLs you created stopped working too. Create \
             and send new ones if needed."
            n);
    password_keeps_tokens =
      "Tokens of every kind stay valid when the password changes. Revoke them \
       below and on the agents' pages if they may have leaked.";
    confirm_revoke_token = Printf.sprintf "Revoke the token %s?";
    settings = "Settings";
    ca_certificate = "CA certificate";
    ca_trust = "Agents that do not run with keystile run must trust it.";
    ca_download = "Download keystile-ca.pem";
    request_log = "Request log";
    keep_days = "Keep rows for (days)";
    keep_rows = "Rows kept per vault";
    keep_rows_hint = "0 for no limit.";
    audit = "Audit";
    audit_hint =
      "Every change made through the Web API and the Web UI, who made it and \
       how. Values of credentials and tokens are never recorded.";
    activity = "Activity";
    activity_hint = "The changes made in this vault, who made them and how.";
    no_audit = "No changes recorded.";
    audit_actor = "Who";
    audit_action = "What";
    audit_target = "On";
    audit_show_refresh = "Show automatic refreshes";
    audit_changes = "Changes";
    older = "Older";
    audit_days_hint = "From 30 to 3650 days.";
    audit_days_range = "Keep the record from 30 to 3650 days.";
    master_password = "Master password";
    master_password_hint =
      "Changing it wraps the data key again; credentials are not re-encrypted. \
       Then update the file, secret or variable that gives it to the server, \
       or its next start fails with a wrong master password.";
    current_master_password = "Current master password";
    new_master_password = "New master password";
    settings_whole_numbers = "Both values are whole numbers, 0 or more.";
    master_password_changed = "The master password was changed.";
    proposals = "Proposals";
    proposals_hint =
      "What agents of this vault ask to set up. Nothing changes until a member \
       approves.";
    no_proposals = "No proposals.";
    proposal = "Proposal";
    proposal_status =
      (function
      | "pending" -> "Pending"
      | "approved" -> "Approved"
      | "rejected" -> "Rejected"
      | "expired" -> "Expired"
      | s -> s);
    proposal_from = Printf.sprintf "From the agent %s";
    proposed_at = "Sent";
    decided_by = "Decided by";
    reason = "Reason";
    written_by_agent =
      "Written by the agent. It is not checked, and it is not a link.";
    agent_message = "Message";
    proposed_services = "Services";
    proposed_credentials = "Credentials to create";
    new_service = "New";
    changed_service = "Changes";
    current = "Now";
    after = "After";
    rule_host = "Host";
    rule_port = "Port";
    rule_path = "Path prefix";
    auth_kind = "Auth";
    auth_details = "Auth settings";
    credential_keys = "Credentials";
    yes = "Yes";
    no = "No";
    any_port = "HTTPS on 443";
    slot_value = "Value";
    slot_replaces = "A credential with this key exists; the value replaces it.";
    how_to_obtain = "How to get it";
    obtain_at = "Where to get it";
    warn_new_host =
      Printf.sprintf
        "%s is sent to a new destination (host:port/path); it is used now by \
         %s.";
    warn_new_host_unused =
      Printf.sprintf "%s is sent here; no service uses it now.";
    warn_covers =
      Printf.sprintf
        "It is more specific than %s, and takes over some of its requests.";
    warn_moves = Printf.sprintf "It moves the service from %s to %s.";
    warn_without_auth =
      "It lets requests out without credentials, in a vault that denies other \
       hosts.";
    warn_sends_differently =
      Printf.sprintf
        "It sends %s differently: another kind of auth, header, prefix or \
         template.";
    warn_opens_disabled =
      Printf.sprintf "It allows requests stopped by disabling %s.";
    vault_takes_no_proposals =
      "This vault does not take proposals now, so this one cannot be approved. \
       It can be rejected.";
    reason_too_long = "The reason is longer than 500 characters.";
    confirm_warnings = "I have read the warnings for this service.";
    approve = "Approve";
    reject = "Reject";
    reject_reason_hint = "Optional. The agent can read it.";
    proposal_changed =
      "The vault or the proposal changed since the page was shown. Read it \
       again before approving.";
    proposal_approved = "Approved: the services and credentials are set.";
    proposal_rejected = "Rejected.";
    confirm_all = "Check the box of every service with warnings.";
    pending_count = Printf.sprintf "%d pending";
    take_proposals = "Agents may propose services";
    take_proposals_hint =
      "Turn it off in a vault that Terraform manages: an approved proposal \
       changes services outside its state.";
    slot_oauth_lede =
      "An OAuth credential: approving sends you to the provider to connect it. \
       The agent gave the URLs and the client; check their hosts. Enter only \
       the client secret, if the client has one.";
    warn_new_token_url =
      Printf.sprintf
        "No OAuth credential of this vault uses the token URL %s yet. keystile \
         sends the code, the client secret and the refresh token there, now \
         and at every refresh.";
    warn_new_authorize_url =
      Printf.sprintf
        "No OAuth credential of this vault was connected through the \
         authorization URL at %s yet. You will log in there, and the account \
         you log in with is the one the credential acts as.";
    slot_oauth_replaces =
      "A static credential with this key exists. The connected OAuth \
       credential replaces it, and the services that use the key send the new \
       token.";
    approval_no_refresh_token =
      "The provider gave no refresh token, so the credential could not be \
       kept. Nothing was saved. Reject the proposal, and ask the agent to \
       propose it again with an authorization URL that asks for offline access \
       (for Google, access_type=offline and prompt=consent).";
    connect_or_approval_gone =
      "This connection or approval expired, or was already used. Nothing was \
       saved this time. To approve a proposal, open it again from the vault's \
       Proposals tab; to connect a credential, start again from the \
       credentials page.";
    confirm_token_url = "I have checked the hosts of both URLs.";
    connect_and_approve = "Connect and approve";
    approve_needs_public_url =
      "Connecting needs the server's --public-url: this proposal cannot be \
       approved until it is set.";
    approval_finish_title = "Finish approving";
    approval_finish_lede =
      Printf.sprintf
        "The provider gave access for %s. Nothing is saved yet: approve to \
         save the credential and the services of the proposal.";
    back_to_proposal = "Back to the proposal";
    approval_no_flow =
      "This approval expired, was used, or was started in another session. \
       Approve the proposal again.";
    approval_not_saved = "The proposal was not approved, and nothing was saved.";
    proposal_changed_at_provider =
      "The vault or the proposal changed while you were at the provider. \
       Nothing was saved: read it again before approving.";
  }

(* vault, service, credential and agent stay in English, as in the CLI, the
   API and Terraform: capitalized where they start a label (a heading, a
   column, a menu item), in lower case inside a sentence. *)
let ja =
  {
    menu = "メニュー";
    general = "全体";
    all_vaults = "Vault 一覧";
    access = "アクセス";
    vault_settings = "Vault の設定";
    account = "アカウント";
    language = "言語";
    theme = "テーマ";
    theme_auto = "OS に合わせる";
    theme_light = "ライト";
    theme_dark = "ダーク";
    display = "表示";
    log_out = "ログアウト";
    error_title = "エラー";
    something_went_wrong = "エラーが起きました";
    form_expired = "フォームの期限が切れました。ページを読み込み直してください。";
    database_error = "データベースのエラー";
    name_ = "名前";
    name_hint = "英小文字、数字、ハイフン。";
    description = "説明";
    created = "作成日時";
    expires = "期限";
    last_used = "最終使用";
    create = "作成";
    save = "保存";
    change = "変更";
    cancel = "キャンセル";
    add = "追加";
    edit = "編集";
    delete = "削除";
    revoke = "失効";
    actions = "操作";
    never = "なし";
    none_ = "なし";
    optional = "任意";
    copy = "コピー";
    copied = "コピーしました";
    copy_failed = "コピーできませんでした。値を選んだので、手で写してください。";
    once_warn = "このページを離れると、もう表示できません。";
    back_to = Printf.sprintf "%s に戻る";
    back_to_account = "アカウントに戻る";
    back_to_vaults = "Vault 一覧に戻る";
    expires_after_days = "期限（日数）";
    expires_hint = "空なら期限なし。";
    email = "メールアドレス";
    password = "パスワード";
    password_hint = Printf.sprintf "%d 文字以上。";
    current_password = "今のパスワード";
    new_password = "新しいパスワード";
    password_too_short = Printf.sprintf "パスワードは %d 文字以上にしてください。";
    saved = "保存しました。";
    log_in = "ログイン";
    too_many_attempts = "失敗が多すぎます。しばらくしてから試してください。";
    wrong_login = "メールアドレスかパスワードが違います。";
    log_in_with = Printf.sprintf "%s でログイン";
    password_login_off = "パスワードでのログインは止められています。";
    provider_unavailable = Printf.sprintf "%s につながりません。しばらくしてから試してください。";
    provider_refused = Printf.sprintf "%s でログインできませんでした。";
    oidc_failed = "ログインを確かめられませんでした。最初からやり直してください。";
    reauth_title = "本人の確認";
    reauth_lede =
      "この操作は、credential を使えるようにしたり、使える人を変えたりします。そのため、毎回、本人であることを確かめてから行います。";
    reauth_password = "あなたのパスワード";
    reauth_confirm = "確認する";
    reauth_with = Printf.sprintf "%s で確認する";
    reauth_wrong = "パスワードが違います。";
    reauth_expired = "操作は、期限が切れたか、もう済んでいます。済んでいなければ、もう一度送ってください。";
    reauth_no_way =
      "本人を確かめる方法がありません。パスワードでのログインが止められていて、アカウントはどの provider にも結びついていません。";
    reauth_other_user =
      Printf.sprintf "%s で別のアカウントにログインしました。何も変えていません。もう一度操作してください。";
    reauth_stale = Printf.sprintf "%s から、いまログインし直したことを確かめられませんでした。何も変えていません。";
    reauth_no_auth_time =
      Printf.sprintf
        "ログインした時刻を %s が返さないため、操作を確かめられません。何も変えていません。もう一度操作し、パスワードで確かめてください。";
    reauth_no_auth_time_no_password =
      Printf.sprintf
        "ログインした時刻を %s \
         が返さないため、操作を確かめられません。パスワードでのログインも止められています。何も変えていません。運用している人に、パスワードでログインできる設定で \
         keystile を一時的に起動し直してもらってください。";
    reauth_cross_site = "このフォームは keystile のページから送られていません。何も変えていません。";
    reauth_action = "操作";
    reauth_finish_lede =
      Printf.sprintf "%s で本人であることを確かめました。自分が送った操作か確かめて、「行う」を押してください。";
    reauth_do = "行う";
    not_linked =
      Printf.sprintf "この %s のアカウントは keystile のユーザーに結びついていません。オーナーに結びつけを頼んでください。";
    no_claim =
      Printf.sprintf
        "この %s のアカウントは keystile のユーザーに結びついておらず、ユーザーを作ってよいことを provider \
         が示していません。オーナーに追加を頼んでください。";
    no_email =
      Printf.sprintf
        "ユーザーを作れませんでした。この %s のアカウントには、keystile \
         が保存できる確認済みのメールアドレスがありません。オーナーに追加を頼んでください。";
    email_taken =
      Printf.sprintf
        "ユーザーを作れませんでした。この %s \
         のアカウントのメールアドレスは、ほかのユーザーが使っています。オーナーに、アカウントをあなたのユーザーに結びつけるよう頼んでください。";
    continue = "続ける";
    vault = "Vault";
    new_vault = "新しい vault";
    no_vaults = "Vault はまだありません";
    no_vaults_hint = "vault には、credential と、それを使う service を入れます。";
    unmatched_hosts = "一致しないホスト";
    unmatched_hosts_label = "どの service にも一致しないホスト";
    policy_deny = "拒否する";
    policy_passthrough = "credential を付けずに通す";
    policy_deny_short = "拒否";
    policy_passthrough_short = "通す";
    services = "Service";
    credentials = "Credential";
    agents = "Agent";
    log = "ログ";
    basics = "基本";
    delete_vault = "Vault を削除";
    delete_vault_hint = "その credential、service、セッション、run トークンも削除します。";
    delete_this_vault = "この vault を削除";
    confirm_delete_vault =
      Printf.sprintf
        "vault %s を、その credential、service、セッション、run トークンとともに削除しますか？";
    service = "Service";
    add_service = "Service を追加";
    edit_service = Printf.sprintf "Service「%s」を編集";
    template = "テンプレートから";
    use_template = "入力する";
    template_filled =
      Printf.sprintf "%s のテンプレートで埋めました。ヘッダー名は provider の文書で確かめてください:";
    unknown_template = Printf.sprintf "%s という名前のテンプレートはありません。";
    unnamed_headers =
      Printf.sprintf "置き換え %s はヘッダーで置き換えます。「置き換えるヘッダー」にヘッダー名を書いてください。";
    unnamed_query_params =
      Printf.sprintf
        "置き換え %s は query で置き換えます。「置き換える query パラメーター」にパラメーター名を書いてください。";
    no_services = "Service はまだありません";
    no_services_hint = "service は、どのホストへのリクエストにどの credential を付けるかを決めます。";
    auth = "認証";
    auth_section = "認証";
    auth_bearer = "Bearer";
    auth_basic = "Basic";
    auth_api_key = "API キー";
    auth_headers = "カスタム";
    auth_none = "なし";
    no_auth = "認証なし";
    substitution_count = Printf.sprintf "置き換え %d つ";
    enable = "有効にする";
    disable = "無効にする";
    disabled = "無効";
    confirm_delete_service = Printf.sprintf "service %s を削除しますか？";
    host = "ホスト";
    host_hint = "と書くと、そのサブドメインに一致します。";
    port = "ポート";
    port_hint = "空か 443 なら HTTPS の 443 だけ。ほかのポートは平文の HTTP にも当たります。";
    path_prefix = "パスの接頭辞";
    path_hint = "空ならすべてのパス。文字の % は %25 と書く。";
    enabled = "有効";
    enabled_hint = "無効の間は 403 を返します。";
    credential = "Credential";
    username_credential = "ユーザー名の credential";
    password_credential = "パスワードの credential";
    no_keys = "この vault には credential がまだありません。";
    header = "ヘッダー";
    prefix = "接頭辞";
    headers = "ヘッダー";
    headers_hint = "1 行に 1 つ: 名前: {{ KEY }} を含む値。";
    none_hint = "このホストへのリクエストは、credential を付けずに通します。";
    substitutions = "置き換え";
    rules = "置き換えの決まり";
    rules_hint = "1 行に 1 つ: キー、プレースホルダー、場所（header、query、body。省くと header）。";
    for_example = "例:";
    substitution_headers = "置き換えるヘッダー";
    substitution_headers_hint = "カンマ区切り。レスポンスに値が返らないヘッダーだけを書きます。";
    substitution_query_params = "置き換える query パラメーター";
    substitution_query_params_hint = "カンマ区切り。大文字と小文字を区別します。";
    key = "キー";
    key_hint = "UPPER_SNAKE_CASE。同じキーでもう一度設定すると、値を置き換えます。";
    value = "値";
    value_hint = "暗号化して保存し、読み出せません。";
    updated = "更新日時";
    set_credential = "Credential を設定";
    no_credentials = "Credential はまだありません";
    no_credentials_hint = "service は credential をキーで選びます。値は読み出せません。";
    confirm_delete_credential = Printf.sprintf "credential %s を削除しますか？";
    kind = "種類";
    static_credential = "固定";
    add_oauth_credential = "OAuth credential を追加";
    oauth_lede = "access token の期限が近づくと、keystile が refresh token で更新します。";
    token_url = "Token URL";
    token_url_hint = "provider の token endpoint。HTTPS だけです。";
    client_id = "Client ID";
    token_auth = "Client の認証";
    token_auth_none = "なし（public client）";
    token_auth_basic = "Client secret を Authorization: Basic で送る";
    token_auth_post = "Client secret をフォームで送る";
    client_secret = "Client secret";
    client_secret_hint = "Basic かフォームで送るときだけ。暗号化して保存し、読み出せません。";
    scopes = "Scope";
    scopes_hint = "空白区切り。省略できます。";
    refresh_token = "Refresh token";
    refresh_token_hint =
      "確かめるため、その場で一度更新します。暗号化して保存し、読み出せません。新しいものでいつでも設定し直せます。";
    oauth_expires = "期限";
    oauth_no_expiry = "期限なし";
    oauth_stopped = Printf.sprintf "更新を止めています: %s";
    oauth_failing = Printf.sprintf "前回の更新に失敗しました: %s";
    set_again = "設定し直す";
    oauth_refresh_failed = Printf.sprintf "token endpoint が更新しませんでした: %s";
    connect_provider = "Provider につなぐ";
    connect_lede =
      "ブラウザが provider へ行って同意し、ここへ戻ります。そのあと keystile が token を受け取り、貼った \
       credential と同じように access token を更新します。";
    authorize_url = "Authorization URL";
    authorize_url_hint =
      "provider の authorization endpoint。HTTPS だけです。refresh token \
       を受け取るのに要るパラメーター（access_type=offline など）は URL に含めます。";
    redirect_url = "Redirect URL";
    redirect_url_hint = "provider で、この client に登録します。";
    connect = "つなぐ";
    connect_again = "つなぎ直す";
    connect_failed = "Credential をつなげませんでした";
    connect_no_flow = "期限が切れたか、もう使われたか、別のブラウザで始めた接続です。もう一度始めてください。";
    connect_state = "provider から戻った state が合いません。";
    connect_refused = Printf.sprintf "provider が断りました: %s";
    connect_exchange_failed =
      Printf.sprintf "token endpoint が token を返しませんでした: %s";
    connect_no_refresh_token =
      "provider が refresh token を返さなかったため、access token を更新できません。client と \
       authorization URL が refresh token（offline access）を求めているか確かめてください。";
    connect_gone = "その間に vault かユーザーが削除されました。";
    back_to_credentials = "Credential に戻る";
    agent = "Agent";
    session_label = "ラベル";
    give_access = "アクセスを与える";
    remove_access = "アクセスを外す";
    no_access = "アクセスできる agent はまだありません";
    no_access_hint = "アクセスを与えた agent だけが、この vault のセッションを持てます。";
    everyone_has_access = "すべての agent がアクセスできるか、agent がまだありません。";
    confirm_remove_access =
      (fun ~agent ~vault ->
        Printf.sprintf
          "agent %s から vault %s へのアクセスを外しますか？ この vault で使う run \
           トークンとセッションも失効し、アクセスを与え直しても戻りません。"
          agent vault);
    status = "ステータス";
    filter = "絞り込む";
    time = "時刻";
    request = "リクエスト";
    result = "結果";
    no_requests = "リクエストはまだありません。";
    new_agent = "新しい agent";
    no_agents = "Agent はまだありません";
    no_agents_hint = "agent は、アクセスできる vault のセッションを持ちます。";
    no_access_yet = "Vault の「アクセス」で追加します。";
    no_vaults_for_agent = "アクセスできる vault はまだありません";
    add_vault = "Vault を追加";
    add_agent = "Agent を追加";
    add_user = "ユーザーを追加";
    active_sessions = "有効なセッション";
    no_sessions = "有効なセッションはありません。";
    hours = "時間数";
    hours_hint = "5 分から 7 日まで。";
    create_session = "セッションを作成";
    session_length = "セッションの長さは 5 分から 7 日です。";
    session_created = "セッションを作りました";
    session_for =
      (fun ~agent ~vault ->
        Printf.sprintf "agent %s が vault %s で使うプロキシのセッションです。" agent vault);
    session_lede = "続けて、次のように設定します。";
    read_token_lede =
      "agent を起動するシェルで、この行だけを実行します。read がトークンを待つので、上のトークンを貼り付けて Enter \
       を押します。トークンは画面に出ず、シェルの履歴にも残りません。";
    proxy_off = "（プロキシは止めてあります）";
    ca_line = "CA 証明書を保存し、/path/to/keystile-ca.pem をその場所に置き換えます: ";
    confirm_revoke_session = "このセッションを失効させますか？";
    run_tokens = "run トークン";
    run_tokens_hint = "keystile run のためのトークンです。失効させると、それが作ったセッションも失効します。";
    no_run_tokens = "run トークンはありません。";
    create_run_token = "run トークンを作成";
    token_needs_name = "トークンには名前が要ります。";
    token_expiry_invalid = "期限は 1 以上の整数の日数で、西暦 9999 年までにしてください。期限なしにするには空にします。";
    run_token_created = Printf.sprintf "run トークン「%s」を作りました";
    run_token_lede = "keystile run に渡すトークンです。";
    run_agent = "Agent を動かす";
    run_agent_lede = "続けて、agent を起動します。";
    confirm_revoke_run_token =
      Printf.sprintf "run トークン %s と、それが作ったセッションを失効させますか？";
    agent_tokens = "Agent トークン";
    agent_tokens_hint =
      "サービスとして動く agent のためのトークンです。agent がアクセスできるすべての vault で使え、vault はプロキシの \
       URL で選びます。失効させるか、期限が切れるか、作った人がオーナーでなくなると使えなくなります。agent がアクセスを失った vault \
       では使えません。";
    no_agent_tokens = "Agent トークンはありません。";
    create_agent_token = "Agent トークンを作成";
    agent_token_created = Printf.sprintf "Agent トークン「%s」を作りました";
    agent_token_lede = "このトークンを agent の secret の置き場所に入れます。";
    agent_token_use_lede = "リクエストごとに、プロキシの URL の <vault> を vault の名前に置き換えます。";
    confirm_revoke_agent_token =
      Printf.sprintf "Agent トークン %s を失効させますか？ agent はすぐに止まります。";
    expires_in_days = Printf.sprintf "%d 日";
    via_agent_token = Printf.sprintf "agent トークン %s";
    created_by = Printf.sprintf "作成: %s";
    also_agent_tokens = Printf.sprintf "この人が作った agent トークン %d 件も失効します。";
    also_my_agent_tokens = Printf.sprintf "あなたが作った agent トークン %d 件も失効します。";
    also_link_urls = Printf.sprintf "この人が作った未使用の結びつけ URL（%d 件）も使えなくなります。";
    also_my_link_urls = Printf.sprintf "あなたが作った未使用の結びつけ URL（%d 件）も使えなくなります。";
    delete_agent = "Agent を削除";
    delete_agent_hint = "そのセッション、run トークン、agent トークンも使えなくなります。";
    delete_this_agent = "この agent を削除";
    confirm_delete_agent = Printf.sprintf "agent %s を、そのセッション、トークンとともに削除しますか？";
    users = "ユーザー";
    role_owner = "オーナー";
    role_member = "メンバー";
    role_no_access = "アクセスなし";
    instance_role = "ロール";
    instance_role_hint =
      "誰でも、参加している vault を見られます。メンバーは、vault と agent \
       も作れます。オーナーは、ユーザーと設定も管理でき、すべての vault の名前を見られます。";
    make_role = Printf.sprintf "ロールを%sに変える";
    delete_user = "ユーザーを削除";
    delete_user_hint = "この人のセッションとトークンも使えなくなります。";
    delete_this_user = "このユーザーを削除";
    not_allowed = "このページは、あなたのロールでは開けません。オーナーならロールを変えられます。";
    no_vaults_not_member = "オーナーか vault の管理者が、あなたを vault に加えられます。";
    no_vaults_member = "参加している vault はありません";
    confirm_demote =
      Printf.sprintf
        "%s からオーナーのロールを外しますか？ ユーザー、設定、ほかの人の vault と agent を管理できなくなります。";
    confirm_demote_self = "オーナーのロールを外しますか？ このページを開けなくなり、ロールを戻せるのはほかのオーナーだけです。";
    members = "メンバー";
    vault_role = "ロール";
    vault_role_admin = "管理者";
    vault_role_member = "メンバー";
    vault_role_proxy = "プロキシ";
    vault_role_hint =
      "プロキシは vault を見ることができ、アクセスのある agent のセッションと run \
       トークンを作れます。メンバーは、credential、service、アクセスも変えられます。管理者は、メンバーと vault \
       の設定も管理できます。";
    add_member = "メンバーを加える";
    no_members = "メンバーはまだいません";
    no_members_hint = "オーナーは、自分で参加するか、メンバーを加えられます。";
    confirm_remove_member =
      Printf.sprintf
        "%s を vault から外しますか？ この人がこの vault で作ったセッションと run トークンは失効します。";
    confirm_leave_vault =
      "vault から抜けますか？ あなたがこの vault で作ったセッションと run トークンは失効します。";
    confirm_vault_demote_self =
      "この vault の管理者のロールを外しますか？ メンバーと設定を管理できなくなり、ロールを戻せるのはほかの管理者かオーナーだけです。";
    remove_member = "vault から外す";
    join = "参加する";
    join_vault = "管理者として参加する";
    join_title = "この vault のメンバーではありません";
    join_hint = "オーナーでも、メンバーになるまで vault の中身は見えません。参加すると、この vault の管理者になります。";
    not_joined = "未参加";
    vault_not_allowed =
      "この vault でのあなたのロールでは、この操作はできません。vault の管理者ならロールを変えられます。";
    agent_not_managed =
      "この agent は管理できません。オーナーと、agent がアクセスできるすべての vault \
       でメンバーか管理者の人が管理できます。vault がなければ、keystile のメンバーも管理できます。";
    you = "あなた";
    cannot_delete_yourself = "自分は削除できません。ほかのオーナーなら削除できます。";
    confirm_delete_user = Printf.sprintf "ユーザー %s を削除しますか？";
    identities_head = Printf.sprintf "%s のアカウント";
    no_identities = "結びつけたアカウントはありません。";
    link_account = Printf.sprintf "%s のアカウントを結びつける";
    identity = "アカウント";
    last_login = "最後のログイン";
    unlink = "結びつけを外す";
    confirm_unlink =
      Printf.sprintf "%s の結びつけを外しますか？ このユーザーの Web UI のセッションは終わります。";
    confirm_unlink_mine =
      Printf.sprintf "%s の結びつけを外しますか？ ほかの Web UI のセッションは終わります。";
    create_link_url = "結びつけ URL を作成";
    link_url_created = Printf.sprintf "%s の結びつけ URL";
    link_url_lede =
      Printf.sprintf
        "24 時間、1 回だけ使えます。開いて %s でログインした人が、このユーザーに結びつきます。本人にだけ送ってください。";
    back_to_user = "ユーザーに戻る";
    unused_link_urls = "未使用の結びつけ URL";
    no_unused_link_urls = "未使用の結びつけ URL はありません。";
    count_unused_link_urls = Printf.sprintf "未使用の結びつけ URL %d 件";
    creator = "作成した人";
    confirm_revoke_link_url = Printf.sprintf "期限が %s の結びつけ URL を失効させますか？";
    link_url_gone = "この結びつけ URL は、もう使われたか、失効したか、期限が切れています。";
    link_title = "アカウントを結びつける";
    link_lede = Printf.sprintf "%s でログインすると、そのアカウントが keystile のユーザーに結びつきます。";
    link_code = "コード";
    link_code_hint = "結びつけ URL の # のあとの部分。";
    link_with = Printf.sprintf "%s で結びつける";
    link_url_invalid = "この結びつけ URL は使えません。オーナーに新しいものを頼んでください。";
    already_linked = Printf.sprintf "この %s のアカウントは、すでにユーザーに結びついています。";
    api_tokens = "API トークン";
    no_api_tokens = "API トークンはありません。";
    create_token = "トークンを作成";
    api_token_created = Printf.sprintf "API トークン「%s」を作りました";
    api_token_lede = "Web API、CLI、Terraform に渡すトークンです。";
    current_password_wrong = "今のパスワードが違います。";
    password_changed = "パスワードを変えました。ほかのセッションはログアウトしました。";
    link_urls_ended =
      Printf.sprintf "あなたが作った未使用の結びつけ URL（%d 件）も使えなくなりました。必要なら作り直して送ってください。";
    password_keeps_tokens =
      "パスワードを変えても、トークンはどれも使えるままです。漏れたおそれがあれば、下の一覧と agent のページで失効させてください。";
    confirm_revoke_token = Printf.sprintf "トークン %s を失効させますか？";
    settings = "設定";
    ca_certificate = "CA 証明書";
    ca_trust = "keystile run を使わずに動かす agent には、この証明書を信頼させます。";
    ca_download = "keystile-ca.pem をダウンロード";
    request_log = "リクエストのログ";
    keep_days = "残す日数";
    keep_rows = "vault ごとに残す行数";
    keep_rows_hint = "0 なら上限なし。";
    audit = "全体の変更の記録";
    audit_hint =
      "Web API と Web UI で行った変更を、誰がどの方法で行ったかと合わせて残します。credential やトークンの値は残しません。";
    activity = "この vault の変更";
    activity_hint = "この vault で行った変更と、誰がどの方法で行ったか。";
    no_audit = "記録された変更はありません。";
    audit_actor = "誰が";
    audit_action = "何を";
    audit_target = "対象";
    audit_show_refresh = "自動の更新も表示";
    audit_changes = "変更";
    older = "古いもの";
    audit_days_hint = "30 から 3650 日まで。";
    audit_days_range = "記録は 30 から 3650 日のあいだで残してください。";
    master_password = "マスターパスワード";
    master_password_hint =
      "変えるとデータ鍵を包み直します。credential は暗号化し直しません。変えたら、サーバーに渡しているファイルや \
       secret、環境変数も新しいものにしてください。そうしないと、次の起動がマスターパスワードの誤りで止まります。";
    current_master_password = "今のマスターパスワード";
    new_master_password = "新しいマスターパスワード";
    settings_whole_numbers = "どちらも 0 以上の整数にしてください。";
    master_password_changed = "マスターパスワードを変えました。";
    proposals = "申請";
    proposals_hint = "この vault の agent が設定を頼んだもの。メンバーが承認するまで何も変わりません。";
    no_proposals = "申請はありません。";
    proposal = "申請";
    proposal_status =
      (function
      | "pending" -> "未処理"
      | "approved" -> "承認済み"
      | "rejected" -> "却下"
      | "expired" -> "期限切れ"
      | s -> s);
    proposal_from = Printf.sprintf "agent %s から";
    proposed_at = "送信";
    decided_by = "決めた人";
    reason = "理由";
    written_by_agent = "agent が書いた文です。keystile は確かめておらず、リンクにもしていません。";
    agent_message = "メッセージ";
    proposed_services = "service";
    proposed_credentials = "作る credential";
    new_service = "新規";
    changed_service = "変更";
    current = "今";
    after = "承認後";
    rule_host = "ホスト";
    rule_port = "ポート";
    rule_path = "パスの接頭辞";
    auth_kind = "認証";
    auth_details = "認証の設定";
    credential_keys = "credential";
    yes = "はい";
    no = "いいえ";
    any_port = "HTTPS の 443";
    slot_value = "値";
    slot_replaces = "このキーの credential はもうあります。入れた値で置き換えます。";
    how_to_obtain = "取り方";
    obtain_at = "取得先";
    warn_new_host =
      Printf.sprintf "%s を新しい宛先（host:port/path）に送ります（今使っている service: %s）。";
    warn_new_host_unused = Printf.sprintf "%s をここに送ります。今は使っている service がありません。";
    warn_covers = Printf.sprintf "%s より具体的な規則なので、そのリクエストの一部を引き受けます。";
    warn_moves = Printf.sprintf "service の宛先を %s から %s に変えます。";
    warn_without_auth = "ほかのホストを拒否する vault で、リクエストを credential なしで通します。";
    warn_sends_differently =
      Printf.sprintf "%s の送り方を変えます（認証の種類、ヘッダー、接頭辞、テンプレートのどれか）。";
    warn_opens_disabled = Printf.sprintf "%s を無効にして止めているリクエストを通します。";
    vault_takes_no_proposals = "この vault は今は申請を受け付けないので、承認できません。却下はできます。";
    reason_too_long = "理由が 500 文字を超えています。";
    confirm_warnings = "この service の警告を読みました。";
    approve = "承認する";
    reject = "却下する";
    reject_reason_hint = "省略できます。agent が読めます。";
    proposal_changed = "画面を開いたあとで vault か申請が変わりました。もう一度読んでから承認してください。";
    proposal_approved = "承認しました。service と credential を設定しました。";
    proposal_rejected = "却下しました。";
    confirm_all = "警告のある service は、すべてチェックを入れてください。";
    pending_count = Printf.sprintf "未処理 %d 件";
    take_proposals = "agent が service を申請できる";
    take_proposals_hint =
      "Terraform で管理する vault では切ってください。承認した申請は Terraform の state の外で service \
       を変えます。";
    slot_oauth_lede =
      "OAuth の credential です。承認すると provider の画面へ移り、つなぎます。URL と client は agent \
       が書いたものなので、ホストを確かめてください。入れるのは client secret（client にあれば）だけです。";
    warn_new_token_url =
      Printf.sprintf
        "この vault の OAuth の credential は、まだ token URL %s を使っていません。keystile \
         はここへ認可 code、client secret、refresh token を送ります（今と、更新のたび）。";
    warn_new_authorize_url =
      Printf.sprintf
        "この vault の OAuth の credential は、まだ %s の authorization URL \
         でつないだことがありません。そこでログインし、ログインしたアカウントとして credential が動きます。";
    slot_oauth_replaces =
      "このキーの固定の credential があります。つないだ OAuth の credential で置き換え、このキーを使う service \
       は新しい token を送ります。";
    approval_no_refresh_token =
      "provider が refresh token を返さなかったので、credential \
       を保てません。何も保存していません。申請を却下し、offline のアクセスを求める authorization URL（Google なら \
       access_type=offline と prompt=consent）で出し直すよう agent に頼んでください。";
    connect_or_approval_gone =
      "このつなぎ方か承認は期限が切れたか、もう使われました。今回は何も保存していません。申請を承認するなら vault \
       の申請タブから開き直し、credential をつなぐなら credential のページから始め直してください。";
    confirm_token_url = "2 つの URL のホストを確かめました。";
    connect_and_approve = "つないで承認する";
    approve_needs_public_url =
      "つなぐにはサーバーの --public-url が要ります。設定するまで、この申請は承認できません。";
    approval_finish_title = "承認を仕上げる";
    approval_finish_lede =
      Printf.sprintf
        "provider が %s のアクセスを許しました。まだ何も保存していません。承認すると、申請の credential と service \
         を保存します。";
    back_to_proposal = "申請に戻る";
    approval_no_flow = "この承認は期限が切れたか、使われたか、別のセッションで始まりました。もう一度承認してください。";
    approval_not_saved = "申請は承認されず、何も保存していません。";
    proposal_changed_at_provider =
      "provider の画面にいる間に vault か申請が変わりました。何も保存していません。もう一度読んでから承認してください。";
  }

let messages = function En -> en | Ja -> ja
