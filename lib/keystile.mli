(** keystile: a credential-brokering proxy for AI agents.

    This library holds only the version and where its documents are. The parts
    of keystile are the libraries [keystile.core], [keystile.crypto],
    [keystile.store], [keystile.ca], [keystile.proxy], [keystile.web] and
    [keystile.server]; see "Components" in [site/src/content/docs/how-it-works/components.md]. *)

val version : string
(** The version of keystile. *)

val docs : string
(** The [docs/] directory at this version's tag on GitHub, ending in a slash.
    The binary links there, not to [main], so that its links keep working when
    the documents move. *)
