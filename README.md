# agent-stack

The base for running coding agents: one container image with the agent tools, the start-up and
the wiring every agent workspace needs, and nothing that belongs to one project.

## The base image

`ghcr.io/cbundy/agent-stack/base` (source: [`images/base/`](images/base/), contract and
reference: [`images/base/README.md`](images/base/README.md)).

| It has | What for |
|---|---|
| Claude Code, codex, Node LTS, uv, gh, git | The agents and what they need to work in a repo |
| `dev-init`, `dev-doctor`, `dev-entrypoint`, `dev-login` | Start-up, a health check, and first-run logins without a shell |
| Claude Code with Remote Control (`dev-remote-control`) | A workspace you reach from claude.ai or the Claude app |
| agentsview session push, raw transcript archive push, opt-in OpenTelemetry | What the agents did, kept centrally |
| Hindsight memory client and hooks | A memory of each repo's past sessions, on once the runtime names a server |
| Coder CLI and `dev-restart-self` | Running as a Coder workspace |
| The `/persist` contract, `/shared`, `/run/secrets/dev-system` | Where logins and tool state live, and how secrets arrive |

It holds no secret, no server address and no checkout: the runtime supplies those. The same image
runs as a Coder workspace, a Kubernetes pod, a plain `docker run` and a desktop dev container.

## Building on it

A repo that needs its own tools starts its Dockerfile `FROM ghcr.io/cbundy/agent-stack/base:1`
and adds them. An image built on the base can also add start-up steps, health checks, stop steps
and persistence directories of its own by copying files into four drop-in folders, without
replacing the base's scripts: see
[Extending the image](images/base/README.md#extending-the-image).
[cbundy/dev-system](https://github.com/cbundy/dev-system)'s factory image is built that way.

The commands, paths and settings keep the dev-system name (`dev-init`, `DEV_*`,
`/usr/local/share/dev-system`). The image began in cbundy/dev-system, and every image, template
and repo that runs it knows them by that name.

## Working in this repo

Two commands, the same ones CI runs:

```sh
sh scripts/lint.sh   # shellcheck, node --check, JSON
sh scripts/test.sh   # every test that needs no container
```

The image is built and tested in containers by the `Publish base image` workflow on every pull
request that touches `images/base/`. See [`CLAUDE.md`](CLAUDE.md) for the rules agents follow here.
