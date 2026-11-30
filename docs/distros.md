# Boot a distro

This page shows you how to boot Alpine or Debian instead of the base
shell, and how to keep what you change in it from one boot to the next.
You need it when the programs you want are a distro's packages, or when
the guest's changes must outlive the machine.

The distro is a disk image the guest mounts read-only, as the lower layer
of an overlay root. Your changes go to the upper layer: a file on the host
when you give the machine a data disk, guest memory otherwise, lost when
the machine stops.

## Fetch an image

```sh
make alpine    # priv/alpine.erofs, 4 MB
make debian    # priv/debian.erofs, 78 MB
```

Both come from the unkernel release that goes with the kernel, and are
checked against that release's index, size and SHA-256, before they take
their name.

## Boot it

```sh
make run DISTRO=alpine
```

From Erlang:

```erlang
{ok, Vm} = unkernel_beam:boot(#{distro => alpine}),
{ok, #{stdout := Release}} = unkernel_beam:exec(Vm, "cat", ["/etc/os-release"]).
```

`distro` also takes the path of an image of your own: an erofs or ext4
file system labelled `kwroot`.

## Keep the changes

```sh
make run DISTRO=alpine DATA=data.img
```

```erlang
{ok, Vm} = unkernel_beam:boot(#{distro => alpine, data => "data.img"}).
```

The first boot makes `data.img` from a template the kernel carries: a
4 GiB ext4 file system labelled `kwdata`, written as a sparse file, so it
takes a few megabytes on the host until the guest fills it. An existing
file is never replaced. Each distro keeps its changes in a directory of
its own on it, `/data/distros/NAME/`, so one data disk serves both.

The guest writes its changes to the disk within about a second. Run `sync`
in the guest before you stop the machine to be sure of the last ones:

```erlang
{ok, _} = unkernel_beam:exec(Vm, "sync", []),
ok = unkernel_beam:stop(Vm).
```

## Notes

- Programs run as `user` (uid 1000), whose home is `/home/user`, and the
  console is a login of that user. Pass `user => 0` to `exec/4` to run as
  root.
- A machine with a distro gets 512 MiB of memory unless you set
  `memory_mib`. Without a data disk, the overlay's upper layer takes its
  room from it.
- `disks` attaches more disks after the distro, each a path or
  `#{path => Path, read_only => true}`. The guest sees them as `/dev/wdb`,
  `/dev/wdc` and so on, and the data disk last. The kernel finds its disks
  once, at boot.
- `apk add` and `apt-get` need a network: boot with `net => true`
  ([Use the network](network.md)). [Use Alpine](alpine.md) goes through
  Alpine's packages.
- The distro images go with the kernel: `make` fetches them again when
  `UNKERNEL_VERSION` changes.
