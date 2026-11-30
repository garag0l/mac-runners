# mac-runners

Ephemeral self-hosted GitHub Actions runners on a Mac, in one shell script.

GitHub's hosted runners are small and their free minutes run out. An Apple Silicon Mac
is usually idle and much faster. `mac-runners` turns it into a pool of clean, throwaway
Linux arm64 runners:

- Each runner lives in a [colima](https://github.com/abiosoft/colima) Linux VM, in a
  container from GitHub's official image (`ghcr.io/actions/actions-runner`).
- Each one registers with `--ephemeral`, takes exactly one job, and is removed. A small
  supervisor starts a fresh one in its place, so nothing leaks from one job to the next.
- Registration tokens are fetched with the `gh` CLI when a runner starts. They expire
  in an hour and can only register a runner. No long-lived token is stored anywhere.
- `services:` containers (Postgres, Redis…) and Docker-based actions work: runners share
  the VM's Docker daemon and network, as on GitHub's own machines.

## Requirements

- macOS on Apple Silicon, with [Homebrew](https://brew.sh)
- `brew install colima docker gh`, then `gh auth login` as a user who administers the repository

## Quick start

```bash
# A VM just for runners (adjust to your Mac)
colima start runners --cpu 8 --memory 16 --disk 100 --vm-type vz

# Run 3 runners for a repository (foreground; Ctrl-C to stop)
RUNNER_REPO=you/your-repo RUNNER_SLOTS=3 ./runners.sh up

./runners.sh status   # slots and what GitHub sees
./runners.sh down     # stop and remove the registrations
```

Point workflows at the runners by label, ideally through a repository variable so you can
switch back to hosted runners by deleting it:

```yaml
jobs:
  test:
    runs-on: ${{ vars.RUNNER || 'ubuntu-latest' }}   # set RUNNER=mac-colima
```

```bash
gh variable set RUNNER --repo you/your-repo --body mac-colima
```

### Keep it running

`launchd/com.example.mac-runners.plist` is a template LaunchAgent: copy it to
`~/Library/LaunchAgents/`, edit the paths and repository, then
`launchctl load ~/Library/LaunchAgents/com.example.mac-runners.plist`. It starts the
supervisor at login and restarts it if it stops. Logs go to `~/Library/Logs/mac-runners.log`.

Keep `runners.sh` outside `~/Documents`, `~/Desktop` and `~/Downloads` (for example in
`~/.local/share/mac-runners/`). macOS privacy protection stops launchd jobs from reading those
folders, and the job fails with `Operation not permitted`.

## Settings

| Variable | Default | Meaning |
| --- | --- | --- |
| `RUNNER_REPO` | (required) | `owner/name` |
| `RUNNER_SLOTS` | `3` | runners kept waiting for jobs |
| `RUNNER_LABELS` | `self-hosted,linux,ARM64,mac-colima` | labels jobs can target |
| `COLIMA_PROFILE` | `runners` | colima VM to run in |
| `RUNNER_VERSION` | pinned in the script | `actions/runner` image tag |

## Workflow tips

- **Service ports.** Several jobs share one VM, so publish service ports without a fixed host
  port (`ports: [5432]`) and read it per step:
  `localhost:${{ job.services.postgres.ports['5432'] }}`. GitHub-hosted runners accept this too.
- **Timing-sensitive tests** see other jobs on the same CPUs. Compare wide size gaps
  (e.g. 10k vs 40k items against 8x) rather than narrow ones.
- **Architecture.** Runners are arm64 Linux. Most Node, Python and Go toolchains just work;
  x86-only binaries need emulation.

## Security

Only use self-hosted runners with **private repositories you control**. A job runs whatever
code is pushed, with access to the VM's Docker daemon. Never attach them to a public repository
where anyone can open a pull request.

## How it works

```
launchd ─▶ runners.sh up (supervisor, on the Mac)
             │  every 10 s: is slot N running?  no ─▶ gh api …/registration-token
             ▼
           colima VM ─▶ docker run --rm actions-runner  config.sh --ephemeral && run.sh
                                                        (one job, then exits)
```

## License

MIT
