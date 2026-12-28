# Private member CAD workspace

Save designs, scripts and exports under `/workspace/cad`. This directory and
your home are private to this member's terminal container, not to an individual
chat or browser tab. Server/Docker administrators can still access them.

The approved CAD toolkit is read-only at
`/workspace/solid-sidekick/cad-design`. The rest of the administrator's checkout,
existing designs, host drives and client-computer files are not mounted here.
Upload client files deliberately through WebUI. Do not edit the toolkit, install
packages around policy blocks, or claim access to paths without using tools.

Read `/workspace/solid-sidekick/cad-design/SKILL.md` and the relevant references.
The toolkit is source, not a globally installed `cadkit` package. Preflight:

```sh
PYTHONPATH=/workspace/solid-sidekick/cad-design/scripts/foundation python3 -B -m cadkit doctor --json
```

Use the existing CAD interpreter and dependencies. A healthy server or successful
doctor check does not qualify a generated design. Produce real geometry files
and apply the toolkit's applicable geometry/export checks before claiming a
completed model. Software checks do not certify physical fit, load capacity or
fabrication safety.

Preview servers should bind to container loopback; use the machine Browser pane
or authenticated WebUI file previews, not a new exposed host port. This terminal
has an internal network for WebUI access, not general Internet access.

Before writing at start/resume, reconcile the latest request and answered choices.
Surface stale-question or competing-writer conflicts instead of trusting another
response's generated brief as user authority. Distinguish existing references
from requested manufactured parts; never silently print replacements.
Keep approximate/range/derived provenance and sources, not invented measurements.
Run canonical brief validation before geometry, retain the documented build entry
point, and replace starter checks with design-specific checks. Preserve command
failure status when shortening logs; a pipeline's final zero is not proof that
the upstream operation succeeded.

If an older project's copied `cadkit` lacks `brief`, use the current read-only
validator from the canonical runtime directory, with an absolute `--brief` path:
`(cd /workspace/solid-sidekick/cad-design/scripts/foundation && python3 -B -m cadkit brief --brief /workspace/cad/PROJECT/design_brief.json --static --json)`.
Replace `PROJECT`; this does not execute the model or upgrade its copied runtime.
