# unkernel_beam

[unkernel](https://github.com/pithings/unkernel) is a real Linux kernel
compiled to one WebAssembly module, with aarch64 user programs emulated
inside it. Its own host is JavaScript. This project boots the same
`unkernel.wasm` on [erlang_wasm](https://github.com/benoitc/erlang_wasm), a
WebAssembly runtime written in Erlang, with a host written in Erlang, and
gives you the kernel's console as a terminal.

```text
[   19.520508] Run /init as init process
unkernel base shell (base-1790052c697a11d3): no distro image (no disk labelled kwroot)
base ~ # uname -a
Linux unkernel 7.3.4+ #61333373f687 Tue Nov 24 17:43:08 UTC 2026 aarch64 Linux
```

## Run it

You need Erlang/OTP 29, rebar3, and `npm` to fetch the kernel once. No C or
WebAssembly toolchain.

```sh
make fetch    # downloads unkernel.wasm (13 MB) from npm, once
make unit     # compiles the kernel's boot code ahead of time, once
make run      # the console is this terminal; Ctrl-] quits
```

`make unit` is optional and takes a few minutes and 7 GB of memory. With it
the kernel boots on compiled code; without it, it boots interpreted. Run it
again after you upgrade erlang_wasm: a unit fits one release, and the kernel
boots interpreted on a unit made for another.

To boot Alpine or Debian instead of the base shell, name it. Its image is
fetched once from the unkernel release that goes with the kernel:

```sh
make run DISTRO=alpine                  # 4 MB; debian is 78 MB
make run DISTRO=alpine DATA=data.img    # keep its changes in data.img
make run DISTRO=alpine NET=1            # with a network: apk add works
```

Or put the console on a TCP port and connect from any terminal:

```sh
make tcp
socat -,raw,echo=0 TCP:127.0.0.1:2323
```

From a shell, `unkernel_beam:start(#{console => stdio})` boots and blocks
until the kernel stops or you quit. It also takes `memory_mib` (128 unless
set, 512 with a distro; keep it a power of two, which erlang_wasm holds in
one piece that compiled code reaches faster), `cmdline` for extra kernel
arguments, `distro`, `disks` and `data` for disks, and `net` for a
network.

## Use it from Erlang

`unkernel_beam` gives you the machine the way the JavaScript SDK's
`createKernel()` does: you boot it, read and type at its console, run
programs in it, open byte streams to it and share host directories with it.

```erlang
{ok, Vm} = unkernel_beam:boot(#{}),
{ok, #{stdout := Out, exit_code := 0}} = unkernel_beam:exec(Vm, "uname", ["-a"]),
ok = unkernel_beam:mount(Vm, "/mnt/host", "/tmp/share"),
{ok, #{stdout := Files}} = unkernel_beam:exec(Vm, "ls", ["/mnt/host"]),
ok = unkernel_beam:stop(Vm).
```

| JavaScript SDK | Erlang |
| --- | --- |
| `createKernel(opts)` | `unkernel_beam:boot/1` |
| `vm.output`, `vm.onOutput` | `subscribe/1`: `{unkernel_output, Vm, Bytes}` |
| `vm.write`, `vm.resize` | `write/2`, `resize/3` |
| `vm.exited` | `{unkernel_exit, Vm, Code, Reason}` |
| `vm.exec(file, args, opts)` | `exec/3,4` |
| `vm.spawn(file, args, opts)` | `spawn/1,4`, then `uk_tty` |
| `vm.connect(port)` | `connect/2,3`, then `uk_vsock` |
| `vm.vsock.listen`, `vm.vsock.connect` | `vsock_listen/2`, `vsock_connect/2,3` |
| `vm.mount(path, nodeFs(dir))` | `mount/3,4`, `unmount/2` |
| `createKernel({ distro, disks })` | `boot/1` with `distro`, `disks`, `data` |
| `createKernel({ net: directBackend() })` | `boot/1` with `net` |
| `kernel.snapshot()` | `snapshot/2,3` |
| `createKernel({ restore })` | `boot/1` with `restore` |

The guides go through each one:

- [Getting started](docs/getting-started.md): boot a machine from an Erlang
  shell and run a first program.
- [Run programs](docs/programs.md): `exec`, and programs on a pty or pipes.
- [Talk over vsock](docs/vsock.md): byte streams to guest programs, and to
  TCP ports in the guest.
- [Share files](docs/sharing-files.md): a host directory in the guest, over
  9p.
- [Boot a distro](docs/distros.md): Alpine or Debian, and a data disk that
  keeps their changes.
- [Use Alpine](docs/alpine.md): its programs, `apk` packages that last
  from one boot to the next, and host files.
- [Use the network](docs/network.md): DHCP, DNS, TCP and UDP through the
  node's sockets.
- [Save and restore a machine](docs/snapshots.md): a running machine to a
  file, and new machines from it in a few seconds.
- [How it works](docs/how-it-works.md): the host, module by module.

`rebar3 ex_doc` builds them with the API reference into `doc/`.

## What to expect

It is slow, and it is Linux. A boot is the time from `boot/1` (or `make run`)
to the base system's shell prompt. It has two parts: the kernel starts in a
few seconds, then the base system's init scripts run, and every program they
start is aarch64 code that the kernel emulates. Programs you run with
`exec/3` wait for the boot, because the guest's terminal server starts once
the init scripts are done.

Measured on an Apple M4 Pro with OTP 29.1.3 and erlang_wasm 0.13.0, on the
interpreter, with the node using about 1.8 GB:

| step | time |
| --- | ---: |
| the kernel reaches `/init` | about 4 s |
| the shell prompt, from launch | 35 to 40 s |
| the first `exec/3` answers, from launch | 37 s |
| each `exec/3` after that | under 1 s |
| a guest program connects to `vsock_listen/2` and sends a line | about 1 s |
| `connect/2` to a guest `nc -l`, one line each way | about 4 s |
| `mount/3`, until the guest has mounted the directory | under 1 s |

With the kernel's compiled code built by `make unit` and loaded before the
kernel starts, the shell prompt comes in **3.4 s instead of 21.7 s**, measured
on an Apple M5 Pro with OTP 29.1.3 and erlang_wasm 0.14.0, both boots with the
same heap settings. erlang_wasm 0.15 holds the kernel's memory in one array,
which brought the compiled boot to about 2.8 s in erlang_wasm's own
measurement on the same machine (its `test/audit/PERF.md`, "A memory that
cannot grow is one array"). Those figures are for the kernel of unkernel
0.2.0. The kernel of 0.3.0 boots in about the same time: a median of 4.5 s
against 4.4 s, in interleaved boots on an Apple M4 Pro at a load of about 11.
With it, on an idle M5 Pro, the prompt comes in about 3.05 s, on erlang_wasm
0.15.1 and 0.16.0 alike, in eight interleaved boots of each; a few boots of
both take about 3.7 s.
The code covers the 329 functions a boot to the prompt spends its time in
(`priv/unkernel.hot`), nearly all of it in the kernel's aarch64 emulator;
every other function runs interpreted. `make hot` finds them again, by
profiling boots, when the kernel changes.

A machine restored from a snapshot (`boot/1` with `restore`) skips the
kernel's start and the base system's. Its first program answered 1.9 s
after `boot/1`, against 5.2 s for a boot, and 2.4 s against 10.2 s for
Alpine: medians of four interleaved runs on the M4 Pro, each in a fresh
node, at a load of 6 to 13 ([Save and restore a
machine](docs/snapshots.md)).

Expect a slower machine to take longer: on a GitHub-hosted runner
(`ubuntu-latest`) the boot suite, which boots once and runs nine checks,
takes 2 min 56 s, against 56 s on the M4 Pro.

The kernel runs as WebAssembly on an interpreter written in Erlang, and every
user program is aarch64 code that the kernel's own emulator runs on top of
that. A profile of the boot from `/init` to the prompt puts 93% of the
guest's time in that emulator's run loop (`kw_run`), and under 2% in the
kernel's own code. On the Erlang side most of the rest is garbage
collection: the interpreter allocates about 1.2 GB a second.

## What the machine has

The base system that ships inside `unkernel.wasm`: busybox in an initramfs,
one CPU, 128 MiB of memory, a console, vsock, and the host directories you
share over 9p. With `distro` it boots Alpine or Debian instead, from a
read-only disk image under an overlay root, whose changes go to a data disk
or to memory. With `net` it has a network, which reaches what the Erlang
node reaches. Nothing else is attached: no display, input, sound, shared
memory, serial ports, USB, Bluetooth or camera, each of which the kernel
reports as absent at boot. The kernel's user-code JIT is off. erlang_wasm
can compile and run the blocks it generates, but it compiles a block only
after the block has run 2^17 guest instructions, which takes close to a
second here: a short shell loop gained nothing, and a long sort 1.45x.

The compiled tier is on by default (`compile => true`), but on its own it
compiles nothing here: it compiles once enough calls into the module have
returned, and the kernel's calls never return. What it runs is the code
`make unit` built ahead of time, which `boot/1` loads before the kernel
starts.

## Test it

```sh
rebar3 ct                                           # no kernel needed, seconds
UNKERNEL_BOOT=1 rebar3 ct --suite uk_boot_SUITE     # boots the kernel, minutes
UNKERNEL_BOOT=1 rebar3 ct --suite uk_restore_SUITE  # saves it and restores it
UNKERNEL_DISTRO=1 rebar3 ct --suite uk_distro_SUITE # boots Alpine, minutes
```

The first run plays the guest's side of vsock, kwtty, 9p and the network
in the test itself, and works the disk server and the snapshot file on
scratch files. The second boots the kernel and drives it through the API,
network included. The third saves a booted machine, going on and
stopping, and restores each save. The fourth boots Alpine on a data disk,
then again on the same disk, then from a snapshot; it needs `make alpine`.
CI runs all four.

## License

2026 (c) Benoît Chesneau. The host is Apache-2.0; see
[LICENSE](https://github.com/benoitc/unkernel_beam/blob/main/LICENSE) and
[NOTICE](https://github.com/benoitc/unkernel_beam/blob/main/NOTICE).

`unkernel.wasm` is not in this repository: `make fetch` downloads it from the
unkernel npm package. It is unkernel's build, 2026 (c) Pooya Parsa, and
carries Linux and BusyBox (GPL-2.0) and unkernel's own code
(GPL-2.0-or-later). The host speaks the same protocols as unkernel's
JavaScript SDK, which is MIT; no SDK code is copied here.
