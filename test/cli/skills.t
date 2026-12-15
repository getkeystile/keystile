keystile skills add writes the skills that the binary carries into a
project. PATH is emptied so that a claude command on it does not matter.

  $ ks=$(command -v keystile)
  $ shipped=$PWD/../../skills
  $ mkdir project && cd project
  $ PATH=/nonexistent $ks skills add
  added     ./.agents/skills/keystile-agent/SKILL.md
  added     ./.agents/skills/keystile-setup/SKILL.md

The frontmatter records the version and a hash of the skill as shipped.

  $ head -5 .agents/skills/keystile-agent/SKILL.md | sed 's/sha256: .*/sha256: HASH/'
  ---
  metadata:
    keystile-version: 0.1.0
    keystile-sha256: HASH
  name: keystile-agent

With .claude/, the skills go there too. Running it again changes nothing
that is already there.

  $ mkdir .claude
  $ PATH=/nonexistent $ks skills add --json
  {"ok":true,"data":{"version":"0.1.0","directories":["./.agents/skills","./.claude/skills"],"skills":[{"name":"keystile-agent","path":"./.agents/skills/keystile-agent/SKILL.md","action":"unchanged"},{"name":"keystile-setup","path":"./.agents/skills/keystile-setup/SKILL.md","action":"unchanged"},{"name":"keystile-agent","path":"./.claude/skills/keystile-agent/SKILL.md","action":"added"},{"name":"keystile-setup","path":"./.claude/skills/keystile-setup/SKILL.md","action":"added"}]}}

A skill that another version wrote, and nobody changed, is replaced.

  $ sed -i.bak 's/keystile-version: .*/keystile-version: 0.0.0-old/' .claude/skills/keystile-agent/SKILL.md
  $ PATH=/nonexistent $ks skills add | grep -v unchanged
  updated   ./.claude/skills/keystile-agent/SKILL.md

A skill that a person changed is not replaced: the command writes nothing
and says so, unless --force is given.

  $ echo 'Also: ask before pushing.' >> .agents/skills/keystile-setup/SKILL.md
  $ rm .claude/skills/keystile-setup/SKILL.md
  $ PATH=/nonexistent $ks skills add --json
  {"ok":false,"error":{"code":"skill_modified","message":"changed since keystile wrote it, so not replaced: ./.agents/skills/keystile-setup/SKILL.md","hint":"keep your changes elsewhere, or overwrite them with --force"}}
  keystile: changed since keystile wrote it, so not replaced: ./.agents/skills/keystile-setup/SKILL.md; keep your changes elsewhere, or overwrite them with --force
  [1]
  $ tail -1 .agents/skills/keystile-setup/SKILL.md
  Also: ask before pushing.
  $ test -e .claude/skills/keystile-setup/SKILL.md
  [1]

  $ PATH=/nonexistent $ks skills add --force | grep -v unchanged
  updated   ./.agents/skills/keystile-setup/SKILL.md
  added     ./.claude/skills/keystile-setup/SKILL.md
  $ grep -c 'ask before pushing' .agents/skills/keystile-setup/SKILL.md
  0
  [1]

A file without keystile's hash counts as changed by a person.

  $ printf -- '---\nname: keystile-agent\n---\nMine.\n' > .agents/skills/keystile-agent/SKILL.md
  $ PATH=/nonexistent $ks skills add > /dev/null 2>&1
  [1]
  $ cat .agents/skills/keystile-agent/SKILL.md
  ---
  name: keystile-agent
  ---
  Mine.

A copy of the skill as the repository has it, without keystile's metadata,
is replaced.

  $ cp "$shipped/keystile-agent/SKILL.md" .agents/skills/keystile-agent/SKILL.md
  $ PATH=/nonexistent $ks skills add | grep -v unchanged
  updated   ./.agents/skills/keystile-agent/SKILL.md

Names choose the skills; an unknown one is a usage error.

  $ cd .. && mkdir one && cd one
  $ PATH=/nonexistent $ks skills add keystile-agent
  added     ./.agents/skills/keystile-agent/SKILL.md
  $ test -e .agents/skills/keystile-setup
  [1]
  $ PATH=/nonexistent $ks skills add nope --json
  {"ok":false,"error":{"code":"usage","message":"no such skill: nope","hint":"the skills are keystile-agent, keystile-setup"}}
  keystile: no such skill: nope; the skills are keystile-agent, keystile-setup
  [2]

A symbolic link below the project is not followed, and nothing is written.

  $ cd .. && mkdir linked && cd linked
  $ mkdir -p .agents/skills/keystile-agent
  $ ln -s ../../../../outside.md .agents/skills/keystile-agent/SKILL.md
  $ PATH=/nonexistent $ks skills add
  keystile: ./.agents/skills/keystile-agent/SKILL.md is a symbolic link: not followed
  [1]
  $ test -e ../outside.md
  [1]
  $ test -e .agents/skills/keystile-setup
  [1]
