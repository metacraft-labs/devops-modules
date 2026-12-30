# The `git-hooks-explicit-integration` hook fails every commit from a shell whose `PYTHONPATH` names another pre-commit

|                 |                                                                                                                                                                              |
| --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Status          | open                                                                                                                                                                         |
| Recorded        | 2026-12-30                                                                                                                                                                   |
| Observed in     | `devops-modules` `d23a2edd79e8` (its dev shell's hook config `qs0qga35…-pre-commit-config.json`), a Linux server, a session started inside the `infra` dev shell             |
| Area            | `git-hooks/` explicit native-hook installer (`mcl-native-hook-installer`, `git-hooks-explicit-guard.py`) and its always-run self-test `git-hooks-explicit-integration`       |
| Reported impact | Every commit in this repo fails its pre-commit stage from such a shell, whatever it changes. A commit made from a clean environment on another host passes (`e12cd198854c`). |

## What happens

The hook builds a scratch repository under `$TMPDIR`, installs Reprobuild's
managed hooks into it, and runs the native installer. The installer then
fails in the guard:

```
RuntimeError: Unknown active hook or incompatible dispatcher: pre-commit.repro-local
```

The guard accepts `pre-commit.repro-local` only if it is byte-identical to
the reference shim in `mcl-native-hooks` (`wbx6mamx…`). The shim actually
written differs in two store paths:

```
< #!/nix/store/7n1hai8j…-bash-5.3p9/bin/bash
> #!/nix/store/i27rhb3n…-bash-5.3p9/bin/bash
< exec /nix/store/ilw6j6dr…-pre-commit-4.5.1/bin/pre-commit "${ARGS[@]}"
> exec /nix/store/dkbmb92k…-pre-commit-4.5.1/bin/pre-commit "${ARGS[@]}"
```

## Cause

The installer calls its own pre-commit (`ilw6j6dr…`) by absolute path, but
it does not clear the caller's `PYTHONPATH`. A shell that entered a Nix dev
shell carrying pre-commit has that build's `site-packages` on `PYTHONPATH`.
On that server it was the `infra` dev shell, with
`dkbmb92k…-pre-commit-4.5.1/lib/python3.13/site-packages`. Python imports
`pre_commit` from there, and pre-commit writes its shim from the location
of the module it imported. The self-test copies `os.environ` into the
fixture, so the variable reaches the installer.

Measured on 2026-12-30 with the hook's own store wrapper
(`n3gs6dva…-test-git-hooks-explicit-integration`):

- the host environment as is: exit 1, the error above, the same as on a
  clean checkout of `d23a2edd`;
- the same command with only `PYTHONPATH` removed: exit 0, `PASS: real Git
native/managed primary+linked execution; unchanged samples; certificate
refusal retained`.

So the failure comes from the host's environment, not from the tree being
committed. A real `mcl-install-own-hooks` run from such a shell would
install a shim that names the other pre-commit.

## Fix direction

- The native installer clears `PYTHONPATH`, `PYTHONHOME` and
  `PYTHONSTARTUP` (or runs pre-commit's Python with `-I`) before calling
  pre-commit, so the shim names the declared build whatever the caller's
  shell carries.
- The self-test adds a case that sets `PYTHONPATH` to a different
  pre-commit's `site-packages` and expects the same reference shim.
  Without the installer change, that case must fail with exactly the
  error above.

Until then, commit from such a shell with `PYTHONPATH` unset for the
commit (`env -u PYTHONPATH git commit …`). That changes the environment
the hooks run in; it skips no hook.
