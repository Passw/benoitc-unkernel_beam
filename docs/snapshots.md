# Save and restore a machine

This page shows you how to save a running machine to a file and start new
machines from it. You need it when a boot is too slow to pay for each
time, or to start from a machine you prepared once: packages installed,
files in place, programs running. A restored machine takes up where the
saved one was, with its programs, its memory and its clock.

## Save a machine

```erlang
{ok, Vm} = unkernel_beam:boot(#{}),
{ok, _} = unkernel_beam:exec(Vm, "sh", ["-c", "echo ready > /tmp/state"]),
ok = unkernel_beam:snapshot(Vm, "base.snap", #{stop => true}).
```

The kernel parks every task where all of its state is in memory. The host
writes that memory to the file, except the free pages: 3.3 MB for the base
system, 5 MB for Alpine. With `stop` the machine stops there; without it,
the machine goes on.

## Start from it

```erlang
{ok, Vm} = unkernel_beam:boot(#{restore => "base.snap"}),
{ok, #{stdout := <<"ready\n">>}} = unkernel_beam:exec(Vm, "cat", ["/tmp/state"]).
```

The machine takes its options from the file: memory, distro, disks and
network. Give the host's own options, such as `output` or `console`, as
usual. From a shell, `make run RESTORE=base.snap` restores it on the
console.

A restore skips the kernel's start and the distro's. On an Apple M4 Pro,
a restored machine answered its first program 1.9 s after `boot/1` for
the base system and 2.4 s for Alpine, where a boot took 5.2 s and 10.2 s.
Those are medians of four interleaved runs each, every one in a fresh
node, at a load of 6 to 13.

## Prepare a machine once

Install what you need, then save the machine. Without a data disk, what
the guest installs lives in its memory, so it is in the snapshot:

```erlang
{ok, Vm} = unkernel_beam:boot(#{distro => alpine, net => true}),
{ok, #{exit_code := 0}} =
    unkernel_beam:exec(Vm, "apk", ["add", "jq"], #{user => 0, timeout => timer:minutes(15)}),
ok = unkernel_beam:snapshot(Vm, "alpine-jq.snap", #{stop => true}),

{ok, Vm2} = unkernel_beam:boot(#{restore => "alpine-jq.snap"}),
{ok, #{stdout := <<"jq-1.8.2\n">>}} = unkernel_beam:exec(Vm2, "jq", ["--version"]).
```

Every restore of the file starts the same machine, and the kernel reseeds
its random numbers each time, so two restored machines do not draw the
same ones. One machine runs per node: to run several from one file, start
each in a node of its own.

## With a data disk

A snapshot does not copy the disks: it records what each one was. A
restore needs them as they were, and refuses a disk that anything has
written since, including the machine restored from it:

```erlang
{error, {restore, "work.snap", {disk_changed, Path}}} =
    unkernel_beam:boot(#{restore => "work.snap"}).
```

So save a machine that has a data disk with `stop`. Once a restored
machine has written its disk, save it again to keep a point you can come
back to. To start several machines from one file, prepare it without a
data disk.

## Notes

- A snapshot restores only on the kernel build that took it, and answers
  `{error, {restore, File, another_kernel}}` on any other. Take new ones
  after `make` fetches a new kernel.
- Host directories you mounted stay mounted. A restore serves each one
  again from the same host directory, and a guest program that had one of
  its files open goes on reading it. A file that is gone or was replaced
  meanwhile answers "Stale file handle" in the guest. The restore answers
  `{error, {restore, File, {share_missing, Dir}}}` when the directory
  itself is gone.
- Other connections do not survive. The guest's TCP connections are
  reset, and so are its other vsock connections and any `exec` that was
  running. Programs that listen go on listening.
- A snapshot waits for a moment when nothing is on its way to the guest
  and every task parks, trying again every 100 ms until `timeout`, 60 s
  unless you set it. `{error, {busy, What}}` or `{error, {not_parked,
  Task}}` say what kept it from one.
- `drop_caches` syncs and drops the guest's file cache first, for a
  smaller file. It is on with `stop`, unless you set it.
- The file holds the guest's memory, with everything the guest kept in
  it. Whoever can write the file decides what a restored machine
  believes, so keep it as you keep the kernel.
