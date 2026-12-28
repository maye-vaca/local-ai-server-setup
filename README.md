# Local AI server setup

Windows + WSL 2 + Docker Desktop setup source for vLLM, Open WebUI, a private
Open Terminal CAD workspace, and opt-in private-LAN HTTPS access.

This is a **sanitized source import**, not a qualified clean-machine release or
authorization to install, download, build, restart, migrate, or expose services.
The initial repository commit contained no tracked starter README or license.
Source was imported per file from a read-only local deployment folder without
Git history; copies were SHA256-compared before repository-only sanitation.
Deployment receipts and machine state were not imported. Historical local
successes are not portable guarantees.

## Scope and ownership

| Included source | Purpose |
|---|---|
| `Setup.ps1`, `Docker.ps1`, `docker-setup.ps1`, `compose.yaml`, `checks` | OS/WSL/Docker prerequisites, pinned small-model configuration, probes and checks |
| `Qwen4.ps1`, `compose.qwen4.yaml` | Explicit large-model trial and small-model restoration |
| `Terminal.ps1`, `cad-runtime`, terminal/repository Compose overlays | Private terminal packaging, hash-locked CAD dependencies, optional designated checkout mount |
| `Access.ps1`, `lan-network.ps1`, `compose.lan.yaml`, `clients` | Physical-LAN discovery, HTTPS preparation, narrow firewall administration, client launchers and member provisioning |
| `WebUI.ps1`, `webui-runtime` packaging only | Historical local overlay build/verification/activation interface; external application source required |

