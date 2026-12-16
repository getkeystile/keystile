---
title: Give the server the master password
sidebar:
  label: Giving the server the master password
---

The server reads the master password each time it starts. A wrong master
password stops the server. This page lists the ways to give it, and what to
do after you change it.

## Choose a way

Use one of these, best first:

1. A file readable only by keystile, with `--master-password-file`. With
   systemd, pass the file as a credential, as the
   [systemd unit](/keystile/deploy/systemd/) does. The service then reads a
   copy in memory, and the file itself stays readable by root only. To
   create the file, see
   [Create the master password file](/keystile/deploy/first-start/#create-the-master-password-file).
2. `KEYSTILE_MASTER_PASSWORD`. keystile empties the variable after reading
   it.
3. Standard input with `--password-stdin`, or the prompt, for a server that
   you start by hand.

If you give more than one, the server takes the first of these:
`--master-password-file`, `--password-stdin`, `KEYSTILE_MASTER_PASSWORD`,
the prompt.

## Change the master password

1. In the Web UI, change it under **Settings**, **Master password**.
2. Write the new master password where the server reads it: the file, the
   systemd credential, the container secret or the variable.

If you skip step 2, the next start of the server fails with
`keystile: wrong master password`. Agents cannot connect until you fix it.

Backups taken before the change still need the old master password.
