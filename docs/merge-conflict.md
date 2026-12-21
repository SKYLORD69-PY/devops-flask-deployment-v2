# Merge conflict: documentation

A **planned** conflict, created on purpose to practise resolving one.

## Why it happens

`feature/health-monitor` and `feature/ssh-firewall-hardening` were both branched from the same
`main` commit. Both extend the same places in `setup.sh` and `README.md`. After the first pull request
(`feature/health-monitor`) was merged, `main` had moved on, so the second branch could no longer be merged
automatically: Git cannot know in which order two additions to the same lines should go.

| File | Conflicting place | Branch A (`health-monitor`, merged first) | Branch B (`ssh-firewall-hardening`) |
|------|-------------------|--------------------------------------------|-------------------------------------|
| `setup.sh` | list of required files in `preflight()` | adds `scripts/health_check.sh ...` | adds `config/ssh/00-devops-hardening.conf` |
| `setup.sh` | new step functions before `verify_deployment()` | adds `install_monitoring()` | adds `configure_firewall()` and `harden_ssh()` |
| `setup.sh` | step list in `main()` | adds `install_monitoring` | adds `configure_firewall`, `harden_ssh` |
| `README.md` | "What is implemented" list | adds the *Monitoring* bullet | adds the *Hardening* bullet |

## How it was detected

Pull request 2 showed "This branch has conflicts that must be resolved". Locally:

```console
$ git checkout feature/ssh-firewall-hardening
$ git merge origin/main
Auto-merging README.md
CONFLICT (content): Merge conflict in README.md
Auto-merging setup.sh
CONFLICT (content): Merge conflict in setup.sh
Automatic merge failed; fix conflicts and then commit the result.
$ git status --short
UU README.md
UU setup.sh
```

## What the conflict looked like

`README.md` (one hunk):

```text
- Idempotent `setup.sh` with error handling and a setup log
<<<<<<< HEAD
- Hardening: SSH key-only login (password and root login disabled) and a `ufw` firewall that allows only 22, 80 and 443
=======
- Monitoring: cron runs `health_check.sh` every minute (disk, memory, CPU, `/health`) with timestamped WARN/CRIT logging
>>>>>>> main
```

`setup.sh`, call order in `main()`:

```text
    configure_nginx
<<<<<<< HEAD
    configure_firewall
    harden_ssh
=======
    install_monitoring
>>>>>>> main
    verify_deployment
```

`HEAD` is the branch being merged **into** (`feature/ssh-firewall-hardening`), the part after `=======` comes from `main`.

## Resolution

Neither side is wrong, both changes are wanted, so the resolution is "keep both", with care:

- **Required-files list**: the two lines each ended with `)`. Keeping both blindly would have produced a
  syntax error. The closing parenthesis was kept only on the last line.
- **Functions**: all three functions kept (`install_monitoring`, `configure_firewall`, `harden_ssh`). A closing `}` was
  shared by the two sides in the conflict hunk, so one had to be re-added between them.
- **Order in `main()`**: `install_monitoring`, `configure_firewall`, `harden_ssh`. Hardening SSH comes last because it
  is the one step that can lock an administrator out.
- **README**: both bullets kept.

After editing, the result was checked before committing:

```bash
grep -n -E '^(<<<<<<<|=======$|>>>>>>>)' setup.sh README.md   # no markers left
bash -n setup.sh && shellcheck setup.sh                      # still valid shell
git add setup.sh README.md
git commit -m "Merge main into feature/ssh-firewall-hardening"
git push
```

The pull request turned green ("This branch has no conflicts with the base branch") and was merged.

## Lessons

- Two people (or two branches) appending to the same list is the classic conflict. Merge `main` into the
  feature branch often to keep conflicts small.
- Never resolve mechanically: markers were removed **and** the result was linted, because "keep both" broke the
  array syntax at first glance.
- A conflict is resolved on the *feature branch* (merge `main` into it), never by editing `main` directly.
