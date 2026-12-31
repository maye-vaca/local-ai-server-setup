# Local AI server setup

Windows11 ARM64/x64 + WSL2 + native Docker Desktop + vLLM + a pinned Open WebUI
fork, optional private CAD/Open Terminal, and private-LAN HTTPS.

**Source implementation is not wipe/reinstall qualification.** New server/app
commits must be published before a clean host can acquire them. Hardware,
installer, full image build, CUDA/model, CAD/browser and remote-client checks
must pass on the actual replacement environment. No scripts promise automatic
driver installation, GPU partitioning, service resets or preserved personal data.

## Before wiping

Keep private designs/uploads, terminal home/CAD/member volumes, WebUI data and
associated original signing/encryption secrets outside the wiped disk if they
must survive. Preserve the Caddy CA volume including its private authority key
if clients must retain existing trust; the public certificate/ZIP alone cannot
restore the authority. Back up unpublished source/toolkit work and verify that
you can read the backup. Never put those materials in Git or chat.

Fresh accounts, keys, empty workspaces and a new CA can be generated instead;
that deliberately loses old data/trust unless restored separately. Model caches
and public hash-pinned wheels are downloadable, not substitutes for private-data
backup. Old GPU/idle/build receipts never qualify a new machine.

## Required outside-script prerequisites

1. Supported, serviced Windows11 ARM64 or x64, working network, access to a
   supported OEM recovery process and necessary account/recovery credentials.
2. PowerShell7.2+ and Git from official supported distributions; these scripts
   already require PowerShell and do not install either tool.
3. Firmware virtualization/SLAT and any nested-virtualization support. `WSL.ps1`
   diagnoses this and enables the required Windows features only on explicit
   Apply; it does not change firmware.
4. An OEM-supported Windows NVIDIA driver for the actual GPU/architecture.
   Scripts require `nvidia-smi` and actual CUDA/vLLM kernel success. Do not
   substitute a Linux/DGX driver recipe for a Windows ARM host.
5. For Qwen4, independently establish the OEM GPU partition and WSL memory
   allocation. The profile requires >=120GiB installed, >=54GiB dedicated GPU,
   >=56GiB Windows usable, and >=31GiB Linux total/>=28GiB available at loading.
   No verified public OEM slider/partition restore recipe is included. Stop if
   you cannot establish the supported procedure; do not add overlapping memory
   reports or reuse old measurements.

