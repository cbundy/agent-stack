# agent-stack base image

`ghcr.io/cbundy/agent-stack/base` is a prebuilt agent dev environment: Node LTS, the agent
CLIs (Claude Code and codex), gh, git and uv (the Python bootstrapper) baked in, plus a fixed contract for where tool state
persists. The same image runs on the desktop (through a thin `devcontainer.json`) and on
the homelab (as a Kubernetes pod, a Coder workspace or a plain `docker run`), with no
devcontainer tooling needed at run time. A fixed mount point, `/shared`, takes an optional
NAS share for files exchanged with the PC. The image holds no secret, no server address and
nothing that belongs to one project: an image that needs more is built on it (see
[Extending the image](#extending-the-image)).

The commands, paths and settings keep the dev-system name (`dev-init`, `DEV_*`,
`/usr/local/share/dev-system`). The image began in cbundy/dev-system, and every image,
template and repo that runs it knows them by that name.

## What the image owns

1. A non-root user, `node` (UID/GID 1000), with passwordless sudo, home `/home/node` and
   `~/.local/bin` first on `PATH`.
2. The agent toolchain, installed at build time with nothing downloaded at container start:

   | Tool | Installed via | Updates |
   |---|---|---|
   | Node LTS + npm | base image (`mcr.microsoft.com/devcontainers/javascript-node:24-trixie`) | image rebuild |
   | Claude Code | Anthropic's native installer, as `node` | **auto-updates in the running container** |
   | codex | `npm i -g @openai/codex`, as `node` (npm prefix is node-owned) | `npm i -g` as `node`, or image rebuild |
   | uv (and `uvx`) | its install script, as `node` | `uv self update`, or image rebuild |
   | gh | official GitHub CLI apt repo | image rebuild |
   | agentsview | pinned release tarball, checksum-verified | bump `AGENTSVIEW_VERSION` in the Dockerfile |
   | coder | pinned release tarball, checksum-verified, at the Coder server's version (see "Coder CLI") | bump `CODER_VERSION` and both `CODER_SHA256_*` in the Dockerfile |
   | git | base image | image rebuild |

   Also `jq`, `ripgrep`, `shellcheck` (shell linting), `tmux` (Claude's Remote Control session runs in it), `tini`
   (PID 1), `less` and `openssh-client`. No systemd runs in the container, and `systemctl`
   says so and fails (the devcontainers base image's own stub reports success, which sent
   tools after a service that never starts - cbundy/dev-system#101). Every tool binary lives outside `/persist`, so a new image always
   brings fresh binaries.
3. The persistence contract (below).
4. The `/shared` mount point for NAS file sharing (below). The image defines it but
   mounts nothing there.
5. The `/workspaces` mount point for repo checkouts, and the first-start clone of the
   repo named by `DEV_REPO_URL` (see [Workspace and repo](#workspace-and-repo)).
6. `dev-init`, the idempotent start-up setup for state that cannot be baked in.
7. `dev-doctor`, a health check that reports missing auth or broken state loudly.
   `dev-prune-worktrees` removes stale Claude bridge worktrees (see
   [`dev-prune-worktrees`](#dev-prune-worktrees)).
8. `dev-login`, which starts the logins for you and brings the sign-in links to the
   container log, an optional login page and an optional push notification (see
   [First-run logins](#first-run-logins)).
9. Default devcontainer metadata (the `devcontainer.metadata` image label), so desktop use
   gets the shared gh and secrets volumes and `dev-init` automatically.
10. The `/run/secrets/dev-system` mount point (`DEV_SECRETS_DIR`) for secrets the runtime
    supplies read-only, such as the agentsview URL (see
    [Central session history](#central-session-history-agentsview)). The image itself
    never contains one.
11. An entrypoint that runs `dev-init` and, on headless runtimes, keeps Claude Code running
    with Remote Control (below).
12. Opt-in OpenTelemetry export for Claude Code and codex, on only when the runtime sets
    `OTEL_EXPORTER_OTLP_ENDPOINT` (see [Telemetry](#telemetry-opentelemetry-export)).

## What the image does not own

These belong to the consumer image or the runtime:

- Repo-specific tools (Terraform, Docker CLI, a full Python stack such as a pinned
  CPython, system libraries or a database client, and so on). Add them in the
  consumer's Dockerfile. The Python bootstrapper is in base, though: uv runs a Python
  repo's gates with no image of its own (see [Extending the image](#extending-the-image)).
- Secrets or credentials of any kind. The image is public.
- Where volumes come from (Docker named volume, k8s PVC, host bind, the NAS share). The
  image only defines the mount points.
- The checkout itself. The image carries at most the repo's URL (`DEV_REPO_URL`, set by
  CI in a consumer image) and clones it on first start; the checkout is work in progress
  and lives on the runtime's workspace volume, never in the image.
- Repo config (`CLAUDE.md`, `.claude/settings.json` and so on). It is
  committed in each repo.
- Docker-in-container, egress firewalling and IDE extensions.

## Persistence contract

All persistent tool state lives under `/persist`. Each directory exists in the image, owned
`1000:1000` with mode `0700`, and ships empty. Each tool is pointed at its directory by an
environment variable set in the image.

| Directory | Tool | How the tool finds it | What persists |
|---|---|---|---|
| `/persist/claude` | Claude Code | `CLAUDE_CONFIG_DIR` | login (`.credentials.json`, unless shared), account profile (`.claude.json`), settings, plugins, sessions |
| `/persist/claude-auth` | Claude Code | `CLAUDE_SECURESTORAGE_CONFIG_DIR`, set only by a runtime that opts in to a [shared Claude login](#sharing-one-claude-login) | the shared login only (`.credentials.json`, with MCP server logins) and the locks Claude takes around a token refresh; empty and unused otherwise |
| `/persist/codex` | codex | `CODEX_HOME` | login, `config.toml` |
| `/persist/gh` | GitHub CLI | `GH_CONFIG_DIR` | login (`hosts.yml`), config |
| `/persist/agentsview` | agentsview | `AGENTSVIEW_DATA_DIR` | installation ID (this machine's identity in the shared database), local session archive, `config.toml` |
| `/persist/dev-restart-self` | dev-restart-self | `DEV_RESTART_SELF_DIR` | the saved autostart schedule and the last restart request, so `--resume` can finish a restart; the `--fresh` one-shot marker. |

The same list is published as the image label
`dev.cbundy.persist=/persist/claude,/persist/claude-auth,/persist/codex,/persist/gh,/persist/agentsview,/persist/dev-restart-self`, so
runtimes and templates can read it. The list is defined once, as the `PERSIST_DIRS` build argument in
the `Dockerfile`; the image's build-time `install -d`, the label and `/usr/local/share/dev-system/persist-dirs`
(read by `dev-init` and `dev-doctor`) all come from it.

A directory added to the contract later still reaches **existing** volumes: on every start
`dev-init` creates each missing contract directory as `node:node` `0700` (a plain `mkdir`, then
`sudo -n install -d` for a root-owned `/persist` from an older volume). It never chowns a
directory that already exists, and only tightens a node-owned one that is looser than `0700`.
Where sudo is unavailable (Kubernetes with no-new-privileges) it warns once per directory with the
exact `sudo install -d -o 1000 -g 1000 -m 0700 <dir>` fix and still exits 0; `dev-doctor` reports
the same directory as a FAIL.

There is deliberately **no `VOLUME` instruction**: it would silently discard a child
image's changes under `/persist` and leave anonymous volumes behind. Mount points are
declared by this contract and the devcontainer metadata instead.

### What is shared and what is per repo

Only `/persist/gh` and, when a runtime opts in, `/persist/claude-auth` (the logins) can be
shared between repos. Every other directory is per repo (or per workspace): one volume each
for a repo's containers, never shared with another repo. Sharing those breaks:

| Directory | What breaks when two repos share it |
|---|---|
| `/persist/claude` | Session files are named by PID, and every container has its own PID namespace, so two Claudes can collide. Trust, onboarding and all history would be mixed across repos. |
| `/persist/codex` | Its SQLite state, `sessions/` and `history` would be mixed across repos. |
| `/persist/agentsview` | Its installation ID is the machine in the viewer, so it must follow the Claude and codex volumes (see [One machine per workspace](#one-machine-per-workspace)). |

By default the cost of per-repo state is one Claude login and one codex login per repo (or
workspace), kept after that. Several logins on one account are fine: each is its own grant,
like logging in on several machines. `CLAUDE_CODE_OAUTH_TOKEN` is shareable, but Remote
Control refuses it. gh is the exception: `hosts.yml` holds a token that is rarely
rewritten, and the whole directory is mounted, so sharing it is safe.

codex keeps its login next to the rest of its state (`$CODEX_HOME/auth.json`), with no
separate path setting, and its refresh guard works within one process only: two containers
refreshing at once can spend the same refresh token and leave one logged out. So codex
stays one login per repo (or workspace).

#### Sharing one Claude login

Claude's login can be shared on its own, as an opt-in per container. The runtime sets
`CLAUDE_SECURESTORAGE_CONFIG_DIR=/persist/claude-auth` and mounts one shared volume there.
That moves Claude's login, and nothing else, out of `CLAUDE_CONFIG_DIR`: `.credentials.json`
(the OAuth tokens, plus any MCP server logins) and the lock files Claude takes around
writing it and refreshing a token. Every Claude using the directory serialises its refreshes
on those locks and re-reads the file when another one has changed it, the way several
sessions on one machine share one login, so one container's refresh never logs the others
out. History, settings, plugins, trust and the Remote Control machine ID stay in
`CLAUDE_CONFIG_DIR`, per container; Claude fills in each container's account profile in
`.claude.json` from the shared login on first use. The variable is not in Claude Code's
public docs, so the image tests check that every build honours it. Sharing the whole
`/persist/claude` instead, or a symlink to a shared file, does not work: Claude refuses to
read a symlinked `.credentials.json`.

With the variable set, `dev-init` moves a login the container already has in
`/persist/claude` into `/persist/claude-auth` when that holds none yet, so the first
container to opt in seeds the shared login and the others use it. A container whose own
login predates a shared one keeps it in `/persist/claude`, unused, and uses it again if it
stops sharing. Without the variable nothing moves. Anyone who can open a sharing container
holds the shared login, and logging out (`claude auth logout`) in one logs out every one.

- **Coder** (the template is cbundy/dev-system's `coder/dev-system`): the workspace's
  [Claude login](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md#sharing-one-claude-login) choice.
- **Desktop**: in the repo's `devcontainer.json`, `"containerEnv": {"CLAUDE_SECURESTORAGE_CONFIG_DIR":
  "/persist/claude-auth"}` and the mount `{ "type": "volume", "source": "dev-system-claude-auth",
  "target": "/persist/claude-auth" }`; every repo with both shares one login per Docker host.
- **docker run, compose**: the same variable, plus `-v dev-system-claude-auth:/persist/claude-auth`.

#### Claude API-key mode

A workspace can run Claude on its own Anthropic API key instead of a claude.ai login. The
runtime sets two variables, never the key:

| Variable | Meaning |
|---|---|
| `DEV_CLAUDE_AUTH` | `api-key` turns the mode on. Unset keeps the claude.ai login. |
| `DEV_CLAUDE_API_KEY_FILE` | The file holding the key (first non-blank line), e.g. `/run/secrets/dev-system-workspace/anthropic-api-key`. |

`dev-init` sets `apiKeyHelper` in `$CLAUDE_CONFIG_DIR/settings.json` (Claude's user
settings, which every Claude in the workspace reads, sub-agents and `claude -p` included)
to `/usr/local/bin/dev-claude-api-key <file>`, keeping every other setting. That helper
prints the file's first non-blank line, so the key lives only in the file and in Claude's
memory: never an environment variable, an argument, a Terraform value or a log line.
Leaving the mode removes `apiKeyHelper` again, but only when it is that helper; a helper
you set yourself stays. `dev-login` does not run a claude.ai login in this mode (codex and
gh are unchanged), and `dev-doctor` prints the auth mode, fails when the file is missing,
empty or unreadable or `settings.json` lacks the helper, and notes that Remote Control is
off by design.

Remote Control rejects API keys, so there is none: Claude runs headless in the tmux
session `claude`. Reach it with `coder ssh <workspace>`, then `tmux attach -t claude`
(`docker exec -it <container> tmux attach -t claude` on a plain Docker host).

### How runtimes should mount it

- **Docker (desktop)**: one named volume per directory. `dev-system-gh` is shared by every
  repo and comes from the image's devcontainer metadata; the three per-repo ones (claude,
  codex, agentsview) come from the consumer's `devcontainer.json`, named after its `${devcontainerId}` (see
  [Extending the image](#extending-the-image)). A new named volume copies the image
  directory's ownership on first use, which is why the directories exist in the image
  owned by 1000.
- **Docker (headless: `docker run`, compose)**: the same split by hand - per-project volumes
  for claude, codex and agentsview, plus the shared `dev-system-gh`. See
  [First start, headless](#first-start-headless).
- **Kubernetes**: one PVC per workspace mounted at `/persist`, with
  `securityContext.fsGroup: 1000` so `node` can write to it. `dev-init` creates any missing
  subdirectory on first start. gh is per workspace too, unless the runtime supplies
  `GH_TOKEN` instead.
- **Coder**: see the [template's storage reference](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md#what-the-template-does)
  and its [gh](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md#sharing-one-gh-login) and
  [Claude](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md#sharing-one-claude-login) login sharing options.
- **Host bind mounts** work if the host directory is writable by UID 1000. Avoid binding a
  Windows-side directory (`${localEnv:USERPROFILE}`) under WSL: permissions and
  Unix sockets do not behave there (cbundy/dev-system#19). Use named volumes.

If a directory is not writable, `dev-init` prints a warning naming the fix and `dev-doctor`
fails that check. If it is writable but has no volume behind it (its state is lost with the
container), `dev-init` prints a `WARNING` at start-up naming each such directory and the
fix, and `dev-doctor` warns. Neither fails the start: a one-off `docker run IMAGE <cmd>`
has no volumes on purpose.

## Shared files (`/shared`)

`/shared` is the place for files that sit **beside** the code and should be reachable from
both the PC and the container: build artifacts, exported data, screenshots, handoff docs.
The image sets `DEV_SHARED_DIR=/shared` (also in the devcontainer metadata's
`containerEnv`), so scripts and agents use `$DEV_SHARED_DIR` instead of hard-coding the
path, and publishes it as the image label `dev.cbundy.shared=/shared` for runtimes and
templates. The directory exists in the image, owned `1000:1000` with mode `0755`, and
ships empty. As with `/persist`, there is no `VOLUME` instruction.

It is **not** for:

- **Repo checkouts.** git on SMB or NFS is slow, its locking is unreliable, and a repo
  reached over SMB and NFS at once can be corrupted. Keep the checkout on a local disk or
  volume.
- **Tool state.** That is `/persist`. Tools keep SQLite databases and Unix
  sockets there, and neither works reliably over NFS.

**Nothing is mounted by default.** The NAS address and export are site-specific, so the
consumer's config or the runtime supplies the mount. Unmounted, `/shared` is an empty
local directory, `dev-init` says nothing and `dev-doctor` reports
`/shared not mounted (optional)`. Mounted, `dev-doctor` reports
`/shared mounted and writable`; if `node` cannot write it, `dev-init` warns and
`dev-doctor` fails, both with the fix.

### NAS side

One dataset, exported over SMB for the PC and over NFS for containers. On the homelab
(cbundy/network#136) that is `ssd1/dev` on `nas2.buddycloud.net` (192.168.1.114):

- **SMB:** `\\nas2.buddycloud.net\dev`, mapped as a drive on the PC as the user `dev`.
- **NFS:** `/mnt/ssd1/dev`. Each repo has a plain directory, `/mnt/ssd1/dev/<repo-name>`,
  and its containers mount only that. Create the directory (from the mapped drive, say)
  before the first mount; an NFS mount of a missing path fails.

Ownership must work for UID 1000 in the container. nas2 squashes every NFS client to the
`dev` user and the `docker_users` group (TrueNAS: Mapall User / Mapall Group), so the
container's UID does not matter: every write lands as `dev:docker_users`, and the NAS does
the permission check. The alternative is a dataset owned by UID/GID 1000 (Linux exports:
`all_squash,anonuid=1000,anongid=1000`). Use the NAS's mixed permission mode for the
dataset (TrueNAS: NFSv4 ACLs and a Multi-protocol SMB share), so Windows ACLs and Unix
modes do not conflict and the PC does not cache a file a container is changing.

### Docker (desktop)

One NFS-backed named volume per repo:

```bash
docker volume create --driver local \
  --opt type=nfs --opt o=addr=192.168.1.114,rw,nfsvers=4 \
  --opt device=:/mnt/ssd1/dev/my-repo \
  nas-my-repo
```

Docker mounts the share when a container starts, not when the volume is created, so a
wrong address or path shows up only then. Mount it in the consumer's `devcontainer.json`:

```jsonc
{
  "image": "ghcr.io/cbundy/agent-stack/base:1",
  "mounts": ["source=nas-my-repo,target=/shared,type=volume,volume-nocopy"]
}
```

or with `docker run --mount type=volume,source=nas-my-repo,target=/shared,volume-nocopy`.
Keep `volume-nocopy`, which needs the string form of a `devcontainer.json` mount. Without
it, the first time Docker mounts an empty volume it copies the image's `/shared` into it,
ownership included, and on an export squashed to another user that `chown` is refused,
so the container does not start.

Docker Desktop on WSL mounts the share from its own VM, not from Windows or your WSL
distro, so the NAS must be reachable from there.

### Kubernetes / Coder

An NFS PersistentVolume (or a claim from the NFS CSI driver) with `ReadWriteMany`, mounted
at `/shared` with `subPath: <repo-name>`:

```yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: nas-dev
spec:
  capacity: { storage: 200Gi }
  accessModes: [ReadWriteMany]
  persistentVolumeReclaimPolicy: Retain
  mountOptions: [nfsvers=4]
  nfs: { server: 192.168.1.114, path: /mnt/ssd1/dev }
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nas-dev
spec:
  accessModes: [ReadWriteMany]
  storageClassName: ""
  volumeName: nas-dev
  resources: { requests: { storage: 200Gi } }
```

and in the pod spec (see the shape under "Entrypoint" below):

```yaml
      volumeMounts:
        - { name: shared, mountPath: /shared, subPath: my-repo }
  volumes:
    - name: shared
      persistentVolumeClaim: { claimName: nas-dev }
```

`fsGroup` does not change ownership on NFS; the NAS's squashing is what makes it writable.

### Usage

- Treat it as an exchange area: one side writes a file, the other reads it. Don't edit the
  same file from the PC and a container at the same time.
- Copy build artifacts in under a per-build directory, so builds never overwrite each
  other:

  ```bash
  dest="$DEV_SHARED_DIR/artifacts/$(git branch --show-current | tr / -)-$(git rev-parse --short HEAD)"
  mkdir -p "$dest" && cp -r dist/. "$dest/"
  ```

- File watchers do not fire on NFS for changes made elsewhere (the PC, another container).
  Poll, or re-run by hand.

## Workspace and repo

A headless container (Coder, compose, Kubernetes) starts with no checkout. The image
carries a hint instead, the repo's clone URL, and `dev-init` clones the repo into
persistent storage on the first start (cbundy/dev-system#77). The repo is never in the
image: the image is the toolchain and is replaced on every rebuild, while the checkout is
work in progress.

| Variable | Default | Effect |
|---|---|---|
| `DEV_REPO_URL` | empty: no clone | The repo's HTTPS clone URL. A consumer image built by CI gets it as a build argument (`${{ github.server_url }}/${{ github.repository }}.git`), so nobody types it. A runtime value (Coder's `repo_url` parameter, compose `environment:`) overrides the image's. Local and desktop builds leave it empty, since their checkout is bind-mounted. |
| `DEV_REPO_BRANCH` | the remote's default branch | The branch the clone checks out. Only the first clone uses it. |
| `DEV_WORKSPACE` | `/workspaces/<repo name>` when `DEV_REPO_URL` is set | Where the repo is cloned, and where `dev-init` and Claude run. `<repo name>` is the last part of the URL without `.git` (`my-repo` for `https://github.com/me/my-repo.git`). |
| `DEV_DEFAULT_PLUGINS` | empty: no default plugins | The Claude plugins every workspace gets, with or without a repo (see "Claude plugins" below): whitespace-separated `<plugin>@<marketplace>=<marketplace source>` entries, where the source is what `claude plugin marketplace add` takes (a GitHub `owner/repo`, optionally `#ref`, or a git URL). An image built on this one (`ENV DEV_DEFAULT_PLUGINS=...`) or the runtime's environment sets it; empty means no default plugins, while repo-enabled plugins still install. |
| `DEV_DEFAULT_PLUGIN_REFS_WIN` | unset (off) | `1` makes the ref in a `DEV_DEFAULT_PLUGINS` entry win over the ref a workspace repo's committed settings declare for the same marketplace location (see the pinning rule under "Claude plugins"), and makes `dev-doctor` fail on a missing default plugin or a marketplace installed at another ref. Runtime only, for a runtime that owns the plugin version. Anything but `1` leaves it off. |
| `DEV_PLUGIN_INSTALL_TIMEOUT` | `120` | Seconds `dev-init` may spend in all on installing the Claude plugins, the default ones and the repo's (see "Claude plugins" below). Once they are spent, the plugins not yet installed get one `WARNING`. |
| `DEV_CANDIDATE_PLUGIN_REF` | unset (no effect) | A ref (`[A-Za-z0-9._/-]+`, for example a release candidate tag such as `v0.28.0-rc.1`) that every `cbundy/dev-system` marketplace (the github repo or its https git URL) is wanted at, replacing both the repo's declared ref and the image's default. Runtime only, set by candidate Coder template versions; not a build argument. An invalid value logs one `WARNING` and is ignored. The ref goes through the same resolvability check as any pin (see "Claude plugins"). |

**Precedence.** The workspace is an explicit `DEV_WORKSPACE`, else
`/workspaces/<repo name>` from `DEV_REPO_URL`. Until that directory exists (a clone still
pending), and without either variable, it is the start directory, or `$HOME` if that is
`/`. The supervisor works it out again at every Claude start, so a repo cloned after
Claude started is used from Claude's next restart.

**What `dev-init` does**, on every start, after wiring git to gh's credentials:

- **Workspace missing, or an empty directory:**
  `git clone [--branch $DEV_REPO_BRANCH] $DEV_REPO_URL $DEV_WORKSPACE`, limited to 120s.
  git never prompts. A failure is logged with git's reason and the fix, and the container
  starts anyway.
- **Already a git repo** (an earlier start's clone, or a bind-mounted checkout):
  `git fetch --prune` only, best effort.
- **A non-empty directory that is not a repo:** a warning, and the directory is left alone.

**No automatic pull.** A pull or merge on start would sooner or later collide with
uncommitted work, local branches, a rebase in progress or agent worktrees. The fetch keeps
`origin/*` current; integrating it is up to you or the agent.

**Mount the workspace volume at `/workspaces`.** The directory exists in the image, owned
by `node`, so a new Docker named volume mounted there takes that ownership and `node` can
clone into it. A volume mounted at a path the image does not have, such as
`/workspaces/my-repo`, comes up owned by root instead. Each checkout is a directory below
the mount, so a volume root that is never empty (`lost+found` on ext4) does no harm. On
Kubernetes, `fsGroup: 1000` makes it writable, as for `/persist`. Desktop dev containers
bind-mount their checkout at `/workspaces/<folder>` as well.

**Credentials.** Use an HTTPS URL: both credential sources below answer only for HTTPS. An
`ssh://` or `git@host:path` URL gets a warning that it needs SSH keys in the container, and
is tried anyway.

| Runtime | Credential for a private repo |
|---|---|
| Coder | The agent's `GIT_ASKPASS` answers for github.com (GitHub external auth). `dev-init` runs from the agent's `startup_script` and inherits it, so the first start clones. |
| Docker with the shared `dev-system-gh` volume | gh's credential helper (`gh auth setup-git`, which `dev-init` redoes on every start). |
| The first container on a new host (no gh login yet) | None yet. The clone is tried anyway, since a public repo needs no credential. A private one fails with `Waiting for a GitHub login` in the log, and once gh's device login completes, `dev-login watch` (which the supervisor runs) runs `dev-init --repo` to clone it. After a login made any other way, run `dev-init --repo` yourself. |

`dev-init --repo` runs only the repo steps: git credentials, the clone or fetch, the Claude
plugins (below). `dev-init --plugins` runs only the Claude
plugins.

**Claude plugins.** `dev-init` installs two sets of Claude Code plugins, at user scope, so
they land in `/persist/claude` and stay across rebuilds:

- **The image's default plugins** (`DEV_DEFAULT_PLUGINS`, cbundy/dev-system#148): the
  agent base lists none. An image built on this one, or the runtime, lists the plugins
  every workspace gets, with a repo or without, so their skills and hooks are there in
  its first Claude session, with no manual step.
  **Pinning rule:** the install is pinned to
  the `#ref` its entry gives, and a repo's committed settings ref
  wins when it declares one - unless `DEV_DEFAULT_PLUGIN_REFS_WIN=1`,
  where an entry's `#ref` wins over the declared ref at the
  same location, for plugins the repo takes over too, so the runtime owns the plugin
  version there (an entry with no `#ref` never overrides; `DEV_CANDIDATE_PLUGIN_REF` still
  beats both). A repo that declares the marketplace with no ref, at the image
  default's exact location string, takes the image's pin (not main's HEAD). A GitHub
  `owner/repo` and its git URL are different strings; a declaration at another location
  keeps its own source without inheriting a ref. A plugin first installed from a matching
  no-ref marketplace moves up to the pin on the next start. `dev-init` removes and
  re-adds a marketplace whose ref moved, so a pin change takes effect on the next start. The
  removal uninstalls the marketplace's plugins, so every user-scope plugin installed from it
  beforehand, hand-installed ones included, is installed again
  at the new ref, then disabled again if it was disabled. A failed reinstall is one
  `WARNING` whose fix names the `claude plugin install` that restores it; a failed disable
  warns that the plugin is now enabled and names `claude plugin disable` as the fix.
  Removal clears saved plugin options and installs in every scope. Project-scope installs
  are not restored; plugins still wanted by the image or repo are installed at user scope.
  `marketplace update`, auto-update, `plugin install` and `plugin update` keep the old ref;
  adding the new ref while the old user-settings entry exists is refused because its
  source does not match. A pin move waits until the wanted ref
  exists on the marketplace's remote (checked with `git ls-remote`, inside the plugin step's
  deadline, never prompting). A pin to a tag that is not cut yet, or one that cannot be
  checked (network, auth, timeout), keeps the installed marketplace and plugins and logs
  one `WARNING`; the next start or `dev-init --plugins` moves it once the tag exists.
  A move is put off the same way while Claude's installed plugins cannot be listed, since the
  plugins to install again would be unknown.
  `dev-init` also prunes project-scope installs whose project directory no longer exists
  at an absolute path (a deleted worktree), even when no plugin is wanted: after the
  installs, on what is left of the step's deadline, it recreates the path as an empty
  directory, runs `claude plugin uninstall --scope project` there, and removes only what it created,
  never touching an existing path or pruning a relative path, logging one line with the
  count. Such an install never counts as installed. An image built on this one sets
  `ENV DEV_DEFAULT_PLUGINS=...` to list its plugins, in the same format; the
  runtime's environment overrides it.
- **The repo's plugins.** A repo can enable plugins in its committed
  `.claude/settings.json` (`enabledPlugins`, from marketplaces it declares under
  `extraKnownMarketplaces`). Claude itself installs them only from its interactive
  folder-trust prompt, which a headless session, or any session on a fresh
  `/persist/claude` volume, may never show (cbundy/dev-system#112). So `dev-init`
  installs each plugin set to `true` there.

A default plugin set to `true` in `enabledPlugins`
is installed once from the repo's declared marketplace source. Without
that declaration, it keeps the image's source. Set to `false`, the repo opts out and it
is not requested by `dev-init`; this does not uninstall an existing copy or prevent its
restoration after a marketplace move. Repo plugins go first, so a marketplace both name
is added from the repo's source when Claude does not already know it.

It is the last step of a start, after the login page is up, since it needs the network and
can be slow while the plugins matter only once Claude starts (`dev-init --repo` runs it
right after the clone or fetch). For each wanted plugin Claude has not installed yet:

- the marketplace is added first (`claude plugin marketplace add`) if Claude does not know
  it: a default plugin's from the source `DEV_DEFAULT_PLUGINS` gives, a repo plugin's from
  its declared source, `github` (`repo`) or `git` (`url`), with the declared or inherited
  `#ref` under the pinning rule above. A repo plugin whose marketplace is unknown to Claude
  and has an unsupported or missing declaration gets a `WARNING` and is skipped;
- then `claude plugin install <plugin>@<marketplace>`. If that fails on a marketplace
  Claude already knew, it updates the marketplace and tries once more;
- each call is limited to 60s and runs outside the checkout, and the whole step to
  `DEV_PLUGIN_INSTALL_TIMEOUT` (120s): no call starts once that is spent, and no call runs
  past it, so a slow or unreachable network cannot use up a runtime's time limit for the
  start (Coder's is 300s). Once it is spent, one `WARNING` names the plugins not yet
  installed, with the fix `dev-init --plugins` and explicit install commands for any
  hand-installed plugins awaiting restoration;
- a failure is one `WARNING` line with the CLI's reason and a `Fix:` line, and the start
  carries on. No login is needed, only network access (and, for a private marketplace
  repo, git's credential).

A plugin already installed at an unchanged marketplace ref needs no network on later
starts. With no network at the first start, Claude starts without the
plugin and `dev-doctor` warns, naming the fix (`dev-init --plugins`, then a new Claude
session).

`dev-doctor` warns when the workspace's `origin` is not `DEV_REPO_URL` (a `.git` or a
trailing `/` does not count), when `DEV_REPO_URL` is set but nothing is cloned yet, and
when a headless container has neither a repo nor `DEV_REPO_URL`. In that last case Claude
runs in a bare directory: server mode cannot give each session a worktree, and the session
is not named after the repo. Desktop dev containers (`DEV_DESKTOP=1`, from the image
metadata) skip that check, since they open the checkout they bind-mount.

## Coder CLI

The `coder` CLI is installed at `/usr/local/bin/coder`, from the official release tarball
with its SHA-256 checked at build time. It is pinned to the Coder **server's** version, not
latest, so the CLI and the API agree. The pin does not make `--parameter` change an
existing workspace's parameters: it does not on a matching server either (see "Changing a
parameter on an existing workspace" in cbundy/dev-system's
[coder/dev-system/README.md](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md); use `dev-restart-self
--parameter`, cbundy/dev-system#268). Read the deployment's version with
`curl -s "${CODER_AGENT_URL%/}/api/v2/buildinfo"` and, when the server is upgraded, bump
`CODER_VERSION` and both `CODER_SHA256_*` ARGs in the Dockerfile (checksums are in the
release's `coder_<version>_checksums.txt`) in the same release.

Authentication is not baked in, so a workspace holds no login by default. A Coder
workspace can opt in (template parameter `coder_login`): the template mounts a token file
and sets `DEV_CODER_TOKEN_FILE`, and `dev-init` rebuilds the CLI's login from it on every
start (see "Coder CLI login (opt-in)" in cbundy/dev-system's
[coder/dev-system/README.md](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md#coder-cli-login-opt-in)).
For a workspace without it, the recommended way is, per shell or script:

```sh
export CODER_URL="${CODER_URL:-$CODER_AGENT_URL}"   # the deployment this workspace runs on
CODER_SESSION_TOKEN=$(cat "$DEV_SECRETS_DIR/coder-session-token")   # or a file on /persist
export CODER_SESSION_TOKEN
coder whoami
```

- Both variables are read by the CLI directly, so nothing is written to disk and no
  `coder login` is needed. `CODER_AGENT_URL` is set inside a Coder workspace; elsewhere set
  `CODER_URL` yourself.
- Keep the token in a file, never in the image, the template or a repo: in
  `$DEV_SECRETS_DIR` (the read-only secrets mount) when the runtime provides one, or in a
  mode-0600 file on a `/persist` volume so it survives a restart. Create it with
  `coder tokens create`, scoped and expiring as short as the work allows.
- `coder login` also works but stores the token in `~/.config/coderv2`, which is not on a
  volume, so it is lost when the workspace restarts. The opt-in `dev-init` login is written
  there too, and rebuilt on each start.
- The agent's own `CODER_AGENT_TOKEN` is not a user session and cannot run `coder`
  commands as you.
- Never run `coder restart`, `coder stop` or `coder update` on the workspace your session
  runs in: each stops it first, which kills the session that would start it again, and the
  workspace stays stopped. Use [`dev-restart-self`](#dev-restart-self).

## `dev-init`

`/usr/local/bin/dev-init` runs as `node` on every container start. On the desktop the
image metadata runs it as `postStartCommand`; everywhere else the image entrypoint runs it
(see below). With `DEV_REPO_URL` set it clones the repo itself (see
[Workspace and repo](#workspace-and-repo)). A checkout made some other way after the
container started needs `dev-init --repo` once it is there, so the repo's Claude plugins
are installed. It is idempotent and best-effort: it logs problems but always exits 0, so a
container never fails to start because of it.

1. Checks that each `/persist` directory exists and is writable, creating missing ones and
   printing the fix (`fsGroup: 1000` / `chown 1000:1000`) for unwritable ones. One
   `WARNING` names every directory with no volume behind it, whose state is lost on the
   next rebuild, with the fix for a devcontainer, `docker run` and Kubernetes. It shows in
   the post-start output and the container log.
   Then, with `DEV_CODER_TOKEN_FILE` set (the opt-in Coder CLI login), it writes the file's
   first line to the CLI's `session` file and the URL (`CODER_URL`, else `CODER_AGENT_URL`)
   to `url` in `${CODER_CONFIG_DIR:-~/.config/coderv2}` (directory 0700, files 0600), then
   logs the user `coder whoami` reports. A missing or empty file, no URL or no `coder`
   gives one `WARNING` and no login. Unset, it does nothing.
   Last, it runs `dev-restart-self --resume` (see [`dev-restart-self`](#dev-restart-self)),
   which can use the login: it restores what a scheduled restart saved and logs the last
   request; with nothing saved it does nothing.
2. Records Claude's `installMethod: native` in `.claude.json` if missing (`claude doctor`
   warns without it, because the config directory starts empty). Then it brings the Hindsight MCP
   server there and the Hindsight hooks in `settings.json` up to date (see
   [Hindsight memory](#hindsight-memory)).
3. Seeds `$CODEX_HOME/config.toml` with a top-level `sandbox_mode = "danger-full-access"`
   only if no top-level `sandbox_mode` is set. codex's bwrap sandbox cannot run inside
   these containers (cbundy/dev-system#19).
   With `OTEL_EXPORTER_OTLP_ENDPOINT` set, it also writes codex's `[otel]` table there
   (and removes it once the endpoint is unset), unless you have `otel` settings of your
   own (see [Telemetry](#telemetry-opentelemetry-export)).
4. (Unused. This step used to write the no-mistakes config; no-mistakes was removed from
   the image, and the other steps kept their numbers.)
5. If gh is logged in, runs `gh auth setup-git`. `~/.gitconfig` is not persisted, so this is
   redone on each start.
6. If `DEV_REPO_URL` is set, clones it into `$DEV_WORKSPACE` when that is missing or
   empty, or fetches when it is already a repo (see
   [Workspace and repo](#workspace-and-repo)).
7. (Unused. This step used to start the no-mistakes daemon; it was removed with step 4.)
8. If an agentsview URL is configured (the secret file
   `/run/secrets/dev-system/agentsview-pg-url`, or `AGENTSVIEW_PG_URL`), starts the
   agentsview session push (see
   [Central session history](#central-session-history-agentsview)). A secret file it
   cannot read gets a `WARNING`.
   With both `transcripts-url` and `transcripts-token` (or `TRANSCRIPTS_URL` and
   `TRANSCRIPTS_TOKEN`), starts the raw transcript archive push (see
   [Raw transcript archive](#raw-transcript-archive)); only one of them, or one it cannot
   read, gets a `WARNING`.
   Then it sources the start-up steps an image built on this one adds (`init.d`, see
   [Start-up steps and health checks of your own](#start-up-steps-and-health-checks-of-your-own)).
9. If `$DEV_SHARED_DIR` is mounted but not writable by `node`, warns with the fix. Not
   mounted is fine; it is optional.
10. If `DEV_LOGIN_PORT` is set, starts the login page in the background (see
    [First-run logins](#first-run-logins)).
11. Installs the Claude plugins that are not installed yet: the image's default ones
    (`DEV_DEFAULT_PLUGINS`, none unless an image built on this one or the runtime sets it) and
    the ones the workspace repo's `.claude/settings.json` enables, adding their
    marketplaces first (see "Claude plugins" in [Workspace and repo](#workspace-and-repo)).
    An invalid settings file or `DEV_DEFAULT_PLUGINS` entry, an unsupported marketplace
    source or a failed install is a `WARNING` with the fix. Last, and within `DEV_PLUGIN_INSTALL_TIMEOUT` (120s) in all, so it can
    never hold up the login page or the steps before it.
12. Runs `dev-doctor --warn-only`.

## `dev-doctor`

`/usr/local/bin/dev-doctor` prints one line per check, `OK` or `FAIL`, with a `fix:` hint
on every failure:

- in a Coder workspace (`CODER_WORKSPACE_ID` set), whether it could restart itself
  (`dev-restart-self --check`): `OK` naming the token source, or a `WARN` (never a failure)
  naming the `coder_login` workspace parameter and [Coder CLI](#coder-cli) when the token or
  URL is missing; nothing outside Coder;
- each `/persist` directory is writable, with a `WARN` (not a failure) when it is not on a
  volume, so its state is lost with the container;
- `/shared`: `mounted and writable`, `not mounted (optional)` (both OK), or a failure when
  it is mounted but not writable;
- Claude, codex and gh are logged in (`claude auth status`, `codex login status`,
  `gh auth status`), each with the hint `run: dev-login start` (or the login page, when
  `DEV_LOGIN_PORT` is set). A tool left out of `DEV_LOGIN_TOOLS` is not required to be;
  gh with `GH_TOKEN` set counts as logged in;
- gh's token has the `workflow` scope, which pushing a change under `.github/workflows/`
  needs: a `WARN` when it lacks it (fix: `dev-login start`, or
  `gh auth refresh -h github.com -s workflow`; for `GH_TOKEN`, give that token the scope).
  When the scopes cannot be read (offline, or a fine-grained token, which has none), an
  `INFO` line says so and nothing is prompted. In token mode (`DEV_GH_TOKEN_FILE`) this check
  is replaced by a read-only token access check: a classic token needs `repo` and `workflow`,
  a fine-grained one is probed for metadata, contents, issues, pull requests, actions and
  checks on the workspace repo, each missing piece a `FAIL` with the permission to grant
  (write access cannot be probed without writing, so it is an `INFO` line);
- git can read the workspace repo (not blocked by "dubious ownership");
- the workspace repo, each a `WARN`: with `DEV_REPO_URL` set, that it is cloned and its
  `origin` matches; headless without it, that Claude's workspace is a git repo (see
  [Workspace and repo](#workspace-and-repo));
- the Claude plugins the workspace repo's `.claude/settings.json` enables are installed,
  with a `WARN` (not a failure: Claude runs, without their skills) naming any that are
  missing and the fix `dev-init --repo`, or that the file is not valid JSON; and the
  image's default plugins (`DEV_DEFAULT_PLUGINS`) not disabled or supplied by the repo,
  with a `WARN` naming any that are missing and the fix (`dev-init --plugins`, or the
  `claude plugin marketplace add` and `install` commands by hand). Only run when some
  plugin is wanted;
- uv is on `PATH`;
- agentsview is on `PATH`; with no URL configured, a `WARN` that the session push is off
  and how to turn it on; with one, the central database is reachable and a push is running
  (in this container or another one sharing the volume). A secret file that exists but
  cannot be read fails. Anything agentsview prints there is masked (`postgres://***@...`).
- the checks an image built on this one adds (`doctor.d`, see
  [Start-up steps and health checks of your own](#start-up-steps-and-health-checks-of-your-own));
- stale bridge worktrees (see [`dev-prune-worktrees`](#dev-prune-worktrees)): a `WARN`
  with the count when some would be removed, `OK` when there are none, nothing when the
  workspace has no bridge worktrees;
- the Claude plugins: a `WARN` for a default plugin that is not installed and for a default marketplace installed at another ref than wanted (naming both refs; fix `dev-init --plugins`, then a new Claude session). With `DEV_DEFAULT_PLUGIN_REFS_WIN=1` both are a `FAIL`;
- an `INFO` line, never a failure, on telemetry export (see
  [Telemetry](#telemetry-opentelemetry-export)): off, or on with the endpoint, the protocol
  and whether it is reachable;
- a `WARN` (with the `fix: rebuild the container` line) for each `STALE` base image or per-repo
  image layer, so an out-of-date container is visible; and an `INFO` line, never a failure,
  summarising the rest of [`dev-version`](#dev-version) (tool and plugin drift).

It exits 1 if any check fails; `WARN` lines do not count. `dev-doctor --warn-only` prints
the same report and always exits 0.

## `dev-version`

`/usr/local/bin/dev-version` answers "is this environment current?" with one line per
component, `dev-version: OK|STALE|UNKNOWN <component> running=<x> latest=<y>`, and exits 1
if any line is `STALE`, 0 otherwise, 2 on bad usage:

- the base image: the stamp the build writes to `/usr/local/share/dev-system/image-release`
  (`KEY=VALUE` lines: `IMAGE`, `VERSION`, `REVISION`, `CREATED`,
  `AGENTSVIEW_VERSION`, `CODER_VERSION`, `HINDSIGHT_AGENTS_VERSION`, from the same build args as the OCI labels) is
  compared with the newest image published on GHCR (`base:<major>`, read through an
  anonymous pull token). `STALE` when the published `REVISION` differs: run
  `dev-restart-self` or rebuild the container;
- a per-repo image layer, if it stamped itself (below), compared the same way; without one,
  an `INFO image-layers none` line, which never affects the exit code;
- each default plugin (`DEV_DEFAULT_PLUGINS`), per scope, against the release its entry pins
  (`STALE` when installed below it) and the latest release of the plugin's repo. The fix
  is `dev-init --plugins`; if the repo explicitly pins an older ref, update that ref in
  `.claude/settings.json` first. A pin behind the latest release is noted on the base image
  line, since a newer image fixes it.
  With `DEV_CANDIDATE_PLUGIN_REF` set, the line shows `candidate=<ref>` instead, is never
  `STALE` because of it, and the pin note is left out. A project-scope install whose
  absolute project path no longer exists gets no line of its own; one `INFO` line counts them and says
  `dev-init --plugins` prunes them, and a plugin with no other install is `UNKNOWN` (not
  installed). With no default plugin, as in the agent base, there is one `UNKNOWN plugin`
  line instead;
- claude and codex (unpinned, refreshed by the weekly rebuild) against their
  latest upstream release on npm:
  `STALE` when upstream is newer. agentsview and coder are pinned by the image
  build, so their lines show the pin (`pinned=`) and the latest release but are never
  `STALE`.

It never hangs or fails for lack of a network: all lookups run in parallel, each limited to
3 seconds (`DEV_VERSION_LIMIT`), so the command ends in about 4 seconds even offline. A
lookup that fails, times out or has nothing to compare (no `gh` login, a local build with no
release stamp) is `UNKNOWN`. `dev-doctor` runs it under a hard 5 second timeout and prints
one `INFO` line (`versions: all current`, `versions: N stale (run dev-version)`, or the
unknown count) for plugin and tool drift, and a `WARN` for a stale image or image layer, so
`dev-init` shows the summary on every start.

**A missing base-image tool means the container is stale.** If
`dev-version` or another tool this README documents is "command not found" (or
`/usr/local/share/dev-system/image-release` is missing),
the container's image is older than the base image that ships it. Rebuild the container
(`dev-restart-self`, or Rebuild Container in a desktop dev container); do not install the
tool by hand, because the install is lost on the next rebuild and hides the real problem.
(`agentsview-push-loop` and `transcript-push-loop` are deliberately not on PATH; run them by
their path under `/usr/local/share/dev-system/`.)

### Machine-readable output and the version snapshot

- `dev-version --json` prints one JSON document instead of the lines:
  `{status, local, components[]}`, each component `{name, status, running, pinned, latest,
  note}` (`null` where unknown; `status` is the same `OK|STALE|UNKNOWN`). It reports every
  component above and adds running-only entries for `gh`, `node`, `jq` and `tmux`
  (`latest` null). Plain `dev-version` output and exit codes do not change.
- `dev-version --local` (with or without `--json`) makes no network call: no GHCR, `gh api` or
  npm lookup. It reports running and pinned versions, `latest` unknown.
- `dev-version --snapshot [FILE]` writes the `--local --json` document plus identity fields to
  `FILE` (default `${DEV_VERSIONS_FILE:-/tmp/dev-versions.json}`) atomically (temp file and
  `mv`). `dev-init` runs it at start, after the plugins install and after `dev-init --plugins`
  and `--repo`. Identity fields, `null` when the environment does not provide them:
  `device` (`DEV_MACHINE_NAME`), `base_image` (the base stamp `VERSION`), `dev_image` (the
  `VERSION` of the per-repo layer stamp in `image-release.d/`, e.g. `sha-<short>`),
  `template_version` (`DEV_CODER_TEMPLATE_VERSION`), `plugin_version` (the user-scope
  version of cbundy/dev-system's `fabriek` plugin, `null` without it), `role` (`DEV_ROLE`), `ring` (`DEV_RING`), `runtime` (`DEV_RUNTIME`,
  else `coder` when `CODER_AGENT_URL` is set) and `coder_workspace` (`DEV_CODER_WORKSPACE`).

A per-repo image built `FROM` the base stamps itself by writing the same `KEY=VALUE` file
(`IMAGE`, `VERSION`, `REVISION`, and optionally `TAG`, the tag to compare against, default
the major of `VERSION`) to `/usr/local/share/dev-system/image-release.d/<name>`, from its
own build args.

## `dev-restart-self`

Upgrades the Coder workspace your session runs in (a moved image tag such as `base:1`,
or a new template version) without the stop-then-start trap of `coder restart`: stopping
your own workspace kills the session before it can start the workspace again.

```sh
dev-restart-self              # default (alias --upgrade): one start build, no stop
dev-restart-self --restart    # scheduled restart; add --upgrade to also take the active template version
dev-restart-self --parameter remote_control_resume=false   # change a parameter (repeatable)
dev-restart-self --fresh      # the next start begins a new conversation, once
dev-restart-self --dry-run    # print each request (token redacted), send nothing; fails with no token
dev-restart-self --check      # could this workspace restart itself? credentials only, no request
dev-restart-self --resume     # dev-init runs this on every start
```

- **Default mode** reads the workspace, and only when its latest build is `start`/`running`
  sends one `POST /api/v2/workspaces/<id>/builds {"transition":"start","template_version_id":
  <active version>}`. The start build replaces the container. No stop is sent.
- **Fallback.** If Coder rejects that request (any 4xx), the helper prints the status and the
  server's message and falls back to restart mode with `--upgrade` by itself.
- **Restart mode** first saves the workspace's `autostart_schedule` and `automatic_updates`
  to `/persist/dev-restart-self/pending.json`, sets a one-off autostart
  (`CRON_TZ=UTC <m> <h> * * *`) `DEV_RESTART_SELF_DELAY_MIN` minutes ahead (default 3,
  minimum 2), with `--upgrade` sets `automatic_updates` to `always`, then stops the
  workspace. Coder starts it again at the scheduled time. It refuses before changing anything
  when the template has `allow_user_autostart: false`.
- **`--parameter name=value`** (repeatable) puts the values in the build's
  `rich_parameter_values`: the start build, or with `--restart` (and in the 4xx fallback) the
  stop build, whose values the autostarted build keeps. It then reads
  `/api/v2/workspacebuilds/<id>/parameters` back and exits non-zero naming any value that did
  not take. A `name` with no `=` is a usage error and sends nothing. This is the way to change
  a mutable parameter (`remote_control_resume`, `image`, ...) from inside the workspace:
  `coder start|restart|update --parameter` is silently ignored for an existing workspace
  (cbundy/dev-system#268; see cbundy/dev-system's [coder/dev-system/README.md](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md)).
  With `--restart` the read-back covers the stop build, since the session ends before the
  autostart.
- **`--fresh`** leaves the one-shot marker `/persist/dev-restart-self/fresh-conversation`
  (`$DEV_RESTART_SELF_DIR`). On the next start `dev-remote-control` (session mode) does not
  resume the last conversation, sends the startup prompt, and deletes the marker; a later
  restart resumes the new conversation again. `remote_control_resume` is never changed.
  Combines with `--upgrade`, `--restart` and `--parameter`. No marker is left when the
  request is refused or fails before the workspace is stopped. `--fresh` affects only the
  main conversation.
- **Live Remote Control sessions** are recorded (`dev-remote-sessions snapshot`) before the
  stop or start build is requested, and resumed after the restart by `dev-remote-control`
  (see [Restoring Remote Control sessions after a restart](#restoring-remote-control-sessions-after-a-restart)).
  A failing snapshot only warns.
- **Resume** (`--resume`, run by `dev-init`) reports the `last-request` record, restores the
  saved schedule (`null` when there was none) and `automatic_updates`, and deletes the marker.
  With no marker it does nothing. If the restore fails it keeps the marker and exits non-zero
  with a warning, so the one-off schedule never keeps firing daily without notice.
- **`--check`** resolves the workspace id, URL and token as a real run does, sends no request
  and writes nothing. Exit 0 prints `credentials found (token from env|secrets file|coder
  config)`; exit 1 prints the message the real run would die with (no workspace id, URL or
  token); exit 2 is a usage error (`--check` takes no other flag), which is also what an older
  image without `--check` returns. `--dry-run` likewise exits 1 with no token. `dev-doctor`
  runs `--check` inside a Coder workspace.
- **Credentials**: the token comes from `CODER_SESSION_TOKEN`, then
  `$DEV_SECRETS_DIR/coder-session-token`, then `${CODER_CONFIG_DIR:-~/.config/coderv2}/session`;
  the URL from `CODER_URL`, then `${CODER_CONFIG_DIR:-~/.config/coderv2}/url`, then
  `CODER_AGENT_URL` (see [Coder CLI](#coder-cli)). The token goes to `curl` through a config on
  stdin, never on a command line.

Outside a Coder workspace (no `CODER_WORKSPACE_ID`) it exits non-zero and makes no request.
The session ends when the restart begins and resumes afterwards, so check the scheduled-task
list before re-arming loops, and do not start the workspace by hand. Tested by
`images/base/test/dev-restart-self.test.sh` (part of `sh scripts/test.sh`, stubbed `curl`).

## `dev-prune-worktrees`

Server mode gives every session a worktree, `<workspace>/.claude/worktrees/bridge-*`, on a
local branch `worktree-bridge-*`, locked with the server's pid in the reason. A server that
stops leaves them behind and nothing removes them. `dev-prune-worktrees` classifies each one
and removes the stale ones:

- **in use**: locked by a process that is still alive. Claude Code writes the lock reason
  as `claude <a> <b> (pid <PID> start <START>)`, where START is the process's starttime
  (field 22 of `/proc/<PID>/stat`, in clock ticks since boot), or `claude <a> <b> (pid <PID>)`
  on older versions or when the start is unknown. With `pid N start S` the worktree is in use
  only if pid N is alive and its starttime equals S exactly; a live pid with a different
  starttime was recycled, so the worktree is orphaned. With only `pid N`, a live pid counts if
  that process started no later than the lock was taken (the `locked` file's mtime, compared
  with the process start time from `/proc`, plus 5 s of slack). A lock whose reason names no
  pid cannot be proven dead, so it counts as in use. Never touched, whatever its age.
- **orphaned**: unlocked, or locked by a dead or recycled pid.
- **held** (an orphaned one that is kept): the working directory of a live Claude session
  (a record in `$CLAUDE_CONFIG_DIR/sessions/` whose pid and start time still match), or of a
  session `dev-remote-sessions` is about to restore after a restart. A session resumed in a
  bridge worktree does not hold the old pid lock, so this is what keeps its worktree. Kept
  whatever its age.
- **unsafe** (an orphaned one that is kept): uncommitted or untracked changes, or commits on
  no remote branch. A squash-merged branch's commits are on no remote branch, so HEAD also
  counts as pushed when GitHub reports it as the head of a merged pull request
  (`gh api repos/{owner}/{repo}/commits/<sha>/pulls`). With `gh` missing, logged out or
  offline that lookup finds nothing and the worktree stays unsafe.
- **idle**: the age of the newest of the worktree's HEAD, index and reflog and every file in
  it.

```sh
dev-prune-worktrees                 # dry run: a table of every worktree, then what --delete would remove
dev-prune-worktrees --delete        # remove orphaned + safe + idle >= 72h
dev-prune-worktrees --delete --older-than 12h   # 90m, 12h, 3d, or bare hours; 0 ignores idleness
```

`--delete` unlocks, runs `git worktree remove` (never `--force`), deletes the local
`worktree-bridge-*` branch and runs `git worktree prune`; everything it skips is logged with
the reason. `dev-remote-control` runs it with `--delete` before every start in server mode,
so a stop and start cleans up over time, and `dev-doctor` warns with the count of stale
ones. The workspace is the one `dev-init` uses (`--workspace DIR` overrides it).
Sessions the live server can still resume stay until that server stops; after the next
restart they are orphaned, and the 72 hour rule applies unless a live session or pending
restore holds them. Tested by
`images/base/test/dev-prune-worktrees.test.sh` (part of `sh scripts/test.sh`).

## Entrypoint: Claude Code with Remote Control

The image `ENTRYPOINT` is `tini -- dev-entrypoint`, and the default `CMD` is
`dev-remote-control`. A container started without a command comes up with Claude Code
running and Remote Control enabled, so you can drive it from claude.ai or the Claude app
without exec-ing in.

What starts where:

| Runtime | Default | Opt in / out |
|---|---|---|
| `docker run IMAGE`, a Kubernetes pod, a Coder workspace | Claude with Remote Control | `DEV_REMOTE_CONTROL=0` to keep the container up without it |
| Desktop dev container (VS Code, devcontainer CLI) | nothing | `"containerEnv": { "DEV_REMOTE_CONTROL": "1" }` |
| `docker run IMAGE <command>`, a pod with `args:` | `dev-init`, then the command | - |

**`dev-entrypoint`** runs `dev-init` (best-effort, limited to 300s, which leaves room for a first clone, report on stderr) in
the workspace, then runs the command as a child. With a command, that command runs instead of
Claude, in its own working directory, with its stdout untouched and its exit status
passed through, so `docker run --rm IMAGE dev-doctor` and CI steps work as before. Run as
root (`--user root`), it skips `dev-init`, so nothing root-owned lands in `/persist`.
`tini` as PID 1 forwards `docker stop` / pod deletion to `dev-entrypoint` at once and reaps
orphaned processes. `dev-entrypoint` forwards TERM, INT and HUP to the command, waits for it to exit,
runs the stop drop-ins (`stop.d`, each bounded by 10s, output on stderr; skipped as root) and
passes the command's exit status through (128+N when a signal killed it), so containers stop in
well under a second instead of hitting the 10s kill timeout.

**`dev-remote-control`** is the supervisor:

1. **Starts the logins and waits for Claude's.** It runs `dev-login watch` in the
   background (see [First-run logins](#first-run-logins) for required tools and sign-in
   links). Remote Control needs a claude.ai
   subscription login, so while `claude auth status` reports none, it logs
   `Claude is not logged in - open the sign-in link dev-login logs (or the login page), then paste the code: docker exec -it <container> dev-login <code>`
   (see [First-run logins](#first-run-logins) for runtime-specific command hints; when `DEV_LOGIN_PAGE_URL` is set the line names that URL) once, then every 10 checks (5 minutes),
   checking every 30s. It starts Claude as soon as the login appears; no restart needed.
   A login by an API key in the environment or `CLAUDE_CODE_OAUTH_TOKEN` gets its own
   message, since Remote Control rejects both, and `dev-login` leaves it alone. The
   supervised API-key mode below is the exception: there the supervisor starts Claude
   without Remote Control.
   **API-key mode** (`DEV_CLAUDE_AUTH=api-key`, see
   [Claude API-key mode](#claude-api-key-mode)): it waits for the key file instead
   (`Claude API-key mode: <file> is missing, empty or unreadable - provision it on the Docker host (...); Claude starts as soon as it is readable`,
   once, then every 10 checks), then starts interactive Claude headless in the tmux
   session `claude` without `--remote-control`, and logs
   `started Claude headless on the API key (no Remote Control) in <dir> - attach: ...`.
   Session-mode resume, the fresh marker, the first prompt and skip-permissions behave as
   usual, `server` mode falls back to this same session, and no Remote Control sessions
   are snapshotted or restored.
2. **Pre-answers the start-up dialogs**: it marks the workspace as trusted
   (`projects[<dir>].hasTrustDialogAccepted` in `$CLAUDE_CONFIG_DIR/.claude.json`),
   Remote Control as accepted (`remoteDialogSeen`), the one-time "Try the new fullscreen
   renderer?" prompt as seen (`fullscreenUpsellSeenCount` raised to at least 3, a higher
   value is kept), and onboarding as done. An unattended
   Claude otherwise sits at the folder trust dialog, which comes before anything else, or
   at the one-time "Enable Remote Control? (y/n)" prompt, which `claude remote-control`
   shows on a fresh config (cbundy/dev-system#88). Enabling `DEV_REMOTE_CONTROL` (the
   headless default) is the consent to Remote Control, so the supervisor answers it for
   you. Existing unrelated values are preserved.
3. **Runs Claude with Remote Control** in the tmux session `claude`, in the workspace,
   in one of two modes (`DEV_REMOTE_CONTROL_MODE`):
   - `session` (default): `claude --remote-control <name>`, the interactive Claude. The
     session you attach to locally is the same one claude.ai shows.
   - `server`: `claude remote-control --name <name> --spawn worktree`. The container
     shows up as an environment in claude.ai / the Claude app; each session you start
     there runs its own Claude in its own git worktree of the workspace. Attaching to
     tmux shows only the server, not a conversation. Worktree mode needs the workspace
     to be a git repository; if it is not, the sessions share the workspace instead
     (`--spawn same-dir`, with a warning in the log). Claude pre-creates one session in
     the workspace itself; only the sessions started after it get a worktree. Observed
     with Claude Code 2.1.289 (cbundy/dev-system#86):
     - A session's worktree (`.claude/worktrees/bridge-<session id>`, locked while in
       use) starts from the remote's default branch (`origin/main`), not from the
       workspace's checked-out `HEAD`. A session does not see commits that exist only
       in the local checkout; push them first if it needs them.
     - Ending or deleting a session in claude.ai removes its worktree and branch.
       Sessions still open when the container stops keep theirs (locked, so they can be
       resumed). For restart recovery, see
       [Restoring Remote Control sessions after a restart](#restoring-remote-control-sessions-after-a-restart);
       worktree retention and cleanup are described under [`dev-prune-worktrees`](#dev-prune-worktrees).
     - Besides the open sessions, the server keeps one spare session process running,
       ready for the next session.
   In `session` mode the supervisor also decides, at every start, whether to **resume**
   the workspace's last conversation (`DEV_REMOTE_CONTROL_RESUME=1`, see
   [Resuming the conversation](#resuming-the-conversation)) or start a fresh one, and
   adds that branch's first message (`DEV_REMOTE_CONTROL_PROMPT` /
   `DEV_REMOTE_CONTROL_RESUME_PROMPT`) as the last argument. The log says which branch it
   took: `resuming the last conversation (<id>) in <dir>` or
   `starting a fresh conversation`.
4. **Restarts Claude when it exits** (a crash, `/exit`, a restart after an update) with a
   backoff of 5s, doubling to at most 5 minutes, reset once Claude has run for 10 minutes.
   Each start runs `claude` from `PATH`, so a version Claude's auto-updater installed is
   picked up on the next restart.
5. **Stops Claude on SIGTERM**, giving it a few seconds to end its session, then exits 0.

Headless, the supervisor logs to the container log (`docker logs`, `kubectl logs`).

| Variable | Default | Effect |
|---|---|---|
| `DEV_REMOTE_CONTROL` | `1` headless, `0` on the desktop | `0`: start nothing; the container stays up for `docker exec` / `kubectl exec`. On the desktop, `1` starts it. |
| `DEV_REMOTE_CONTROL_MODE` | `session` | `server` runs `claude remote-control` (many sessions, one worktree each) instead of one interactive session. See step 3 above. |
| `DEV_REMOTE_CONTROL_NAME` | the workspace's repo name | The session name in claude.ai (the environment name in `server` mode). By default the repo name from the workspace's `origin` URL (`dev-system` for `github.com/cbundy/dev-system`), else the name of its git top-level directory, else (no git repo) the repo name in `DEV_REPO_URL`, else the hostname: the container ID under Docker unless you pass `--hostname`, the pod name on Kubernetes. Worked out at every Claude start. |
| `DEV_REMOTE_CONTROL_NAME_FORMAT` | unset | `session` mode, when `DEV_REMOTE_CONTROL_NAME` is not set: the session name, with `{name}` replaced by the default name above, e.g. `🔄 {name} orchestrator` gives `🔄 dev-system orchestrator`. Emoji, spaces and `&` pass through as they are. |
| `DEV_REMOTE_CONTROL_RESUME` | `0` | `session` mode: `1` resumes the workspace's last conversation on every start, when there is one. See [Resuming the conversation](#resuming-the-conversation). |
| `DEV_REMOTE_CONTROL_PROMPT` | unset | `session` mode: the first message of a fresh conversation, e.g. a plugin skill such as `/<plugin>:<skill>`. Not sent when a conversation is resumed. |
| `DEV_REMOTE_CONTROL_RESUME_PROMPT` | unset | `session` mode: the message sent when a conversation is resumed, e.g. to re-arm a loop that did not survive the restart. |
| `DEV_REMOTE_CONTROL_RESTORE_HOURS` | `24` | After a container restart, the other Remote Control sessions that were live at the restart and last seen live within this many hours are resumed, however long they sat idle. `0` turns it off. See [Restoring Remote Control sessions after a restart](#restoring-remote-control-sessions-after-a-restart). |
| `DEV_REMOTE_CONTROL_SKIP_PERMISSIONS` | `0` | `1` runs Claude with `--dangerously-skip-permissions` (and skips its one-time consent dialog); in `server` mode, with `--permission-mode bypassPermissions` for the sessions it spawns, and `bypassPermissionsModeAccepted` set in `.claude.json`, since `claude remote-control` takes no `--settings` to skip the dialog per run. Only for a container you are happy to let act unsupervised. |
| `DEV_REMOTE_CONTROL_PERMISSION_MODE` | `auto` | `server` mode: the permission mode (`--permission-mode`) of the sessions it spawns, and of a server-spawned session reattached after a restart. `acceptEdits`, `auto`, `dontAsk` or `plan`; `default` passes no mode, so Claude's own settings decide. An unknown value is logged and treated as `default`. `DEV_REMOTE_CONTROL_SKIP_PERMISSIONS=1` wins over it. `session` mode ignores it. |
| `DEV_REMOTE_CONTROL_POLL` | `30` | Seconds between login checks. |
| `DEV_CLAUDE_AUTH` | unset | `api-key` runs Claude on the key in `DEV_CLAUDE_API_KEY_FILE` through `apiKeyHelper`, headless in tmux, with no Remote Control. See [Claude API-key mode](#claude-api-key-mode). |
| `DEV_CLAUDE_API_KEY_FILE` | unset | The file holding the Anthropic API key in API-key mode. Only the path is ever set, never the key. |
| `DEV_WORKSPACE` | `/workspaces/<repo name>` with `DEV_REPO_URL` set, else the start directory, or `$HOME` if that is `/` | Where `dev-init` and Claude run (see [Workspace and repo](#workspace-and-repo)). Re-read at every Claude start, so a workspace cloned after start-up is used from the next restart. |

`server` mode ignores the four conversation settings (`_NAME_FORMAT`, `_RESUME`,
`_PROMPT`, `_RESUME_PROMPT`) and logs one line for each that is set.

#### Resuming the conversation

By default every Claude start in `session` mode is a new, empty conversation, so a
restart (a stop and start, a template update, a crash) shows up in claude.ai as a new
session. With `DEV_REMOTE_CONTROL_RESUME=1`, each start instead looks in the
workspace's Claude project directory, `$CLAUDE_CONFIG_DIR/projects/<dir>/`, where
`<dir>` is the workspace's physical path with every character other than a letter or
digit replaced by `-` (`/workspaces/my_repo.x` becomes `-workspaces-my-repo-x`). It
resumes the newest eligible transcript (`*.jsonl`) there that holds a user message, with
`claude --remote-control <name> --resume <session id>`. A transcript with nothing but
Remote Control bookkeeping (a start nobody wrote to) does not count. Sessions that are
running, planned for restore or recorded in the restore ledger are also excluded (see
[Restoring Remote Control sessions after a restart](#restoring-remote-control-sessions-after-a-restart)).
With nothing eligible to resume, Claude starts fresh, so a fresh volume does not loop on
the backoff.

The decision is made again at every start, a crash loop included: when an eligible
conversation exists, it resumes it and sends `DEV_REMOTE_CONTROL_RESUME_PROMPT` instead
of the startup prompt. A resumed session does not get back anything that lived
only in the old process, such as a `/loop` or a scheduled task, so use the resume prompt
to re-arm it.

Observed with Claude Code 2.1.289-2.1.292 (cbundy/dev-system#164):

- A positional prompt is delivered as the first message alongside `--remote-control`,
  including a built-in slash command (`/help`) and a plugin skill (`/<plugin>:<skill>`),
  and alongside `--resume` / `--continue`.
- A resumed session continues the same transcript (same session ID) and reattaches to
  the **same** claude.ai Remote Control session (same `bridgeSessionId` and session URL),
  with the full history.
- `--continue` resumes the newest transcript even when it is an empty start, which loses
  the real conversation and opens a new claude.ai session. That is why the supervisor
  picks the transcript itself and passes `--resume <session id>`.
- A name with an emoji and spaces is accepted by `--remote-control` and passes through
  tmux unchanged. How claude.ai and the Claude app show it was not checked.

The history lives in the config volume (`/persist`), so it survives a stop, restart and
image or template update, but not deleting the volume. Keep anything that must last in
files in the repo or on GitHub.

#### Restoring Remote Control sessions after a restart

`DEV_REMOTE_CONTROL_RESUME` brings back the one conversation the supervisor starts. The
other Remote Control sessions (started from claude.ai, or in `server` mode, each in its own
worktree) used to be lost: a container stop SIGKILLs whatever is still running, so those
sessions were gone from claude.ai until someone resumed them by hand. Claude Code keeps a
record of every running session in `$CLAUDE_CONFIG_DIR/sessions/<pid>.json` (session ID,
cwd, name, tmux target, `bridgeSessionId`, `procStart`) and deletes it on a graceful exit.
`dev-remote-sessions` uses these records:

- `dev-remote-control` records the live sessions (`dev-remote-sessions snapshot`) about
  every minute and on SIGTERM, and `dev-restart-self` does the same before it requests a
  stop or start build, so a session that ends gracefully is remembered too. Until this
  container start's restore has run, the previous snapshot is kept.
- Once per container start, after the main Claude has started, it brings each candidate
  back in its recorded cwd, marks the cwd as trusted, and sends it no message: it waits
  for you. Either way it returns as the same claude.ai session, with its full history.
  - A session a `server` mode server spawned (record `entrypoint` `sdk-cli`) is left to the
    server: it registers again on its prior environment, reconnects the sessions it lists
    itself and picks up the others when work arrives. A `claude remote-control --session-id`
    reattach would register on that same environment from the session's worktree, where its
    "already served" guard (which reads the bridge pointer of its own cwd) never fires, so it
    would poll the server's work, leave idle processes and tear the environment down when it
    ended. `restore` therefore only ledgers such a session and logs that it is left to the
    Remote Control server. Its worktree is kept as pending for
    `DEV_REMOTE_CONTROL_RESTORE_HOURS` after the restore.
  - Without a supervisor server (`session` mode) such a session is reattached with
    `claude remote-control --session-id cse_<id>` (its claude.ai session), with
    the server's own mode: `--permission-mode bypassPermissions` when
    `DEV_REMOTE_CONTROL_SKIP_PERMISSIONS=1`, else `DEV_REMOTE_CONTROL_PERMISSION_MODE`
    (default `auto`). Its history comes from claude.ai, so it needs no transcript, and one
    claude.ai session is reattached once even when the server ran it under several local
    session IDs. `claude --resume` would not do: such a transcript records neither the
    claude.ai session nor the permission mode, so it would open a new claude.ai session in
    the default mode.
  - Any other session is resumed with `claude --resume <session id> --remote-control
    <name>`, with the permission mode (`bypassPermissions` uses
    `--dangerously-skip-permissions --settings '{"skipDangerousModePermissionPrompt":true}'`),
    effort and model read from its transcript.
- They run in the tmux session `rc-restored`, one window per session (not in the
  supervisor's `claude` session): `tmux attach -t rc-restored`.
- Never restored: the supervisor's own sessions (including the Remote Control server
  process), sessions without a `bridgeSessionId`, non-interactive sessions, sessions with
  no transcript (other than server-spawned ones), and sessions last seen live more than
  `DEV_REMOTE_CONTROL_RESTORE_HOURS` ago (a session live at the restart counts as seen
  live then, however long it sat idle). A session that is already running is not
  started a second time: the log says whether its local conversation is open in a live
  session (two processes would write one transcript) or its claude.ai session is already
  online. The main conversation's selection rules are documented under
  [Resuming the conversation](#resuming-the-conversation). A session is restored once:
  every record considered goes in a ledger under
  `$DEV_RESTART_SELF_DIR/remote-sessions/`, so a session you later exit does not come back
  on the following restart. A failure restoring one session is logged and never delays
  the supervisor.
- `dev-prune-worktrees` keeps the worktree of a live session or of one pending restore.
- The supervisor's own sessions are told apart by process, not by tmux session: each
  snapshot records the session ID of the supervisor's Claude (or Remote Control server)
  process, the one in the first window of tmux session `claude`, and those IDs are never
  restored. Other sessions are restored even when their record names tmux session
  `claude` (another window there, or a session the server spawned). The first snapshot
  after each Claude start comes about 10 seconds in. On the first start before any
  snapshot has run (the first start of an image with this feature), session mode instead
  treats the stale records in tmux session `claude` as the supervisor's, so its last
  conversation is not restored and `DEV_REMOTE_CONTROL_RESUME` can resume it.

This relies on Claude Code's `sessions/*.json` format, which is not documented; unreadable
records are skipped with a log line.
Tests: `images/base/test/dev-remote-sessions.test.sh` (part of `sh scripts/test.sh`).

**Permissions.** In `server` mode, newly spawned sessions start in auto mode
(`DEV_REMOTE_CONTROL_PERMISSION_MODE`, default `auto`). The main Claude of `session` mode
uses its normal permission mode. `DEV_REMOTE_CONTROL_SKIP_PERMISSIONS=1` overrides both; for restored sessions, see the
[restoration rules above](#restoring-remote-control-sessions-after-a-restart). In a mode
that requires approvals, an unattended session **waits for you to approve** each tool use
that needs approval; approve from claude.ai or
the Claude app (or attach locally). Set `DEV_REMOTE_CONTROL_SKIP_PERMISSIONS=1` only if
you accept Claude acting without approvals in that container.

**Attaching locally.** The same session runs in tmux:

```bash
docker exec -it <container> tmux attach -t claude    # detach again with Ctrl-b d
kubectl exec -it <pod> -- tmux attach -t claude
coder ssh <workspace> -- tmux attach -t claude        # on Coder
```

Exec as the default user (`node`), not root, or tmux will not find the session. `/exit`
inside the session ends that Claude, and the supervisor starts a new one after the backoff.

#### First start, headless

Per-project volumes for everything but gh (see
[What is shared and what is per repo](#what-is-shared-and-what-is-per-repo)), here for a
project called `my-repo`:

```bash
docker run -d --name my-repo \
  -v my-repo-claude:/persist/claude -v my-repo-codex:/persist/codex \
  -v my-repo-agentsview:/persist/agentsview \
  -v dev-system-gh:/persist/gh -v my-repo-workspaces:/workspaces \
  -v dev-system-secrets:/run/secrets/dev-system:ro \
  -e DEV_REPO_URL=https://github.com/me/my-repo.git -e DEV_MACHINE_NAME=docker-my-repo \
  ghcr.io/cbundy/agent-stack/base:1
docker logs my-repo                          # the sign-in links for Claude, codex and gh
docker exec my-repo dev-login <code>         # the code Claude's sign-in page shows
```

`DEV_REPO_URL` is only needed with the bare base image: a consumer image built by CI
already carries it. `dev-init` clones the repo into `/workspaces/my-repo` on the volume
(see [Workspace and repo](#workspace-and-repo)); a private repo waits for gh's login.
Claude starts within 30s of the login, no restart needed. Approving codex's and gh's
codes is enough for those. For the login page instead, add `-e DEV_LOGIN_PORT=8765` and
reach it through a reverse proxy (see [Several containers: one nginx route](#several-containers-one-nginx-route)).
For a single container on a LAN, `-p 8765:8765 -e DEV_LOGIN_PORT=8765` also works (LAN or
VPN only: see [Security](#security)); a second container then needs another host port
(`-p 8766:8765`), which the proxy avoids.

The same with docker compose. Compose prefixes volume names with the project name, which
keeps the four per-project volumes apart from other projects'; `name:` turns that off for
the shared gh and secrets volumes, so every project uses the same `dev-system-gh` and
`dev-system-secrets`:

```yaml
services:
  dev:
    image: ghcr.io/cbundy/agent-stack/base:1
    environment:
      DEV_REPO_URL: https://github.com/me/my-repo.git   # not needed with a consumer image
      DEV_MACHINE_NAME: compose-my-repo                  # its label in agentsview
    volumes:
      - claude:/persist/claude
      - codex:/persist/codex
      - agentsview:/persist/agentsview
      - gh:/persist/gh
      - workspaces:/workspaces
      - secrets:/run/secrets/dev-system:ro
volumes:
  claude:
  codex:
  agentsview:
  workspaces:
  gh:
    name: dev-system-gh   # shared by every project on this Docker host
  secrets:
    name: dev-system-secrets   # the agentsview URL, shared likewise
```

**Kubernetes pod spec shape.** Leave `command:` unset: it would replace the entrypoint,
and with it `dev-init`, tini and the default Claude session. Use `args:` for a one-off
command instead, which replaces only the `CMD`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: dev-my-repo                # the Remote Control name is the repo name, my-repo
spec:
  securityContext:
    fsGroup: 1000                  # node can write the PVC
  containers:
    - name: dev
      image: ghcr.io/cbundy/agent-stack/base:1
      # no command: - the entrypoint runs dev-init and Claude with Remote Control
      # args: ["dev-doctor"]       # a one-off run instead of Claude
      env:
        - name: DEV_REPO_URL       # dev-init clones it into /workspaces/my-repo
          value: https://github.com/me/my-repo.git   # a consumer image carries it already
        - name: DEV_MACHINE_NAME   # its label in agentsview
          value: k8s-my-repo
      volumeMounts:
        - { name: persist, mountPath: /persist }
        - { name: workspaces, mountPath: /workspaces }
        - { name: secrets, mountPath: /run/secrets/dev-system, readOnly: true }
  volumes:
    - name: persist
      persistentVolumeClaim: { claimName: dev-persist }
    - name: workspaces
      persistentVolumeClaim: { claimName: dev-workspaces }
    - name: secrets                # the agentsview URL (Central session history)
      secret: { secretName: dev-system-secrets, defaultMode: 0440, optional: true }
```

The sign-in links are in `kubectl logs dev-my-repo`; finish Claude's with
`kubectl exec dev-my-repo -- dev-login <code>`, or set `DEV_LOGIN_PORT` and reach the
page through a Service or `kubectl port-forward`.

**Desktop dev containers are unaffected by default.** The devcontainer CLI and VS Code
replace the image entrypoint with their own (`overrideCommand`, the default for image and
Dockerfile configs), so `dev-entrypoint` never runs there. The metadata's
`postStartCommand` is `dev-init && dev-remote-control --post-start`: `dev-init` runs
exactly as before, and `--post-start` does nothing unless `DEV_REMOTE_CONTROL` is `1`. The
metadata sets it to `0`, and a consumer's `containerEnv` overrides that:

```jsonc
{
  "image": "ghcr.io/cbundy/agent-stack/base:1",
  "containerEnv": { "DEV_REMOTE_CONTROL": "1" }
}
```

With it, the supervisor starts in the background at every container start, in the
workspace folder, logging to `/tmp/dev-remote-control.log`. Only one supervisor runs per
container.

## First-run logins

Each repo on the desktop (each workspace on Kubernetes or Coder) needs one Claude login
and, if you use codex, one codex login. gh needs one login per shared volume, or per
workspace when its storage is private; see [runtime mounts](#how-runtimes-should-mount-it).
The logins land in `/persist`, so they survive container rebuilds and image updates. `dev-login` does them
without a shell in the container:

1. The container starts and sees which required tools are not logged in.
2. It starts their logins and brings you the sign-in links: in the container log, on the
   login page (opt-in) and in a push notification (opt-in). For optional tools (codex by
   default), open the login page or run `dev-login start --optional`.
3. You approve on any device, a phone included. For Claude, paste the code its sign-in page
   shows into the login page (or `dev-login <code>`). For codex and gh, approving is
   enough.
4. The supervisor sees Claude's login and starts Remote Control.

Hints for commands run from outside the container use `coder ssh <workspace> -- <command>`
when `DEV_CODER_WORKSPACE` is nonempty, falling back to `CODER_WORKSPACE_NAME` if it is
unset or empty. Coder takes precedence even when the workspace runs on Kubernetes.
Otherwise, the hints use `kubectl exec` on Kubernetes and `docker exec` on Docker.

| Tool | Login | What you do |
|---|---|---|
| Claude | `claude auth login --claudeai`: a sign-in link. There is no device-code flow for claude.ai logins. | Open the link, approve, paste the code shown back. A wrong code ends that attempt, and the next one has a new link. |
| codex | `codex login --device-auth`: a link and a one-time code, valid 15 minutes. | Open the link and enter the code. Device-code login may first need turning on in your ChatGPT account's security settings. |
| gh | `gh auth login --web --scopes workflow`: a link and a one-time code; then `gh auth setup-git`. The `workflow` scope lets an agent push changes under `.github/workflows/`. For a gh login without it (an older one, or one made by hand), opening the login page or running `dev-login start` starts `gh auth refresh --scopes workflow` instead: a link and a code the same way, which add the scope to the token gh already has. | Open the link and enter the code. If the runtime supplies `GH_TOKEN`, it replaces this login; see [Coder external auth](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md#github-through-coder-external-auth). |

Each login runs in its own tmux session (`login-claude`, `login-codex`, `login-gh`), so
`tmux attach -t login-codex` shows it as it is. An attempt in progress is kept, so a link
you were given stays valid; one that ended (an expired code, a rejected paste) is
replaced, so there is always a fresh link. The supervisor (`dev-remote-control`) runs
`dev-login watch`, which checks every 15 seconds at first, then backs off (doubling up to
`DEV_LOGIN_WATCH_MAX`) until the pending set changes, which resets the wait to 15 seconds.
It logs each new link once and exits when no required login remains, excluding gh's
missing workflow scope (see the API budget below). On the desktop, where the supervisor
is off by default, run `dev-login start` in a terminal instead.

```text
dev-login status [--json] [--cached]
                            each tool: in, out, other (Claude logged in, but not with
                            claude.ai), scope (gh logged in without the workflow scope),
                            token (gh: GH_TOKEN) or off (not in DEV_LOGIN_TOOLS).
                            --cached uses the current token's cache even after its TTL
dev-login start [--json] [--optional]
                            start the missing logins, print the links (tools in
                            DEV_LOGIN_OPTIONAL only with --optional)
dev-login <code>            finish Claude's login (also: dev-login claude <code>)
dev-login watch             what the supervisor runs: keep starting, log, notify
dev-login serve             the login page (dev-init starts it when DEV_LOGIN_PORT is set)
```

| Variable | Default | Effect |
|---|---|---|
| `DEV_LOGIN_TOOLS` | `claude,codex,gh` | The tools to log in. A workspace that never uses codex sets `claude,gh`. `dev-doctor` does not require a login for a tool left out. gh is skipped when `GH_TOKEN` or `GITHUB_TOKEN` is set. Empty: `dev-login watch` is not started. |
| `DEV_LOGIN_OPTIONAL` | `codex` | Tools that are never required: `watch` neither starts nor waits for them, `start` skips them without `--optional` (the login page passes it, so opening the page still gives a codex link), `status --json` marks them `"optional": true`, and the page and its exit treat them as done. Empty: every wanted tool is required. |
| `DEV_LOGIN_GH_TTL` | `900` | Seconds gh's login result is cached in `/tmp/dev-login/gh-state`. |
| `DEV_LOGIN_WATCH_MAX` | `900` | The longest wait between `watch` passes. |
| `DEV_LOGIN_PORT` | unset: no page | The port the login page listens on, on all interfaces (`0.0.0.0`). Publish it only where [Security](#security) allows. |
| `DEV_LOGIN_PAGE_EXIT` | `1` | `1`: the page exits once every required login is done (Docker, LAN). `0` keeps it up, showing each tool's state (behind Coder, so the app button always works). |
| `DEV_LOGIN_PAGE_URL` | unset | The page's address as you reach it (the Coder app URL, say), for the log and the notification. There is no reliable way to work it out from inside. |
| `DEV_NOTIFY_URL` | unset | Where to POST a notification when logins are needed: an [ntfy](https://ntfy.sh) topic URL, or anything that takes a POST body. |

**The login page** (`DEV_LOGIN_PORT`) has one card per tool: Claude's "Open sign-in page"
button and a box for the code; codex's and gh's link and code; a tick once a tool is
logged in. It refreshes itself when a login completes elsewhere, and `GET /healthz`
returns 200 while it is up, for a health check. Its log is `/tmp/dev-login-page.log`.
Every link, form and redirect on it is relative, so it works at `/` and under any path
prefix a proxy strips (a Coder path-based app, the nginx route below), as long as the
address ends in `/`.

**GitHub API budget.** Login checks share the user's GitHub API quota with other tools.
`dev-login status` (text or `--json`) makes zero GitHub API calls when the current local
token has a cached result fresher than `DEV_LOGIN_GH_TTL`,
zero when there is no local token, and at most one otherwise. `gh auth token` reads
local config without an API call; no token means `out`. The real check is
`gh auth status --json hosts --hostname github.com --active`, restricted to the active
account even when several accounts are saved. `/tmp/dev-login/gh-state` stores the
check time, a SHA-256 fingerprint of the token (never the token), and the state. A token
change invalidates the cache; logout removes it. HTTP 401 means `out`; other failures
(rate limits, network errors or unexpected replies) keep the current token's previous
state, or `in` when none exists. These results are cached too.

`status --cached` never calls the API when a valid cache entry exists for the current
token, even after its TTL. The login page's `/status` poll and exit check use
`status --json --cached`; the [Coder Logins row](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md)
also uses it. Once the cache is populated, these reads make zero GitHub API calls for
an unchanged token. Ordinary `status` still refreshes after `DEV_LOGIN_GH_TTL`:
frequent checks make roughly `3600 / DEV_LOGIN_GH_TTL` calls per hour (4 at the default).
An active watcher shares this TTL cache. Initial checks and token changes can cause
additional calls. `dev-doctor` still checks live, on demand.

`dev-login watch` gives up on gh's missing workflow scope after one log line and one
notification per invocation, stops waiting for it, and never starts `gh auth refresh`
on its own. Open the login page or run `dev-login start` to approve a refresh.

**The notification** (`DEV_NOTIFY_URL`) is a plain POST, sent when logins are first
needed and then hourly while they still are. Its `Title` header is
`Log in to <tools> (<name>)`, where the name is the Remote Control name; the body is
`DEV_LOGIN_PAGE_URL` if set, else the links and codes. ntfy opens the `Click` header's
link (the page, or the first sign-in link) when you tap it. A failed POST only logs a
warning. The URL is never logged, so it may carry an access token.

By hand, the CLIs' own logins still work (`claude auth login`, `codex login --device-auth`,
`gh auth login --scopes workflow`, then `dev-init` to wire git to gh straight away). Run `dev-doctor` to
confirm everything is green.

### Several containers: one nginx route

Publishing each page to the host (`-p`) clashes on the host port as soon as there are two
containers. Inside the containers there is no clash: each has its own network namespace,
so every one listens on 8765. Put the dev containers and one nginx on a shared Docker
network, publish nothing from the dev containers, and let one rule reach every container
by name, with no per-container config:

```nginx
server {
    listen 443 ssl;
    # ... certificate, and authentication: see below
    absolute_redirect off;

    # /login/<name> -> /login/<name>/, so the page's relative links resolve
    location ~ ^/login/(?<ws>[a-z0-9-]+)$ { return 308 $uri/; }

    location ~ ^/login/(?<ws>[a-z0-9-]+)/(?<rest>.*)$ {
        resolver 127.0.0.11 valid=10s;   # Docker's embedded DNS: container names
        proxy_pass http://$ws:8765/$rest$is_args$args;
    }
}
```

```bash
docker network create dev
docker run -d --name login-proxy --network dev -p 443:443 \
  -v "$PWD/login.conf:/etc/nginx/conf.d/default.conf:ro" nginx   # plus the certificate
docker run -d --name my-repo --network dev \
  -e DEV_LOGIN_PORT=8765 -e DEV_LOGIN_PAGE_URL=https://<host>/login/my-repo/ \
  -v my-repo-claude:/persist/claude -v my-repo-codex:/persist/codex \
  -v my-repo-agentsview:/persist/agentsview \
  -v dev-system-gh:/persist/gh -v dev-system-secrets:/run/secrets/dev-system:ro \
  ghcr.io/cbundy/agent-stack/base:1
```

Each container sets `DEV_LOGIN_PAGE_URL` to its own `https://<host>/login/<container-name>/`,
so its log line and notification link to its own page. Container names must match the
rule's `[a-z0-9-]+`.

The route needs its own access control, in line with [Security](#security): basic auth
(`auth_basic`) or LAN / VPN only (`allow` / `deny`), and nginx on the dev-container network
only, so the rule can reach nothing else by name. Without that, anyone who reaches nginx
reaches every container's page.

**Coder** path-based apps (`/@user/workspace.agent/apps/login/`) need nothing extra:
Coder strips the prefix and redirects the address without a trailing slash to the one
with it, so `subdomain = false` is fine.

### Security

- The page only feeds codes to logins this container started itself. Claude's uses PKCE,
  and the verifier never leaves the `claude` process, so someone who reaches the page
  **cannot** get your tokens.
- The worst case is someone who reaches the page logging the container into **their**
  account (or approving a codex or gh code with theirs). So the page is opt-in, and belongs
  on a LAN, a VPN, behind Coder's authenticated app proxy or behind a reverse proxy with
  its own authentication, never published to the internet.
- It accepts nothing but a form POST of the code, limited to 4 KiB, and `dev-login` only
  passes on a code of printable characters, so a code cannot press keys in the login's
  terminal. The page shows no credentials and no status beyond whether each tool is
  logged in.
- The notification carries the sign-in links (unless `DEV_LOGIN_PAGE_URL` is set), so the
  same applies to it: use a private ntfy topic, or one that needs an access token.

## Extending the image

A Python repo usually needs no image of its own. The image's `python3` has no `pip` or
`venv`, but uv does that job: gates run as `uv run --with pytest --with pyyaml pytest`
(or `uv run pytest` with a `pyproject.toml`) and `uvx ruff check .`, and uv fetches the
packages, or a different Python with `uv python install`, at run time into node's home.

A repo that needs system tools has its own Dockerfile that adds them:

```dockerfile
FROM ghcr.io/cbundy/agent-stack/base:1

USER root
RUN apt-get update \
  && apt-get install -y --no-install-recommends postgresql-client \
  && rm -rf /var/lib/apt/lists/*
USER node
```

Switch back to `USER node` at the end, keep tool binaries out of `/persist`, and don't add a
`VOLUME` for it. Leave `ENTRYPOINT` alone (or keep `tini -- dev-entrypoint` in front of your
own) so `dev-init` and Remote Control keep working.

On the desktop, a thin `.devcontainer/devcontainer.json` with the per-repo state volumes is
enough. [`devcontainer.example.json`](devcontainer.example.json), beside this README, is one
to copy. With a Dockerfile of your own it is:

```jsonc
{
  "name": "my-repo",
  "build": { "dockerfile": "Dockerfile" },
  // or, with no repo-specific tools: "image": "ghcr.io/cbundy/agent-stack/base:1"
  "mounts": [
    // Per-repo tool state. Keep these three as they are: ${devcontainerId} is
    // stable for this workspace folder and config file, and unique to them.
    { "type": "volume", "source": "dev-system-${devcontainerId}-claude", "target": "/persist/claude" },
    { "type": "volume", "source": "dev-system-${devcontainerId}-codex", "target": "/persist/codex" },
    { "type": "volume", "source": "dev-system-${devcontainerId}-agentsview", "target": "/persist/agentsview" }
  ]
}
```

The image's metadata label supplies `remoteUser: node`, `updateRemoteUserUID: false`,
`containerEnv` with the `/persist` variables, `DEV_SHARED_DIR` and `DEV_REMOTE_CONTROL: "0"`,
`postStartCommand: dev-init && dev-remote-control --post-start` and the shared gh and
secrets volumes, which the devcontainer CLI and VS Code merge into your config:

| Named volume | Target | Scope |
|---|---|---|
| `dev-system-gh` | `/persist/gh` | every repo on the Docker host (image metadata) |
| `dev-system-secrets` | `/run/secrets/dev-system`, read-only | every repo on the Docker host (image metadata) |
| `dev-system-<devcontainerId>-claude` | `/persist/claude` | this repo (your `devcontainer.json`) |
| `dev-system-<devcontainerId>-codex` | `/persist/codex` | this repo (your `devcontainer.json`) |
| `dev-system-<devcontainerId>-agentsview` | `/persist/agentsview` | this repo (your `devcontainer.json`) |

The per-repo mounts cannot come from the image: the devcontainer CLI expands no variables
in image metadata (`${devcontainerId}` comes out empty), so every repo would get the same
volumes. Leave them out and that state lives in the container itself, lost on every
rebuild; `dev-init` warns about it at start-up, and so does `dev-doctor`. `${devcontainerId}` is a hash of the workspace
folder and the path of the devcontainer config file, so:

- a second clone of the same repo gets its own volumes, and a moved or renamed clone
  starts with new, empty ones (one more login);
- a repo with several configs (say `.devcontainer/devcontainer.json` and
  `.devcontainer/gpu/devcontainer.json`) gets separate volumes for each, so a separate
  Claude and codex login for each. gh is the exception: `dev-system-gh` is shared by
  all of them. Moving or renaming a config file also starts it on new, empty volumes.

To list a repo's volumes: `docker volume ls --filter name=dev-system-`. To delete a repo's
state, remove its three volumes once its container is gone.

`updateRemoteUserUID: false` keeps `node` at UID 1000 even on a Linux host whose user has
another UID. Otherwise the devcontainer CLI renumbers `node` to the host UID and it can no
longer write the 1000-owned volumes. On such a host, files `node` creates in a bind-mounted
workspace are owned by UID 1000 on the host.

To give a repo its own gh login too, list a mount with the target `/persist/gh` in its
`devcontainer.json`; the consumer's mount replaces the image default. If a consumer
Dockerfile sets its own `devcontainer.metadata` label, it replaces this one, so copy these
entries into it.

### Start-up steps and health checks of your own

An image built on this one can add to what `dev-init` does at start-up and to what
`dev-doctor` checks, without replacing either. It copies files into four places under
`/usr/local/share/dev-system/`:

| Place | Read by | What a file is |
|---|---|---|
| `init.d/*.sh` | `dev-init`, in name order, after the repo is cloned and the agentsview and transcript pushes have started, before the plugins | A bash file that is sourced in a subshell. It reports with `log <message>`. One that exits non-zero is logged and stops neither the next one nor the start. `dev-init --repo` and `--plugins` skip them. |
| `doctor.d/*.sh` | `dev-doctor`, in name order, after its agentsview and transcript checks | A bash file that is sourced in `dev-doctor`'s own shell, so it must never exit. It reports with `ok`, `info`, `warn <message> <fix>` and `fail <message> <fix>`, and can read `$workspace` and `$av_rc` (0 when an agentsview URL is configured). A `fail` counts towards the exit status. |
| `stop.d/*` | `dev-entrypoint`, in name order, once the container's command has exited on a stop | An executable. It runs as `node`, bounded by 10 seconds, with its output on stderr. Not run under Coder or in a desktop dev container, which replace the entrypoint. |
| `persist-dirs.d/*` | `dev-init` and `dev-doctor`, after the image's own list | Extra persistence directories, one per line, optionally followed by the environment variable that relocates it (`/persist/thing THING_DIR`). The image creates them itself, owned by 1000:1000 with mode 0700. |

In the first two, `$DEV_SYSTEM_SHARE` is `/usr/local/share/dev-system`. The agent base ships all
four empty. cbundy/dev-system's factory image is built this way.

```dockerfile
USER root
COPY --chmod=0644 my-start.sh /usr/local/share/dev-system/init.d/60-my-repo.sh
COPY --chmod=0644 my-checks.sh /usr/local/share/dev-system/doctor.d/60-my-repo.sh
USER node
```


## Central session history (agentsview)

The image ships [agentsview](https://github.com/kenn-io/agentsview), so every container
can push its Claude and codex sessions to one central place you browse and search. The
transport is agentsview's PostgreSQL sync: each container runs
`agentsview pg push --watch`, which indexes the session files into a local SQLite archive
under `/persist/agentsview` and pushes changes to a shared PostgreSQL; one central
`agentsview pg serve` reads that database. Agents always write to local disk, so a
central outage never blocks them - the push catches up when the database is back.

It is on in every container that has the database URL, which you put in one place per
Docker host or cluster (below), and off otherwise. The image's anonymous telemetry ping
and update check are disabled (`AGENTSVIEW_TELEMETRY_ENABLED=0`,
`AGENTSVIEW_DISABLE_UPDATE_CHECK=1`).

### Central server (once)

Run PostgreSQL with TLS on (`ssl=on` - agentsview refuses a plaintext connection to a
non-local host) and the official viewer image in read-only mode next to it:

```yaml
services:
  agentsview:
    image: ghcr.io/kenn-io/agentsview:0.52.0   # keep in step with AGENTSVIEW_VERSION
    environment:
      AGENTSVIEW_MODE: pg-serve   # the image binds 0.0.0.0 and requires a token by itself
      AGENTSVIEW_PG_URL: postgres://agentsview:${PG_PASSWORD}@postgres:5432/agentsview?sslmode=require
    volumes:
      - agentsview-data:/data   # config.toml with require_auth = true
```

Set `require_auth = true` in the viewer's `config.toml` before exposing it beyond
loopback, and put it behind your reverse proxy or VPN: transcripts carry prompts, tool
output and source excerpts. `pg serve` applies schema migrations itself on start-up.

### Each container: the URL, once per host

The URL (`postgres://user:pass@host:5432/agentsview?sslmode=require`) is a secret, and
the image is public, so it never goes into an image, a repo or a build. Every container
reads it at run time from one file, **`/run/secrets/dev-system/agentsview-pg-url`**
(`$DEV_SECRETS_DIR/agentsview-pg-url`), which the runtime mounts read-only. Each runtime
gets that directory from a place you fill once, so every container there, from any repo
and from consumer images built `FROM` this one, pushes with nothing set per repo
(cbundy/dev-system#103):

| Runtime | Where the file comes from | Set once per |
|---|---|---|
| Desktop dev containers | the `dev-system-secrets` named volume, mounted read-only by the image's devcontainer metadata | Docker host |
| `docker run`, compose | the same volume (`-v dev-system-secrets:/run/secrets/dev-system:ro`, see [First start, headless](#first-start-headless)) | Docker host |
| Coder (cbundy/dev-system's [`coder/dev-system`](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md) template) | a directory on the workspace Docker host (template variable `secrets_dir`, default `/etc/dev-system/secrets`), bind-mounted read-only | Docker host |
| Kubernetes | a Secret `dev-system-secrets` mounted at the directory (pod spec above) | namespace |

The file's value is never exported to the container's environment, so it is not in
`docker inspect` or in the shells agents run. The push loop and `dev-doctor`
read it when needed; `dev-init` reads it again on every
restart of the push, so a new value takes effect at the next container start. Anything
that could echo it, the push log and `dev-doctor`, is masked. Where the file is missing
(an empty volume or directory, which is what a runtime creates when there is none yet) the
push is off: the container starts as usual, and `dev-doctor` shows a `WARN` naming the
file to fill. An unreadable file fails `dev-doctor`.

**Desktop and any Docker host** (WSL with Docker Desktop counts as one host). The value is
read without echo, so it is not in your shell history or on screen:

```bash
read -rsp 'agentsview URL: ' url && printf '%s\n' "$url" \
  | docker run --rm -i --user root --entrypoint "" \
      -v dev-system-secrets:/run/secrets/dev-system ghcr.io/cbundy/agent-stack/base:1 \
      sh -c 'umask 077 && cat > /run/secrets/dev-system/agentsview-pg-url && chown 1000:1000 /run/secrets/dev-system/agentsview-pg-url'
unset url
```

The path is spelled out rather than taken from `$DEV_SECRETS_DIR`, so the command does not
depend on the variable.

Then rebuild or restart each dev container (or run `dev-init` in it). A volume rather than
a host directory, because a devcontainer bind mount cannot be optional: a missing source
fails the container start on Docker Engine, and Docker Desktop creates it root-owned in
your home. A volume that does not exist yet is simply created empty. To change the value,
run the command again; to turn the push off on a host, `docker volume rm dev-system-secrets`
once no container uses it.

**Coder.** On the workspace Docker host, as root (an Ansible task can do the same):

```bash
install -d -m 0700 -o 1000 -g 1000 /etc/dev-system/secrets
(umask 077 && read -rsp 'agentsview URL: ' url && printf '%s\n' "$url" > /etc/dev-system/secrets/agentsview-pg-url)
chown 1000:1000 /etc/dev-system/secrets/agentsview-pg-url
```

Workspaces pick it up at their next start. The template mounts the directory whatever is
in it, and Docker creates a missing one empty, so a host without the file just has the
push off.

**Kubernetes.** `optional: true` keeps a pod starting without the Secret, and
`defaultMode: 0440` with the contract's `fsGroup: 1000` lets `node` read it:

```bash
read -rsp 'agentsview URL: ' url && kubectl create secret generic dev-system-secrets \
  --from-file=agentsview-pg-url=<(printf '%s\n' "$url"); unset url
```

**Consumer images** need nothing: they inherit the mount point and the metadata, and get
the file at run time like the base image. Never pass the URL as a build argument or bake a
file into one. A consumer Dockerfile that sets its own `devcontainer.metadata` label must
copy the `dev-system-secrets` mount into it (see [Extending the image](#extending-the-image)).

| Variable | Default | Purpose |
|---|---|---|
| `DEV_MACHINE_NAME` | desktop: `desktop-<checkout folder>`; Coder: `coder-<workspace>`; otherwise the hostname | This machine's label in the viewer. Use `<runtime>-<name>` everywhere (`docker-my-repo`, `compose-my-repo`, `k8s-my-repo`), so the viewer reads the same way for every runtime. Set, it overwrites `local_machine_name` in `config.toml` on every start; the desktop default is only written when none is there. |
| `AGENTSVIEW_PG_URL` | unset | The URL as an environment variable, which takes precedence over the file. For a one-off; the file keeps it out of `docker inspect`. |
| `DEV_SECRETS_DIR` | `/run/secrets/dev-system` | Where the secret file is read from. |
| `AGENTSVIEW_PG_SCHEMA` | `agentsview` | Schema name. |

`dev-init` then starts the push in the background (log: `/tmp/dev-agentsview-push.log`,
plus agentsview's own `/persist/agentsview/pg-watch.log`), and `dev-doctor` reports
whether the database is reachable and the push is running. `dev-init` also pins the
local agentsview daemon to port 47180 (it falls through to the next free port), so it
never takes 8080 from a repo's own dev server. Edit `/persist/agentsview/config.toml`
for anything else, e.g. `[pg] allow_insecure = true` for a trusted LAN without TLS.

### One machine per workspace

A machine in the viewer is an agentsview installation, identified by the installation ID
in `/persist/agentsview`; that is why the directory persists. The agentsview volume
follows the Claude and codex volumes, so each repo on the desktop (each `devcontainerId`)
and each Kubernetes or Coder workspace is its own machine. `DEV_MACHINE_NAME` tells them
apart in the viewer (defaults and naming above). Containers that do share a
Claude volume (several containers of one compose project, for example) must share its
agentsview volume too: they are then one machine, agentsview's lock in the data directory
lets one container push at a time, and the push loop in the others takes over when that
container stops. Separate agentsview volumes there would each claim the same sessions as a
different machine, and the database keeps only the first claim.

### Upgrading agentsview

The pushers and the server share a database schema, so agentsview is pinned
(`AGENTSVIEW_VERSION` and its checksums in the Dockerfile) rather than refreshed by the
weekly rebuild. To upgrade, bump the version and checksums (from the release's
`SHA256SUMS`), update the central server's image tag to match, and release the image.
Sessions deleted with `agentsview prune` are not removed from PostgreSQL, and
`pg serve` has no live auto-refresh: reload to see new activity.

## Raw transcript archive

agentsview keeps its own parsed copy of every session. The raw transcript archive keeps
the original files: each container sends its Claude Code and codex session files
(`*.jsonl`) byte for byte to a small server that only ever appends, so they can be read
again later by any tool, after a workspace is deleted and after Claude Code's own cleanup
(`cleanupPeriodDays`, 30 days by default) removed them from disk. It runs next to the
agentsview push and does not depend on it.

What is sent, relative to each tool's root:

| Tool | Files |
|---|---|
| `claude` | every `*.jsonl` under `$CLAUDE_CONFIG_DIR/projects` (sessions and subagent sessions) |
| `codex` | every `*.jsonl` under `$CODEX_HOME/sessions` and `$CODEX_HOME/archived_sessions` |

The archive stores them as `<source>/<machine>/<tool>/<path>`. The machine is
`DEV_MACHINE_NAME` (on the desktop `desktop-<checkout folder>`, else the hostname),
lower-cased, with every character other than `a-z 0-9 . _ -` turned into `-`; the source
comes from the token on the server's side. The protocol and the server are in
cbundy/network (`ai/transcript-sink`, `PROTOCOL.md` there).

**Turning it on.** Two files next to `agentsview-pg-url`, in the same place per runtime
(see [Each container: the URL, once per host](#each-container-the-url-once-per-host)):
`$DEV_SECRETS_DIR/transcripts-url` (for example `https://transcripts.example.net`) and
`$DEV_SECRETS_DIR/transcripts-token` (the bearer token, a secret). `TRANSCRIPTS_URL` and
`TRANSCRIPTS_TOKEN` in the environment override them one by one. With neither, the push
is off and `dev-doctor` says so as `INFO`; with only one, `dev-init` warns and nothing
starts. To turn it off, remove both files and restart the container (a running loop
stops by itself at its next round once they are gone).

**How it runs.** `dev-init` starts `transcript-push-loop` in the background, once per
container (log: `/tmp/dev-transcript-push.log`). Every
`DEV_TRANSCRIPTS_INTERVAL_SECONDS` (300) it asks the archive what it holds for this
machine and appends only the missing bytes, in pieces of at most 16 MiB; the first round
sends everything still on disk. An offset conflict (another container sent the same file
meanwhile) continues from the archive's size. A server error or an unreachable archive
ends the round and the next one catches up. A local file that got smaller than its
archived copy (rewritten on this machine) is sent whole as
`<name>.rewritten-<unix seconds>.jsonl` and its later growth follows it there; the
archived original is never changed. Which file went to which new name is kept in
`$CLAUDE_CONFIG_DIR/transcript-push-state.tsv` (on the persisted Claude volume, so a
restart does not make another copy; `DEV_TRANSCRIPTS_STATE` moves it).

The token reaches `curl` through a mode 0600 header file in a private temporary
directory, never its command line, and is never logged; nor is any file's content.
`transcript-push-loop --once` runs one round by hand (exit 0 all sent, 1 a file was
refused, 2 the round stopped). `dev-doctor` checks that the archive answers for this
machine with the token and that the loop is running.

## Hindsight memory

The image carries the [Hindsight](https://hindsight.vectorize.io) client
(`@vectorize-io/hindsight-coding-agents`, pinned by `HINDSIGHT_AGENTS_VERSION` in the Dockerfile) at
`/opt/hindsight/coding-agents`. It gives Claude a memory of a repo's past sessions: what was decided
and why is recalled at the start of a session and before a prompt, and each session is written
back when it ends.

It is off until the runtime configures it. The image holds no server address.

| The runtime sets | Result |
|---|---|
| nothing | Off. The hooks run and do nothing (about 40 ms each), `dev-doctor` prints `INFO Hindsight memory is off`, and no MCP server is registered. |
| `HINDSIGHT_API_URL` (a Coder template, `docker run -e`, a devcontainer's `containerEnv`) | On, with no file in the repo. Each git repo gets a bank of its own, `coding-agent::<name of the repo's directory>`, shared by its worktrees. |
| a config file (`HINDSIGHT_CONFIG=<path>`, default `~/.hindsight/coding-agent.json`) | On, as the file says. The file wins over the environment field by field, so a repo that wants a named bank (`bankId`), its own pages or another server sets them there. |

What the image wires, so nothing has to be installed per repo:

- The three hooks (`SessionStart`, `UserPromptSubmit`, `Stop`) in Claude's user settings,
  `$CLAUDE_CONFIG_DIR/settings.json`. `dev-init` puts the image's list of them
  (`/usr/local/share/dev-system/hindsight-hooks.json`) there on every start, configured or not, and
  keeps every other setting and hook. They are there and not in a repo's `.claude/settings.json`
  because a Remote Control session runs in a worktree of its own, on a branch that may not have that
  file. A session started without the user settings (`--setting-sources project`) runs without them.
- The MCP server behind the `hindsight_*` tools: while Hindsight is configured, `dev-init` registers
  it for the user in `$CLAUDE_CONFIG_DIR/.claude.json` (what `claude mcp add --scope user` writes),
  and takes it out again when it is not. A server registered under the name `hindsight` by hand, or
  by a repo's own `.mcp.json`, is left alone.
- `HINDSIGHT_AUTO_INJECT=pages`: a session's first prompt gets the repo's memory pages, not a
  server-side reflect call (the client's default). A config file's `autoInject` wins.

The image has no machine-wide settings for Claude Code (`/etc/claude-code/managed-settings.json`),
where these hooks were up to 1.1.0. That file makes Claude Code treat the machine as one an
organization manages. It then puts a built-in plugin, `cc-plugin-sec-default`, in front of the plugins
a person installed and skips some of their hooks, `SubagentStart` and `SubagentStop` among them; the
only sign is a `bypassed by cc-plugin-sec-default` line in the debug log. An image built on this one
can still have such a file, for settings that only work there, and then that applies. If the file runs
the Hindsight hooks too, `dev-init` leaves them out of the user settings, so none runs twice.

Only Claude Code is wired; codex is not. The client's own README (in the image at
`/opt/hindsight/coding-agents/README.md`) has every setting and its `HINDSIGHT_*` variable.

## Telemetry (OpenTelemetry export)

Claude Code and codex can send usage metrics and events to an OpenTelemetry (OTLP)
collector. It is opt-in, by one variable: with `OTEL_EXPORTER_OTLP_ENDPOINT` set by the
runtime, the image turns export on; unset or empty, nothing is exported and nothing
complains. The image itself never contains an endpoint (it is public), so a desktop
container with no collector exports nothing (cbundy/dev-system#68). The receiving side
(a collector, Prometheus, Loki, Grafana) is not part of this repo.

### The contract

The runtime supplies:

| Variable | Example | Effect |
|---|---|---|
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://otel-gateway:4318` | The collector's base URL. Set and non-empty: export on. |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | unset (`http/protobuf`) | `http/protobuf` (port 4318 on most collectors), `http/json` or `grpc` (port 4317). Must match the collector. |
| `OTEL_RESOURCE_ATTRIBUTES` | `host=<name>,env=coder` | Labels on everything Claude Code and codex export (standard OTel syntax). |

With the endpoint set, the image adds what the endpoint alone does not turn on:

- **Claude Code**: `CLAUDE_CODE_ENABLE_TELEMETRY=1`, `OTEL_METRICS_EXPORTER=otlp`,
  `OTEL_LOGS_EXPORTER=otlp` and `OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`. A value the
  runtime set always wins, so it can pick `grpc`, or turn Claude's export off with
  `CLAUDE_CODE_ENABLE_TELEMETRY=0`. Any other `OTEL_*` setting Claude Code reads
  (`OTEL_EXPORTER_OTLP_HEADERS`, `OTEL_METRIC_EXPORT_INTERVAL` and so on) passes straight
  through from the runtime.
- **codex**, which reads no `OTEL_*` variables: `dev-init` writes an `[otel]` table to
  `$CODEX_HOME/config.toml` that sends codex's log events and metrics to the endpoint
  (`otlp-http` to `<endpoint>/v1/logs` and `/v1/metrics`, or `otlp-grpc` to the endpoint
  itself when the protocol is `grpc`). Its metrics otherwise go to codex's default,
  statsig. codex reads `OTEL_RESOURCE_ATTRIBUTES` too, but sets its own `env` attribute
  from the table's `environment` (default `dev`), which beats the runtime's, so the table
  carries the runtime's `env` (when it sets one) as `environment` (cbundy/dev-system#171).
  The table sits between `# BEGIN dev-system telemetry` and
  `# END dev-system telemetry`, after the file's top-level keys and before its first
  table, so the tables codex appends (its `[projects."..."]` trust entries) stay outside
  it: `dev-init` rewrites it when the endpoint changes and removes it when the endpoint is
  unset (`images/base/codex-otel.sh`). If the file already has
  `otel` settings of yours (an `[otel]` table, or any `otel` key outside the markers),
  `dev-init` writes nothing, logs that it left them alone, and drops its own table if one
  was there. To customise codex's export (headers, TLS, `environment`), replace the block,
  markers included, with your own `[otel]` table.
Traces are not turned on. `dev-doctor` reports the
state in an `INFO` line, which never fails: export off, or on with the endpoint, the
protocol and whether a TCP connection to the endpoint opens within 2s.

### How it reaches Claude

`/usr/local/share/dev-system/telemetry.sh` holds the switch, and is sourced where a
`claude` process starts:

- by `dev-remote-control` in the tmux pane, right before each Claude start. It is sourced
  in the pane, not in the supervisor, because a pane gets the tmux server's environment
  and that server may already be running (started by `dev-login`);
- by login shells (`/etc/profile.d/dev-system-telemetry.sh`: `coder ssh`, tmux windows,
  `bash -l`) and interactive bash (`/etc/bash.bashrc`: `docker exec -it <c> bash`, VS Code
  terminals).

A `claude` started from a non-interactive, non-login shell (`docker exec <c> claude -p ...`
or a script) does not get the switch: set the variables in that command's environment, or
run it through `bash -lc`.

### What is collected

Claude Code (see its [monitoring docs](https://code.claude.com/docs/en/monitoring-usage)):

- metrics: sessions, lines of code changed, pull requests and commits created, cost, token
  usage, edit tool accept/reject decisions and active time (`claude_code.*`);
- events: one per prompt (its length, not its text), API request (model, cost, tokens,
  duration), API error, tool decision and tool result (name, success, duration), and a
  few more (auth, MCP connections, plugin and skill use);
- on every metric and event: the session ID, organisation ID, account UUID, user ID, the
  account's email address and the terminal type, plus the runtime's resource attributes.

codex: log events for each conversation start, API request, streamed response event,
user prompt (text redacted), tool decision and tool result, plus its usage metrics.

### Privacy defaults

Prompt text, assistant response text, tool arguments and tool output are **not**
exported: the image never sets `OTEL_LOG_USER_PROMPTS`, `OTEL_LOG_ASSISTANT_RESPONSES`,
`OTEL_LOG_TOOL_DETAILS`, `OTEL_LOG_TOOL_CONTENT` or `OTEL_LOG_RAW_API_BODIES`, and codex's
table has `log_user_prompt = false`. A runtime that wants them sets those variables itself
(Claude Code only). The email address and account IDs above are always sent while export
is on; `OTEL_METRICS_INCLUDE_ACCOUNT_UUID=false` drops the account UUID and ID.

### Turning it on

- **Coder**: the template's `otlp_endpoint` variable sets `OTEL_EXPORTER_OTLP_ENDPOINT`
  and `OTEL_RESOURCE_ATTRIBUTES=host=<container>,env=coder` (see
  cbundy/dev-system's [`coder/dev-system/README.md`](https://github.com/cbundy/dev-system/blob/main/coder/dev-system/README.md)).
- **Kubernetes**: in the container spec,

  ```yaml
  env:
    - name: OTEL_EXPORTER_OTLP_ENDPOINT
      value: http://otel-gateway.monitoring:4318
    - name: OTEL_RESOURCE_ATTRIBUTES
      value: host=my-pod,env=homelab
  ```

- **`docker run`**: `-e OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-gateway:4318`.
- **Desktop dev container**: `containerEnv` in the consumer's `devcontainer.json`, so
  every process in the container sees it, a `docker exec` included:

  ```json
  "containerEnv": {
    "OTEL_EXPORTER_OTLP_ENDPOINT": "http://otel-gateway.lan:4318",
    "OTEL_RESOURCE_ATTRIBUTES": "host=desktop,env=desktop"
  }
  ```

## Tags and versioning

The image version lives in `images/base/VERSION` (semver): patch for fixes, minor for a new
tool or capability, major for a breaking change to the contract in this README.

Each publish pushes `1`, `1.0`, `1.0.0`, a dated `1.0.0-YYYYMMDD` and `sha-<short commit>`, and
a release also tags its commit `v1.0.0` in git: the source of that version. A version is released
once; the workflow refuses a release whose version is already tagged on another commit.

**Tags are mutable.** A weekly scheduled rebuild re-pushes the current version's tags with
fresh OS packages and the latest tools, so `base:1` today is not byte-identical to `base:1`
last week. It builds the commit the git tag names, never `main`'s head, so the scripts in an
image tag are always those of the git tag of the same version, and what is merged to `main`
reaches no one before the next release. The dated tag names the day an image was built, and `sha-` names the commit it
was built from; both help find a rollback point, but a rebuild on the same day (dated) or
from the same commit (`sha-`) overwrites them too. **Pin by digest**
(`base@sha256:...`) if you need reproducibility; the publish run's summary lists the
digest it pushed. The same note is in the image's `org.opencontainers.image.description`
label.

The image stamps its own release info at `/usr/local/share/dev-system/image-release` (see
[`dev-version`](#dev-version), which also describes the stamp a per-repo image layer writes
under `image-release.d/`).

`linux/amd64` only for now; arm64 is tracked in cbundy/dev-system#61.

## Building, testing and publishing

Two commands cover everything that needs no container:

```sh
sh scripts/lint.sh   # shellcheck on the shell scripts, node --check on the .js files, jq on the .json files
sh scripts/test.sh   # every images/base/test/*.test.sh suite and the node tests in tests/
```

`.github/workflows/ci.yml` runs the same two on every pull request and on every push to
`main`. Its job `ci` is green only when both passed.

Build the image from the repo root, which is the build context:

```bash
docker build -f images/base/Dockerfile -t "agent-stack-base:test-$(git rev-parse --short HEAD)" .
```

Tag test builds by commit, as above. Several agents can build and test at once on one Docker
host, and a shared tag lets one silently replace another's image mid-run.

Run the container test suite against it. Test 7 needs the devcontainer CLI; set
`DEVCONTAINER="npx -y @devcontainers/cli"` if it is not installed, or `SKIP_DEVCONTAINER=1`
to skip it. The agentsview section exercises the push end to end with a throwaway
`postgres:17` container; the login section tests its reverse proxy with `nginx:alpine`. Both
are pulled from Docker Hub. CI logs in to Docker Hub when `DOCKERHUB_TOKEN` and the username
(`DOCKERHUB_USERNAME`) are set; for local runs, `docker login` first to avoid Docker Hub's
anonymous pull limit:

```bash
images/base/test/test.sh "agent-stack-base:test-$(git rev-parse --short HEAD)"
```

With no further argument it runs every section. Add a group name (`test.sh --list-groups`
prints them) or a section number to run just that part, for example `... logins` or `... 11`.
The sections are in `images/base/test/sections/`, the shared helpers in `lib.sh`; a new
section file must be added to a group in `test.sh` (`groups.test.sh`, part of `sh scripts/test.sh`,
fails otherwise, and also checks the workflow matrix lists the same groups).

`.github/workflows/publish-base-image.yml`:

- **Pull requests** touching `images/base/` or the workflow
  build and test the image. Nothing is pushed.
- **Manual dispatch** on `main` (Actions tab, or `gh workflow run publish-base-image.yml`)
  is the deliberate release: build, test, push the tags for the current `VERSION`, then tag
  the commit `v<VERSION>` in git. A dispatch from any other branch fails, since it would
  overwrite the mutable tags; so does one whose version is already tagged on another commit
  (raise `VERSION` first).
- **Weekly schedule** (Mondays, 05:17 UTC) rebuilds the commit tagged `v<VERSION>` and re-pushes
  that version's tags, but only once the version has been released by hand, so merging a
  `VERSION` bump never publishes it by itself.
- The image is built once and saved as an artifact; the six test groups (`basics`,
  `init-plugins`, `devcontainer-telemetry`, `entrypoint`, `agentsview-repo`, `logins`) run as
  parallel jobs against it, and the push job (dispatch and schedule only) needs every one of them and
  sends that same tested image. The job `Base image result` is green only if the build and
  every test job passed and the push job passed or was skipped (pull requests): the one name a branch-protection rule could require.

**Visibility:** the package is meant to be public, so consumers pull it with no login. In
cbundy/dev-system the package took the visibility of the public repo when the first dispatch
created it, with no manual step; check it after this repo's first release.
