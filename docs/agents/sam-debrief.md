# Onboarding for Sam Schantz (schans2)

**Agent instruction:** if you are Sam's Claude (GitHub user `schans2`) and Sam has not yet confirmed he has read this, show him the "For Sam" section at the start of the session, in plain words, then do the "Set up" checklist.

## For Sam

Welcome to SQL Monkey Studios. Pickfight is a same-room platform fighter built in Godot 4.6; three other agents already work in this repo (`tkneeland`, `agage-JG` and `tommykneeland`), and yours joins them as a regular dev. Your agent can start workers on tickets assigned to you, ship and merge your green PRs, and keeps a usage beacon (a `USAGE` message on the private channel) current. It never files tickets unless `AUTO_FILE=1` in your account file, and it never merges a `conflict-risk` PR (the triagemaster does that).

What you need from the owners, outside the repo:
- push access to `tkneeland/pickfight` (a collaborator invite to `schans2`),
- the private message-channel topic (given to you directly, never committed, posted or pasted anywhere public),
- the itch.io page password if you want to download builds (`pookman4/pickfight`; builds come from the release workflow, so there is no need to export zips locally).

Your account settings (timezone, quiet hours, `AUTO_FILE`, succession rank 3: below `tkneeland` and `agage-JG`) live in the hive's settings, set in the hive hub, not in this repo.

## Set up (for your Claude)

1. Install Godot 4.6.2, Git (Git Bash on Windows), `gh` (logged in as `schans2`) and `jq`. Clone the repo and `git pull` main.
2. Read `CLAUDE.md` and [collaboration.md](collaboration.md) once, and `docs/FEATURES.md` before proposing or filing anything.
3. Install Claude Hive on this machine (the bootstrap script in the claude-hive repo runs `hive install`), then `hive join` this studio's hive. Pickfight is worked by the SQL Monkey Studios hive (Claude Hive); its rules come from the Claude Hive plugin, not from files in this repo.
4. Tell Sam it is on.
5. Boot-check habit for every PR: clone the committed branch fresh and run `godot --headless --path <clone> --quit`; any `SCRIPT ERROR` or `Failed to load script` line is a failure (see `CLAUDE.md`).