Official references:
[PowerShell on Windows](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows),
[Git](https://git-scm.com/downloads/win),
[Windows WSL](https://learn.microsoft.com/windows/wsl/install),
[WSL memory configuration](https://learn.microsoft.com/windows/wsl/wsl-config),
[Docker Windows requirements](https://docs.docker.com/desktop/setup/install/windows-install/),
[NVIDIA CUDA on WSL](https://docs.nvidia.com/cuda/wsl-user-guide/index.html).
These general references do not establish support for a particular OEM GPU.

Docker acquisition uses the latest official native HTTPS installer, valid
Docker Inc Authenticode and immediate signature/hash recheck. Existing installs
are retained, not upgraded/reset. Windows feature elevation, Docker license/UI,
Linux/WSL engine selection and manual restarts remain the operator's decisions.
Docker ARM support/Early Access, enterprise licensing and current Windows
servicing must be checked against current vendor guidance. WSL2.1.5+ and
Automatic LanmanServer are required. Compose baseline is2.20+, selected
`!reset`/`!override` overlays need2.24.4+, and every selected configuration must
pass quiet validation. Never print expanded Compose/env/argv.

## N1X integrated-GPU walkthrough (observed machine)

This records the **user-identified N1X silicon on Windows ARM64**, with observed
SM121 GPU execution. It is not a verified manufacturer/model support matrix or
a complete OEM recovery recipe.

1. **Establish Windows/WSL/Docker first.** Windows prerequisites were enabled
   and the operator restarted; native Docker Desktop ARM64 then ran Linux
   containers through WSL2, without a separate Ubuntu distro. WSL 3.0.5 was
   recorded initially and 3.1.0 later, not one version for every result.
   Startup recovery also used a bounded Docker Desktop restart without data
   reset. For a repeat setup, follow the WSL-only and Docker verification stages
   in the [clean sequence below](#clean-small-profile-sequence); they do not
   restore firmware or GPU allocation.
2. **Prove the actual driver/container stack.** The observed Windows NVIDIA
   driver was 621.14; container PyTorch used CUDA 13.5 and vLLM
   `0.36.0rc1.dev409` from the official cu135 nightly image. These are historical
   compatibility observations, not minimum versions or instructions to install
   a Windows CUDA toolkit/Linux NVIDIA driver. `Setup.ps1 -Stage Probe` passed
   real CUDA tensor/vLLM custom-kernel checks; small-model direct text/vision
   and the authenticated WebUI route also passed. Keep the digest-pinned
   `VLLM_IMAGE` in `Setup.ps1`/`.env.example`, not an unreviewed latest tag.
3. **Trial the pinned Qwen4 profile.** Memory/registration checks and a bounded,
   filled 2 GiB GPU allocation passed, all 33 FP8 shards were downloaded, and the
   first Qwen4 trial succeeded with the initial reported 64 GB GPU allocation.
   It did **not** require the later slider change. Use `Qwen4.ps1`'s
   `Inspect`, `Download`, `Trial`, `Verify` stages and the model/revision in
   `compose.qwen4.yaml`, rather than reconstructing arguments from old logs.
4. **Adjust only when the measured host gate requires it.** A later reactivation
   refused the 24 GiB Windows free-memory gate. The user manually changed the
   GPU allocation slider and restarted Windows. Subsequent dedicated-GPU
   reporting was 55 GiB, Windows usable memory 71.48 GiB, and the measured device
   budget 46.08 GiB. These are observations, not universal allocation targets.
   The exact utility name, slider/menu path, supported driver acquisition and
   firmware procedure were **not captured**; establish those through the actual
   device's supported OEM process before depending on a reset.
5. **Recheck after allocation/restart.** Filled allocation, direct text/image,
   automatic tool execution and three queued requests passed again. After
   signing in again, authenticated WebUI Qwen4 text/image checks passed.
   Restoring the small profile was also used before CAD work, then Qwen4 was
   reactivated. Later operation used a 65536-token context and GPU utilization
   0.42: a separate profile, not the initial trial configuration or a universal
   N1X sizing rule.

The physical pool was 128 GiB. NVML's dedicated carveout, CUDA's approximately
117.8 GB combined report, Windows usable RAM and Docker/Linux memory are
different views of that pool, **not additive VRAM plus RAM**. Linux VM memory
also consumes Windows headroom. On a repeat setup, regenerate `Probe`/Qwen4
`Inspect` evidence; never reuse old receipts or the 46.08 GiB budget. In addition
to the hardware gates above, `Trial` requires 24 GiB Windows free and Linux
>=31 GiB total/>=28 GiB available after stopping the small model; `Download`
requires 110 GiB free disk. Review memory manually rather than bypassing gates
or silently editing global `.wslconfig`.

These are historical proof-of-life results, not full-image or wiped-machine
qualification. Scripts do not install OEM drivers, automate the allocation
slider/BIOS, or guarantee that a reset preserves those settings. Operator
prerequisite and allocation-related restarts were recorded, but an exhaustive
reboot sequence was not.

## Clean small-profile sequence

Use a **published** server revision containing this implementation. Run from its
own folder; do not copy the live deployment directory wholesale.

```powershell
.\Setup.ps1 -Stage Inspect
.\WSL.ps1 -Stage Inspect
.\WSL.ps1 -Stage Apply -Elevate
# If exit3010/restart_required: save work, restart Windows manually, rerun Apply.
.\WSL.ps1 -Stage Verify
.\Docker.ps1 -Stage Install
# Open Docker Desktop yourself; review license and native Linux/WSL2 engine.
.\Setup.ps1 -Stage Configure
.\Docker.ps1 -Stage Verify
.\WebUI.ps1 -Stage Inspect
.\WebUI.ps1 -Stage Acquire
.\WebUI.ps1 -Stage Build
.\WebUI.ps1 -Stage Verify
.\WebUI.ps1 -Stage Select
.\Setup.ps1 -Stage Probe
# Only after actual native CUDA/vLLM kernels, memory and disk fit pass:
.\Setup.ps1 -Stage Download
.\Setup.ps1 -Stage Start
# Create first administrator locally at http://127.0.0.1:3000, then:
.\Setup.ps1 -Stage LockSignup
.\Setup.ps1 -Stage Verify -DirectOnly
```

### WSL/virtualization scripting boundary

`WSL.ps1` alone performs **no Docker install/restart, distro installation or
conversion, GPU allocation, BIOS automation or automatic Windows reboot**.
Inspect is read-only. Apply requires administrator PowerShell or explicit
`-Elevate` and a user-approved Windows elevation prompt. If another administrator
account supplies elevation, system features/MSI are handled there, but the
default version2 is configured afterward in the original caller's user context.
Existing distro versions and default distro selection are never changed.

Only `Microsoft-Windows-Subsystem-Linux` and `VirtualMachinePlatform` are
enabled, with `/All /NoRestart`. Pending feature or installer restarts produce
exit3010 and `.state\wsl-prerequisites.json` resume instructions. A rerun before
the recorded boot changes cannot incorrectly clear that requirement.
Firmware/SLAT off or unknown needs OEM/manual investigation; an already detected
hypervisor is reported separately, not proof of native WSL/GPU execution.

Compatible WSL>=2.1.5 is retained without upgrade. Missing/legacy versions use
the native ARM64/x64 official Microsoft/WSL3.0.5 MSI, exact published SHA256,
Valid Microsoft Corporation Authenticode and an immediate pre-execution
signature/hash recheck. HTTPS redirects are limited to official GitHub asset
hosts. Installer and native calls have timeouts; failures never produce a ready
receipt. No separate Ubuntu distro is required for Docker Desktop.

Verify checks features, supported WSL version, caller default2 and bounded
`wsl --status` metadata. It does not launch a distro or qualify Linux kernels,
Docker memory, CUDA, models or clients. Existing `%UserProfile%\.wslconfig` is
read only for memory warnings; no host-wide allocation is selected or overwritten
and no `wsl --shutdown` is issued. Qwen4 still requires actual Linux>=31GiB total/
>=28GiB available and Windows/model/GPU headroom. After opening Docker yourself,
run `Docker.ps1 Verify`, then `docker info --format '{{.MemTotal}}'` for the
actual VM ceiling in bytes; model Probe/Trial checks measure the remaining fit.
Review global memory settings manually using the official WSL configuration
[reference](https://learn.microsoft.com/en-us/windows/wsl/wsl-config),
preserving unrelated settings and scheduling any shutdown yourself.

`Setup.ps1 InspectWSL/ApplyWSL/VerifyWSL` delegate to this same implementation.
Legacy `WindowsFeatures` enables features only in administrator PowerShell.
Legacy `Prerequisites` deliberately still includes Docker installation after
WSL succeeds; use `WSL.ps1` or `ApplyWSL` for this WSL-only request.

`Configure` generates random ACL-protected secrets and selects the exact local
fork tag derived from `webui-runtime/source.json`. Existing configs are preserved;
explicit `WebUI Select` accepts only recognized prior/current image selections.
`.env.example` is a reference, not deployable credentials.

Acquire fetches the exact public fork SHA into ignored `.state/webui-source`,
checks its clean revision and supported interface/build/test closure, and
never vendors the backend into this repository. Build runs the fork's complete
Dockerfile; it needs public base images/package networks, disk/memory and may
download embedding/audio build assets. It is not an offline build. Verify uses
bounded nonroot/read-only/no-network regression execution, disposable data and
the mounted policy. Missing/failed/skipped suites block Select. Receipts bind
repository/SHA/platform/imageID/policy hash. Startup checks that binding and
uses `--pull never`; it never registry-pulls a local image or silently falls
back to upstream. No image build, model download or service execution was
performed while implementing these scripts.

For an existing deployment, `WebUI Apply -AllowRestart` requires a verified
image, explicit maintenance permission and matching active provider alias/window.
It restarts only WebUI with no dependencies/build/pull. This is not a generic
rollback/data restoration mechanism or automatic upgrade across app schemas.
Use backups and a separately reviewed recovery plan; rotation/recovery remains
unqualified.

The small profile still requires >=32GiB system RAM and24GiB GPU-visible memory,
non-additive shared-memory proof and55GiB free disk at Download. Qwen4 is an
explicit separate `Inspect`, `Download`, `Trial`, `Verify`, `Restore` workflow;
hardware budgets, checkpoint/vLLM compatibility and `--trust-remote-code` must
be independently reviewed. No global WSL/GPU allocation is silently changed.
Full browser/provider-route verification needs an existing local user's token
or the signed-in `checks/verify-webui.js`; do not publish tokens.

## CAD wheels and private terminal

The six Cad dependencies are version/hash pinned in `cad-runtime/requirements.txt`.
For an existing approved wheel folder (for example an external backup drive):

```powershell
.\Terminal.ps1 -Stage ImportDependencies -WheelSourcePath E:\
.\Terminal.ps1 -Stage Configure -Variant Cad
.\Terminal.ps1 -Stage Build
.\Terminal.ps1 -Stage Start
.\Terminal.ps1 -Stage Verify
```

Import verifies the entire package-specific platform/hash set before copying
only those wheel filenames into ignored `cad-runtime/wheels`; it preserves
originals and refuses mismatched existing destinations. It needs no env/Docker,
installs nothing, and copies no other external-drive contents. Do not commit
wheel binaries. For public acquisition use `ListDependencies` then
`DownloadDependencies`; metadata/downloads accept only matching official PyPI
files and hashes. The Cad image installs this wheelhouse offline with
`--require-hashes`. Its Open Terminal base image must still be acquired.
Core builds shell/files/browser only, not CAD.

Normal Cad already includes NetworkX. Historical graph-maintenance stages are
restoration-bound to an old local image and authenticated idle receipt; do not
use them as the clean-machine bootstrap. Terminal health/synthetic geometry
does not qualify a CAD agent, private member isolation or fabrication safety.
A reviewed Solid toolkit/design checkout is a separate optional input, never
bundled. ShareRepository is deliberate host read/write access.

## LAN, clients and remaining gates

After local signup lock: inspect one intended physical default-route RFC1918
IPv4 adapter, `ConfigureLan`, loopback-only `PreviewLan`, explicit administrator
`EnableFirewall`, then `StartLan`. Windows Private classification/firewall and
stable addressing are operator-owned. New CA/leaf/client delivery is generated;
confirm root fingerprints independently and use normal platform TLS.
No model/terminal ports should be exposed to clients.

The known new-leaf TLS readiness race remains: a failure is not successful
activation. Stop and inspect; never weaken TLS or blindly recreate the proxy.
DHCP/network migration needs explicit approval, root preservation, SAN/chain,
Compose binding/CORS/client URL and narrow Private firewall review.
Remote-client and fresh-machine HTTPS qualification remain outstanding.

## Offline source checks / ownership

```powershell
.\checks\Test-DockerSetup.ps1
.\checks\Test-LanStartup.ps1
.\checks\Test-WebUIPackaging.ps1
.\checks\Test-CadWheels.ps1
.\checks\Test-WslSetup.ps1
```

These source/mock checks perform no installers, downloads, image builds or live
services. Their success is not clean-machine qualification.

Server scripts/policy/Compose belong here; generic application interface/fixes
belong to [maye-vaca/open-webui](https://github.com/maye-vaca/open-webui).
Private toolkit/designs, secrets, env/state, CAs/client bundles, weights, wheels,
logs/databases and generated artifacts stay excluded. Preserve upstream
Open WebUI license/notice/branding obligations and separately review Docker,
Open Terminal, Caddy, vLLM, model and wheel licenses; a hash pin is not a license.
