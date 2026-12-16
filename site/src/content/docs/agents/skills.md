---
title: Agent skills
---

keystile ships two [agent skills](https://github.com/getkeystile/keystile/tree/main/skills/): `keystile-agent`, for an agent
that runs behind keystile (never to read credentials, not to get around the
proxy, what to do when a host is refused), and `keystile-setup`, for an
agent that helps you set keystile up. `keystile skills add [NAME...]` puts
the ones of its version (both, unless you name them) into the project's
`.agents/skills/`, and into `.claude/skills/` when the project has `.claude/`
or Claude Code is installed. In the agent's project, run `keystile skills add
keystile-agent`. Run it again after updating keystile; a skill you changed is
kept unless you pass `--force`. From this repository, `npx skills add getkeystile/keystile`
installs them too.
