# Features to come

This page lists work that is known and not done yet, and where each piece
would start. Read it before you pick one up, and remove an entry once its
work is merged.

## Test a machine prepared once on CI

[Save and restore a machine](snapshots.md) shows how to prepare Alpine
once (`apk add jq`, then a snapshot) and start it from the file. It was
run by hand, not on CI: it needs the internet and minutes of `apk` work on
the emulated machine. Of four runs, one failed after the snapshot was
written, and its output was not kept; the three after it passed. A CI case
would go in `test/uk_distro_SUITE.erl`, behind a timeout long enough for
`apk` on a hosted runner, and keep the console of a failed run.

## Keep shared directories across a restore

A snapshot is refused while a host directory is mounted,
`{error, {mounted, Paths}}`: a restored kernel resets its vsock
connections, and a 9p mount rides on one. Upstream keeps them. Its host
answers `wasm_driver_vsock_keep(guest_port, host_port)` for each 9p
session, and the snapshot carries what the session held. Here that import
answers 0, keep nothing (`absent/1` in `uk_host`), and `uk_9p` would need
to save and restore its sessions.

## Restore without copying the memory

A restore writes every saved page into a fresh memory (`restore_memory/2`
in `uk_vm`). erlang_wasm can lay a memory over an image without copying
it, and copy a page only on its first write (`wasm_memory:with_image/4`,
which `wasm:restore/3` uses). A restore would then cost the pages the
machine writes, not all the pages in the file. It needs the kernel's
imported memory to be created over an image.
