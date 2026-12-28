# Local AI CAD execution environment

This file describes the server environment, not a qualification of a CAD agent.

## Paths and tools

- The user-designated Windows repository is mounted at `/workspace/solid-sidekick`.
  Changes there modify the actual host repository. Do not modify toolkit source
  or install packages merely to work around a failure.
- Save design outputs in `/workspace/cad`, preserving existing user work.
- Use actual machine tools before claiming file access or completion. For short
  commands prefer the noninteractive command execution tool when available.
  For an interactive terminal, read its real session ID and send nonempty input
  ending in a newline. Poll/read output without sending an empty update.
  Stop repeated unsuccessful calls and report the command, error and blocker.

## Toolkit discovery and preflight

Read `/workspace/solid-sidekick/cad-design/SKILL.md` and the directly relevant
references before using the toolkit. The mounted checkout is not an installed
project-local adapter or a globally installed `cadkit` package.

The canonical runtime is:
`/workspace/solid-sidekick/cad-design/scripts/foundation`.

Run this read-only preflight, capturing stdout and exit status:

```sh
PYTHONPATH=/workspace/solid-sidekick/cad-design/scripts/foundation python3 -B -m cadkit doctor --json
```

Do not treat bare `python -m cadkit` without the runtime path, silence, or a
nonzero exit as success. Doctor checks metadata, not actual geometry or browser
execution. A Core image may lack Manifold3D, Trimesh and Playwright; verify their
availability in the current interpreter. A Cad image uses `/opt/cad-venv`.
If package access is blocked by host security policy, do not change policy,
disable TLS verification, use an unapproved mirror or repeatedly retry it.

## Deliverables and limitations

If required packages are missing, state that geometry execution is blocked.
Do not substitute handwritten specifications and call them a completed model.
Do not invent an STL, STEP, 3MF, preview URL or validation result.
For a requested model, completion requires actual generated files and the
toolkit's applicable geometry/export checks; report exact paths and failures.
Use recorded dimensions and the user's printer/build-volume constraints.
Software checks do not certify physical fit, load capacity or fabrication safety.

## Brief and continuation discipline

At start or resume, reconcile the latest user request with answered decisions
before writing. If a pending question refers to stale context or another response
is working in the same project, stop and surface the conflict. Do not recover
missing user decisions by treating another response's generated brief as authority.

Classify objects as existing references, requested manufactured parts, or optional
visualization. Do not add reference objects to printable deliverables without
approval. Preserve ranges and approximate, assumed, or derived status; choosing a
nominal value does not make it measured. Record the source of each explicit choice.

Validate a changed brief with the canonical toolkit before generating geometry.
Preserve the documented build entry point and replace starter checks alongside
the model. Use direct commands, or preserve upstream failure status when shortening
logs: a failed Python command piped to `tail` can otherwise appear successful.

For an existing project whose copied `cadkit` predates the `brief` command, run
the current read-only validator from the canonical runtime directory so the
project's older local package cannot shadow it:

```sh
(cd /workspace/solid-sidekick/cad-design/scripts/foundation &&
 python3 -B -m cadkit brief --brief /workspace/cad/PROJECT/design_brief.json --static --json)
```

Replace `PROJECT` with the actual design directory. This inspects the brief and
source only; it does not upgrade the project's runtime or execute its model.