Generic Open WebUI application changes belong to
[maye-vaca/open-webui](https://github.com/maye-vaca/open-webui), not this repository.
No `open_webui` application tree or application regression suites are vendored.
Solid adapter/toolkit/design source belongs to its separate repository and is
not included. Repository sharing is opt-in via `Terminal.ps1 -RepositoryPath`;
the compatibility mount `/workspace/solid-sidekick` is not bundled source or
permission to mount another user's work.

Excluded: actual env files, `.state`, credentials, keys and certificates
(including public trust bundles), client archives, accounts/chats/databases,
private CAD workspaces/designs, model weights, wheels/vendor binaries, caches,
logs, receipts, build outputs, and experiment/evidence packages. Only sanitized
source and `.env.example` are tracked. Never copy the deployment folder wholesale.
The ignore rules are a safety net, not a substitute for reviewing staged content.

## Operator-controlled setup

Use PowerShell 7.2+ on supported Windows 11 ARM64 or x64. Read each stage before
running it. The intended small-profile sequence, **not executed by this import**:

```powershell
.\Setup.ps1 -Stage Inspect
.\Setup.ps1 -Stage Prerequisites
# Open Docker Desktop yourself; review license/WSL/Linux mode and restart manually if needed.
.\Setup.ps1 -Stage Configure
.\Docker.ps1 -Stage Verify
.\Setup.ps1 -Stage Probe
# Only after architecture, actual CUDA/vLLM kernels, RAM and disk fit are established:
.\Setup.ps1 -Stage Download
.\Setup.ps1 -Stage Start
# Create the first administrator yourself at http://127.0.0.1:3000.
.\Setup.ps1 -Stage LockSignup
.\Setup.ps1 -Stage Verify -DirectOnly
```

`Configure` generates random keys with user/SYSTEM-only ACLs and preserves an
existing configuration. `.env.example` is a reference, not deployable credentials.
The conservative small profile requires at least 32 GiB system RAM and 24 GiB
GPU-visible memory; container execution and a non-additive shared-memory budget
are additional gates. Model/driver/kernel compatibility is not proved by Docker
readiness or `nvidia-smi`. `Download` requires disk headroom; `Start` uses offline
model state and a matching local download receipt. Do not copy another machine's
receipts to bypass checks.

Full WebUI-route verification needs a locally supplied existing user's token or
`checks\verify-webui.js` in that user's signed-in browser; never paste tokens into
chat or publish them. Browser/runtime checks make real requests and are not
offline tests. `Setup.ps1 -Stage Stop` preserves volumes and configuration.

### Docker policy

A recognized existing Docker Desktop installation is retained: no forced
upgrade, reset, uninstall, silent model/profile selection or license acceptance.
On a clean host the Docker step downloads the latest native official installer
over HTTPS, checks valid Docker Inc Authenticode, and rechecks signature and hash
immediately before execution. The URL is deliberately not version-pinned;
SHA256 is acquisition provenance, not publisher authentication. Installer UI,
elevation, license and any manual restart remain the operator's decisions.

WSL 2.1.5+, supported Windows 11 build 22631+, virtualization/SLAT, host memory
and the Automatic Windows Server service are checked. Independently review
current Microsoft servicing, Docker ARM64 support/Early Access status, enterprise
licensing and driver support before use.

Verification requires the local `desktop-linux` named-pipe Linux/native engine.
Baseline Compose requires 2.20.0+; selected `!reset`/`!override` features require
2.24.4+. Later parsed versions still must pass quiet validation of the **exact**
files, env files and profiles. Pass all intended overlays in order; no active
deployment is inferred. Shell profiles are temporarily suppressed/restored and
env-defined profile selection is rejected. Never print expanded Compose/env/argv.

```powershell
# After separately preparing and approving the Qwen4 budget:
.\Docker.ps1 -Stage Verify -ComposeFiles compose.yaml,compose.qwen4.yaml `
    -EnvFiles .env,.state\qwen4.env -Profiles qwen4-tools
```

Qwen4 is opt-in, not a default or silent upgrade. Its hardware-specific gates,
60+ GB checkpoint, pinned revision, `--trust-remote-code`, vLLM parser/kernel
support and model license need independent review. Trial/download/build work
must be sequential. `Restore` restores the small profile; it is not generic
recovery or proof of a safe rotation procedure.

## Private terminal packaging

`Terminal.ps1 -Stage Configure -Variant Core` selects shell/files/browser only;
Cad selects geometry dependencies in `/opt/cad-venv`. Core does not qualify CAD.
Each variant needs an explicit local build before Start; local image tags are
not available from a public registry on a clean host.

For Cad, `ListDependencies` queries official PyPI metadata without installing;
`DownloadDependencies` is the reviewed public acquisition path. It accepts
architecture-matching Python 3.12 wheels from `files.pythonhosted.org` only when
their SHA256 matches the package lock. Build verifies the cached wheels and
installs offline with `--require-hashes`. Availability and architecture coverage
of the pinned packages have **not** been qualified by this import. Missing or
mismatched public wheels block bootstrap: do not copy private/vendor binaries,
disable TLS, change policy, or use an unapproved mirror to make the host work.
The upstream Open Terminal image and its browser/runtime prerequisites also
require separate acquisition and qualification.

`Verify` generates synthetic workspace evidence and exercises the terminal API;
`checks\verify-terminal-webui.js` separately exercises authenticated browser
routes. Neither establishes CAD-agent reliability, private multi-member
isolation, physical fit or fabrication safety. A reviewed toolkit must be
supplied separately for Guide/member workflows.

The graph maintenance stages are **restoration-bound historical tooling**:
they require a particular local base image ID, wheel, authenticated idle receipt
and exact runtime binding. They are not a portable fresh-machine installer.
Those excluded artifacts/receipts cannot be reconstructed from this repository.

## LAN and client policy

LAN access is opt-in. `Access.ps1 Inspect` selects one active physical
default-route RFC1918 IPv4 adapter; ambiguity requires an explicit `-LanAddress`.
No personal IP is a repository default. Windows network classification stays
user-owned; activation requires a trusted Private network and enabled firewall.
After local setup/signup lock, inspect the staged sequence `ConfigureLan`,
`PreviewLan` (loopback-only), `EnableFirewall` (explicit administrator action),
then `StartLan`. This sequence changes services/firewall only when deliberately
invoked; importing the source authorizes none of it.

Only HTTPS TCP443 on the chosen address/subnet/Private profile is intended for
clients. Inference and terminal ports are not exposed. Keep the generated local
CA root and confirm its fingerprint through an independent trusted channel.
Clients use the exported launchers and public CA only, their own WebUI account,
and normal platform TLS validation; never bypass certificate warnings. Public
CA/client bundles are machine-specific delivery artifacts, not repository files.
Guest-network isolation, sleeping hosts and client/browser trust stores can
prevent access; remote client qualification remains unperformed.

Startup warnings compare physical network/address/identity with saved state but
**never auto-migrate** certificates, Compose bindings, CORS or firewall rules.
DHCP/network changes need an explicitly approved migration preserving the root,
strict new IP SAN/chain checks, exact narrow Private firewall scope and updated
client URLs. Changing one bind variable is insufficient. `StartLan` still has a
known new-leaf readiness race: a strict TLS failure is not successful activation;
do not weaken validation or blindly retry/recreate the proxy.

## Offline source checks and qualification limits

Run only from an isolated checkout, not the live deployment directory:

```powershell
pwsh -NoProfile -File .\checks\Test-DockerSetup.ps1
pwsh -NoProfile -File .\checks\Test-LanStartup.ps1
pwsh -NoProfile -File .\checks\Test-WebUIPackaging.ps1
```

The first two use mocked infrastructure and named disposable scratch paths.
The packaging check rejects missing external application inputs without
contacting Docker or creating runtime state. They do not execute installers,
download models, build images or start services.

No clean-machine/real installer, GPU/model, CAD runtime, HTTPS migration,
remote-client, rotation or recovery qualification is claimed. Known
local-overlay pull-path, restoration-only CAD bootstrap, rotation-profile and
contradictory recovery-instruction audit blockers remain unresolved. Recovery,
rotation, Workflow, acceptance and experiment scripts were deliberately not
imported; this source import is not authorization to repair unrelated defects.
See [WebUI packaging prerequisites](webui-runtime/README.md).

## Licenses and redistribution

No license grant is inferred for imported source or for third-party dependencies.
Upstream Open WebUI source/image license and branding/notice requirements must be
reviewed before supplying or distributing application overlay inputs. Open
Terminal, Docker, Caddy, vLLM, model weights/remote code and Python dependencies
retain their respective upstream terms; image/hash pins do not establish
redistribution permission. No third-party application code, weights, wheels,
private toolkit source or generated design content is included here.
