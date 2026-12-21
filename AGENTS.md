# AGENTS.md

## Before you call a change ready

Nothing runs on GitHub. `just check` runs every check this computer can, here.

- Say a change is ready to commit, push, review or merge only after `just check` printed `ready`, and say so with that line.
- It covers uncommitted files too. Commit all of what it checked: `just check passed` tells whether HEAD is covered, and `git push` refuses a commit that isn't.
- Repeat what it lists under "Not checked here" when your change touches it. That part is ready only after `just check` on the other computer.
- If a check fails and then passes on the same files, tell the user which one. Never push with `--no-verify`.
