---
title: Agent skills
---

keystile comes with two
[agent skills](https://github.com/getkeystile/keystile/tree/main/skills/):

- `keystile-agent` is for an agent that runs behind keystile. It tells the
  agent never to read credentials, not to get around the proxy, and what to
  do when a host is refused.
- `keystile-setup` is for an agent that helps you set keystile up.

## Add a skill to a project

In the agent's project, run:

```sh
keystile skills add keystile-agent
```

It prints a line for each file it writes, such as
`added     ./.agents/skills/keystile-agent/SKILL.md`. Without a name, it adds
both skills.

keystile writes the skills of its own version to `.agents/skills/`. It also
writes them to `.claude/skills/` when the project has `.claude/` or `claude`
is on the `PATH`.

## Update the skills

Run `keystile skills add` again after you update keystile. It keeps a skill
that you changed, unless you pass `--force`.

`npx skills add getkeystile/keystile` also installs the skills, from the
`main` branch of the repository. They may not match the version of your
keystile.
