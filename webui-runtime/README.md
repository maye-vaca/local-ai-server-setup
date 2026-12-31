# Pinned fork and server-owned policy

`source.json` pins the complete public `maye-vaca/open-webui` fork at an exact
commit. `context-budget-policy.json` is operator configuration owned here,
not copied into the application package. Compose mounts it read-only at
`/etc/local-ai/context-budget-policy.json` and sets
`CONTEXT_BUDGET_POLICY_FILE` to that absolute path.

The supported app interface is `open_webui.utils.context_budget`: configured
missing/invalid files fail explicitly. The CLI validates the actual mounted
file; unset env disables the opt-in application interface, but the server
deployment always supplies it. Models not covered by the policy retain normal
app behavior. Qwen4 and its explicit aliases retain the historical scoped
65536 window,32768 trigger,40960 cap,4096 default/summary output,8192 maximum
output and estimation margin. This is bounded estimated admission, not exact
tokenizer certification, hidden-state allowance or universal interpreter/legacy
admission.

```powershell
.\WebUI.ps1 -Stage Inspect
.\WebUI.ps1 -Stage Acquire
.\WebUI.ps1 -Stage Build
.\WebUI.ps1 -Stage Verify
.\WebUI.ps1 -Stage Select
# Existing deployment only, after explicit maintenance approval:
.\WebUI.ps1 -Stage Apply -AllowRestart
```

Acquire retrieves the exact public SHA into ignored state and refuses dirty or
mismatched source. Missing app interface/tests block all later work: a merged
old fork without the external interface is insufficient. The new interface
commit must be published before clean-machine acquisition; a local commit is
not a downloadable artifact. No application source/tests or historical backend
overlay are vendored here.
Failed public fetches can be retried in an empty initialized acquisition folder;
existing source/refs/dirty checkouts are preserved and rejected, not reset.
Acquisition configures Git long-path support only in its own checkout so nested
Windows worktrees do not silently omit long migration filenames.

Build uses the fork's root Dockerfile/locks/license and networked dependencies;
it is not the old0.14.3 overlay or an offline build. Verify loads the real
mounted policy through the app CLI then requires nonempty, successful,
unskipped policy/compaction/lifecycle suites with disposable DB/data and no
network. Build alone never permits image selection. Repository/SHA/platform,
imageID and policy hash are bound in an ignored receipt. Changing any requires
fresh verification.

Select changes only the recognized image setting in `.env`, retaining its ACL
and other secrets; it does not restart services. Apply also requires the
active provider's exact known alias/window and explicit restart permission,
then recreates only WebUI, checks its actual imageID, and never pulls/builds
or restarts inference/terminal. Failed activation leaves the selected config
for deliberate inspection; there is no automatic rollback or app data repair.

Setup/terminal/Qwen/LAN WebUI starts require a matching verified local-fork
receipt and use no-pull/no-build. Historical cadfix tags are recognized only
for explicit migration selection, never as a public bootstrap artifact.
Preserve backups for existing data and review app schema migration separately.
Real image build, provider summaries/tool loops and clean-machine runtime
qualification are separate approved execution steps, not source-test claims.
