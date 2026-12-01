# Share files

This page shows you how to share a host directory with the guest. Once it
is mounted, the guest reads and writes the directory's files as its own,
and you see its changes on the host as they happen. You need it to give
the guest input files, collect what it produces, or work on the same files
from both sides.

The files travel over 9p, the file protocol from Plan 9 that Linux speaks
as 9P2000.L, on vsock. The guest needs no disk and no network.

## Mount a directory

```erlang
ok = file:write_file("/tmp/share/hello.txt", <<"hello from the host\n">>),
ok = unkernel_beam:mount(Vm, "/mnt/host", "/tmp/share").
```

`mount/3` returns once the guest has mounted it. Then:

```erlang
{ok, #{stdout := <<"hello from the host\n">>}} =
    unkernel_beam:exec(Vm, "cat", ["/mnt/host/hello.txt"]),
{ok, _} = unkernel_beam:exec(Vm, "sh", ["-c", "date > /mnt/host/when.txt"]),
{ok, When} = file:read_file("/tmp/share/when.txt").
```

The guest path must be absolute, not `/`, and without `..`. Each guest path
holds one mount at a time; mounting another directory there answers
`{error, ebusy}`.

## Mount it read-only

```erlang
ok = unkernel_beam:mount(Vm, "/mnt/ro", "/tmp/share", #{read_only => true}).
```

The guest can read everything and change nothing: every write, create,
rename or delete answers `EROFS` ("Read-only file system") in the guest.

## Unmount

```erlang
ok = unkernel_beam:unmount(Vm, "/mnt/host").
```

The guest unmounts the path, and the host stops serving the directory.

## What the guest can reach

Only what is under the directory you shared.

- A symbolic link in the shared directory reaches the guest as a link, and
  the guest resolves it in its own file system. So a link to `/etc` in the
  share points at the guest's `/etc`, never the host's.
- Every request checks that no directory on its path has become a link. A
  guest that swaps a directory for a link to `/` cannot reach the host's
  `/` either.
- A mode, a size or times given to a link change nothing outside the
  share: a mode answers `EOPNOTSUPP`, a size `EINVAL`, and the times are
  left as they are. A size given to an open file goes to that file, even
  if its name has become a link since.
- Files are read and written with the rights of the Erlang node. The guest
  sees them owned by uid 1000, the distro images' user; changing an owner
  is ignored.

## Notes

- `df` shows no sizes for a mount: the host does not report free space.
- Hard links, device files and extended attributes are not supported; the
  guest gets `EPERM` or `EOPNOTSUPP`.
- A change on the host shows in the guest within about a second: `kwbox`
  mounts with `cache=readahead` and a one-second metadata timeout.
- `mount` and `unmount` run `kwbox 9p` and `umount` as root through the
  guest's terminal server, so they wait for it after a boot, as `exec`
  does. Pass `timeout` to wait less.
- A snapshot keeps the mount: the restored machine has it, served again
  from the same host directory, and a guest program's open files on it
  stay open ([Save and restore a machine](snapshots.md)).
