# Use Alpine

This page shows you how to work in Alpine Linux in the guest. You run its
programs, add packages with `apk`, keep them from one boot to the next and
run them on files from the host. You need it when the base shell's
programs are not enough. Of the two distros, start with Alpine. Its image
is 4 MB against Debian's 78 MB, and it reaches its first program in about
half the time.

## Get the image

```sh
make alpine
```

This fetches `priv/alpine.erofs`, Alpine 3.24 for aarch64, from the
unkernel release that goes with the kernel.

## Boot it and run a program

```erlang
{ok, Vm} = unkernel_beam:boot(#{distro => alpine}),
{ok, #{stdout := <<"3.24.4\n">>}} = unkernel_beam:exec(Vm, "cat", ["/etc/alpine-release"]).
```

From a shell, `make run DISTRO=alpine` gives you its console.

## Add packages

`apk` needs the network, and root:

```erlang
{ok, Vm} = unkernel_beam:boot(#{distro => alpine, net => true, data => "alpine.img"}),
Root = #{user => 0, timeout => timer:minutes(15)},
{ok, #{exit_code := 0}} = unkernel_beam:exec(Vm, "apk", ["add", "jq"], Root).
```

You don't need `apk update` first. The download is quick, but `apk`'s own
work is aarch64 code that the kernel emulates. Adding jq took 2.5 minutes
on an Apple M4 Pro under load, and `exec` gives up after five minutes
unless you pass `timeout`.

## Keep them

With `data`, the packages go to `alpine.img` on the host. The next boot
has them, and needs no network to run them:

```erlang
{ok, _} = unkernel_beam:exec(Vm, "sync", []),
ok = unkernel_beam:stop(Vm),

{ok, Vm2} = unkernel_beam:boot(#{distro => alpine, data => "alpine.img"}),
{ok, #{stdout := <<"jq-1.8.2\n">>}} = unkernel_beam:exec(Vm2, "jq", ["--version"]).
```

To set a machine up once and boot it many times, install only what is
missing. On a disk that has jq, this runs in seconds:

```erlang
{ok, Vm} = unkernel_beam:boot(#{distro => alpine, net => true, data => "alpine.img"}),
{ok, #{exit_code := 0}} =
    unkernel_beam:exec(Vm, "sh", ["-c", "apk info -e jq || apk add jq"],
                       #{user => 0, timeout => timer:minutes(15)}).
```

`alpine.img` is a sparse file: 4 GiB for the guest, about 5 MB on the host
with jq in it.

## Run them on host files

Mount a host directory, here one holding `order.json`
(`{"id": 7, "items": ["a", "b"]}`), and point the program at it:

```erlang
ok = unkernel_beam:mount(Vm, "/mnt/host", "/srv/orders"),
{ok, #{exit_code := 0}} =
    unkernel_beam:exec(Vm, "sh", ["-c", "jq '.items | length' /mnt/host/order.json > /mnt/host/count.txt"]),
{ok, <<"2\n">>} = file:read_file("/srv/orders/count.txt").
```

[Share files](sharing-files.md) says what the guest can reach there.

## Notes

- Packages are for aarch64, the machine the kernel emulates (`uname -m`).
- Programs run as `user` (uid 1000). Pass `user => 0` to run one as root.
- A machine with a distro gets 512 MiB of memory unless you set
  `memory_mib`. Without a data disk, what you install takes its room from
  that memory, and is gone when the machine stops.
- One data disk serves Alpine and Debian: each keeps its changes in
  `/data/distros/NAME/`.
- [Boot a distro](distros.md) covers images of your own and more disks,
  and [Use the network](network.md) the network.
