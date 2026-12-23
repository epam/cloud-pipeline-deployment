# Agent skills

Skills for this repository, in the [Agent Skills](https://agentskills.io) open format. A skill is a
directory holding a `SKILL.md` — instructions an agent loads **on demand**, when a task matches its
`description`. `AGENTS.md` loads on every session instead; put facts and conventions there, and
multi-step procedures here.

`.agents/skills/` is the source of truth. Claude Code reads only `.claude/skills/`, which is a symlink
to this directory — so a new skill needs no linking step. The link is committed; if a checkout loses
it:

```bash
ln -s ../.agents/skills .claude/skills
.agents/skills/modifying-instructions/scripts/verify-instructions.sh   # checks it
```

Adding or editing any of this is itself covered by the `modifying-instructions` skill, which owns the
layout, the `SKILL.md` format, the `CLAUDE.md` twin, and which vendor enforces what.
