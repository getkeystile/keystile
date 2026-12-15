type instance = Owner | Member | No_access

let instances = [ Owner; Member; No_access ]

let string_of_instance = function
  | Owner -> "owner"
  | Member -> "member"
  | No_access -> "no-access"

let instance_of_string = function
  | "owner" -> Ok Owner
  | "member" -> Ok Member
  | "no-access" -> Ok No_access
  | s -> Error ("unknown instance role: " ^ s)

let rank = function Owner -> 2 | Member -> 1 | No_access -> 0
let instance_at_least need role = rank role >= rank need

type vault = Admin | Member | Proxy

let vaults = [ Admin; Member; Proxy ]

let string_of_vault = function
  | Admin -> "admin"
  | Member -> "member"
  | Proxy -> "proxy"

let vault_of_string = function
  | "admin" -> Ok Admin
  | "member" -> Ok Member
  | "proxy" -> Ok Proxy
  | s -> Error ("unknown vault role: " ^ s)

let vault_rank = function Admin -> 2 | Member -> 1 | Proxy -> 0
let vault_at_least need role = vault_rank role >= vault_rank need
