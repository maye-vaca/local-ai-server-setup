# WebUI packaging prerequisites

This directory contains server-owned packaging only. Its Dockerfile checks
baseline source hashes against the pinned upstream Open WebUI 0.14.3 image
before replacement and includes a disposable-database regression runner.
It does **not** include `open_webui` application patches or their `tests`.
`WebUI.ps1` rejects Build/Verify/Apply when that external closure is missing,
before contacting Docker or creating runtime state.

The separate [maye-vaca/open-webui](https://github.com/maye-vaca/open-webui) fork
is the application destination. Known local, **unpublished** correctness work:

| Local branch | Local commit |
|---|---|
| `fix/compaction-checkpoint-accounting` | `b890fed9fca42e7d320f5aa3a4aae2e9cd1df52a` |
| `fix/lifecycle-persistence` | `117b5d3ba6712054e10d5be658ac504473dd7b46` |

Both have the independent base
`8f8ff29b4c6e869049ccc915b2d73ab5ff3f03d4`.
These are provenance references supplied with this import, **not downloadable
remote refs**, not a combined integration branch and not an overlay release.
They must not be assumed equivalent to the historical deployed
`local-ai-server/webui:0.14.3-cadfix2` image or to current loose deployment source.
Historical README/receipts disagree about later correction activation; this
import does not resolve that evidence or certify a new build/deployment.

Do not clone/copy an entire deployment backend into this server repository.
Before using this historical packaging interface, separately review licenses,
upstream notices/branding, the exact baseline, and integration of both independent
patches. Explicitly supply the reviewed, matching application files and regression
suites as **untracked local build inputs** at `open_webui` and `tests`, preserving
the upstream license/notice obligations in the resulting artifact. The required
file-presence guard is not a license, provenance or integration verifier.
Baseline hashes and the isolated regression runner remain additional gates.
An incomplete or mismatched integration must block packaging, not be filled
with unrelated/private source or represented as a public patched image.

Build/Verify are opt-in local image work; Apply requires explicit maintenance
approval and restarts only WebUI. Receipt source/image bindings must correspond
to the actual reviewed inputs. The historical local tag is mutable and has no
public pull path. `Setup.ps1 Start` unconditionally pulls the selected WebUI image;
selecting a local-only overlay therefore remains a known bootstrap blocker.
Do not run that path with a private local tag or silently substitute upstream.

Rollback selects the pinned **upstream** image, not the previous overlay,
removes all overlay fixes and does not restore chat state. Recovery and rotation
instructions are not provided as a qualified procedure here. No deployment,
push, combined application commit, runtime build or service change was performed
by this import.
