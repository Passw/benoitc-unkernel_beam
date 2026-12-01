# How it works

This page is for you if you want to change the host or understand why it
is built the way it is. You do not need it to use the API. It explains how
an Erlang host runs a kernel that was written for a JavaScript host, then
names the module that does each part and the test that checks it.

## The kernel and its host

`unkernel.wasm` is Linux 7.3 compiled to one WebAssembly module, with an
emulator for aarch64 user programs inside it. It imports 83 functions: WASI
for its console, clocks and initrd, and an `unkernel` interface for the
context switch and the devices. Whoever provides those functions is the
host. The SDK's host is JavaScript; this one is Erlang, on erlang_wasm.

## A task is a process

Under JavaScript, each kernel task runs on a stack of its own, and
`wasm_switch_to` suspends one stack and resumes another, through JSPI.

Here each task is an Erlang process calling into the same instance. A
switch hands control from one process to the next, so exactly one of them
runs wasm at a time. A new task starts by calling the `ret_from_fork` export
in a new process.

A task takes the instance from `persistent_term`, never from a closure or a
message. An instance holds every lowered function body of the kernel, and
copying it into each task's heap (about 420 MiB a task) made the
collections three quarters of the boot. A task also starts with a 32 MiB
heap: the interpreter allocates about 1.2 GB a second, and a smaller heap
is collected so often that the boot takes two and a half times as long.

erlang_wasm keeps an instance's globals and tables with the call that runs
them and writes them back at its end. So the task that parks commits them
(`wasm_instance:commit_inflight/0`) and the one that resumes reads them
back (`wasm_instance:refresh_inflight/0`). This is how erlang_wasm runs the
Component Model's cooperative threads.

## Idle, interrupts and input

The kernel's idle loop calls `poll_oneoff` with a clock deadline. The host
blocks the idle task in a `receive` until the deadline, or until something
arrives: a key typed at the console, or a packet for the guest.

Interrupts are bits in a word of guest memory, the IRQ word. When input or
a packet arrives, the machine records the bit and wakes the idle task. The
running task writes the bits into the IRQ word inside one of its host
calls, so nothing writes guest memory while wasm runs.

## vsock

vsock is the device everything else uses. The guest's driver hands each
packet it sends to the host's end, `uk_vsock`, which speaks the SDK's
protocol: the host is CID 2, a connection is opened with a request and a
response, and each side tells the other how much it may send (credit).
Packets for the guest wait in a queue on the machine and raise the vsock
bit of the IRQ word; the driver reads them one at a time.

## Programs run through kwtty

The base system's inittab starts `kwbox tty serve` on vsock port 1022.
`uk_tty` is its client, as the SDK has one. One OPEN frame names the
program, its arguments, environment and user, and asks for a pty or pipes.
Then frames carry the bytes each way, window sizes, signals and, at the
end, how the program exited. `connect/2` uses the same server: an OPEN
frame with a TCP port makes kwtty connect to that port in the guest, and
the vsock connection then carries the TCP stream.

## Files are served over 9p

`uk_9p` serves 9P2000.L on vsock port 564. `mount/3` adds an export and
runs `kwbox 9p NAME PATH` in the guest, through kwtty. kwbox connects to
port 564 and gives the connection to the kernel's 9p file system, which
then sends a request here for every file operation under `PATH`.

Each request walks its path from the shared directory one name at a time
and checks that no directory on the way is a symbolic link. That keeps the
guest inside the shared directory, even if it swaps a directory it already
walked for a link to `/`. A request that changes a mode, a size or times
also checks the file's own name, since the host calls behind them follow
a link there, and a size goes through the open file when there is one.

## Disks

The kernel finds its disks once, at boot: it asks `block_info` for disk
0, 1 and on until an answer is negative, and names them `/dev/wda`,
`/dev/wdb` and so on. `uk_vm` opens them before `_start`, in the order
the SDK attaches them: the distro, the caller's own, the data disk.

The guest does not go by those names. The base system's `/init` mounts the
disk labelled `kwroot` read-only as the lower layer of an overlay root, and
the one labelled `kwdata` on `/data`, which then holds the overlay's upper
layer. The kernel command line stays as it is.

Each request reads its description and its pieces of guest memory inside
the host call, and completes there, as the SDK's Node host does: the
kernel then needs no interrupt for it. `uk_block` holds the files, since a
raw file can only be used by the process that opened it and a request
arrives in whichever task is running.

## The network

The guest's network device moves whole Ethernet frames. What the guest
sends goes to `uk_net`, which is everything at the other end of the wire:
it answers ARP for the subnet, DHCP with the guest's one address, DNS from
the host's resolver, and pings to the gateway. Each TCP connection is a
`uk_net_tcp` process: the guest's SYN becomes a host connect, and the
SYN-ACK goes out only once it succeeds, so a refused host is a refused
connect in the guest. Each UDP flow is a connected host socket. Frames for
the guest queue on `uk_vm`, which raises the network's interrupt, as for
vsock. The guest's checksums are left partial by its device and never
checked; every frame the host builds has complete ones.

## Snapshots

A task's stack is an Erlang process stopped inside a host call, and no
process can be saved. The kernel brings its tasks to where that does not
matter: a park cycle (`/proc/kwpark`, or bit 8 of the IRQ word) stops each
one at a point where all of its state is in guest memory, then starts it
again on a fresh stack, which here is a new process at `ret_from_fork`.
`uk_vm` then drops the old one.

A snapshot is a cycle that ends in `wasm_snapshot_point`. There, with every
task parked and nothing running, `uk_vm` refuses if packets wait for the
guest, saves the shares' 9p sessions (`uk_9p:snapshot/1`: each export,
its fids and the vsock connection's counters, `uk_vsock:snapshot_state/1`)
and seals the disks (`uk_block:seal/1`). The task in the call copies the
memory but for the pages the kernel lists as free, and `uk_snapshot`
writes it with the few values the host held: the guest's clock, unread
console input, what the vsock driver said at its start, the machine's
options, each disk's identity and the shares. With `stop` the call never
returns, and the machine stops once the file is written. A refusal that
says to try again, packets in flight or a task that did not park, is
tried again by `uk_vm:snapshot/3` until its timeout.

A restore checks the kernel build and the disks, instantiates the kernel
as for a boot, writes the pages over the fresh memory, clears the free
pages the kernel image's data segments filled, offsets the monotonic clock
so the guest's goes on, and starts the first task at `kw_resume` instead
of `_start`. Before that, `uk_9p:restore/2` serves the shares again: each
session takes its connection over (`uk_vsock:adopt/3`) and opens its open
files again by path, and `wasm_driver_vsock_keep` tells the kernel to keep
those connections. The kernel resumes every parked task on a fresh stack,
steps its wall clock, reseeds its random numbers and resets every other
vsock connection. Upstream's `.agents/kernel/parking.md` is the kernel's
side.

Writing the pages takes 20 to 30 ms of a restore (base system and Alpine,
on an M4 Pro), against 1.3 to 2 s for the whole of it. erlang_wasm can lay
a memory over an image instead and copy a page on its first write, which
would save those milliseconds and add a check to the guest's memory
accesses after it: not worth it here.

## The initrd and command line

They come from the module's `unkernel.initrd` and `unkernel.cmdline` custom
sections, as the SDK reads them.

## Modules

| module | what it does | tested by |
| --- | --- | --- |
| `unkernel_beam` | the API: boot, console, programs, vsock, mounts, disks | `uk_boot_SUITE` |
| `uk_vm` | the machine: the instance, input, files, the vsock queue, parked tasks, snapshots and restores | `uk_boot_SUITE`, `uk_restore_SUITE` |
| `uk_host` | the kernel's imports | `uk_boot_SUITE` |
| `uk_console` | the console: stdio, a TCP port, a log, or none; its subscribers | `uk_boot_SUITE` |
| `uk_vsock` | the host's end of vsock: connections and listeners | `uk_vsock_SUITE` |
| `uk_tty` | the kwtty client: sessions, `exec`, `connect` | `uk_vsock_SUITE` |
| `uk_9p` | the 9p server for shared directories, and its sessions in snapshots | `uk_9p_SUITE`, `uk_restore_SUITE` |
| `uk_block` | the disks' files, their write generations, and the data disk made from the kernel's template | `uk_block_SUITE`, `uk_distro_SUITE` |
| `uk_snapshot` | the snapshot file: writing it, reading and checking it | `uk_snapshot_SUITE`, `uk_restore_SUITE` |
| `uk_net` | the network: ARP, DHCP, DNS, ICMP, UDP flows, the TCP connections | `uk_net_SUITE`, `uk_boot_SUITE` |
| `uk_net_tcp` | one TCP connection of the guest, over a host socket | `uk_net_SUITE` |
| `uk_net_pkt` | frames: parsing, building, checksums | `uk_net_SUITE` |

`uk_vsock_SUITE`, `uk_9p_SUITE` and `uk_net_SUITE` play the guest's side of
the protocol in the test, so they run in seconds and need no kernel. `uk_boot_SUITE` boots
the kernel and takes minutes; it runs when `UNKERNEL_BOOT=1` is set.
`uk_restore_SUITE` saves a booted machine and restores it; it also runs
when `UNKERNEL_BOOT=1` is set. `uk_distro_SUITE` boots Alpine on one data
disk, again, and from a snapshot; it runs when `UNKERNEL_DISTRO=1` is set.

## If you want to change something

- **A device the kernel asks for**: its import is in `uk_host`; what the
  absent devices answer is `absent/1` there. The SDK's own host
  (`dist/_chunks/core.mjs` in the npm package) is the reference for what
  each one expects.
- **The vsock protocol**: `uk_vsock`, then run `uk_vsock_SUITE`.
- **How a disk request is served**: `block_submit/2` in `uk_host`, then
  run `uk_distro_SUITE`.
- **What the network answers**: `input/3` in `uk_net`, and `uk_net_tcp`
  for TCP; then run `uk_net_SUITE`.
- **How programs start**: the OPEN frame is built by `open_payload` in `uk_tty`.
- **What a snapshot holds**: the map `uk_vm` builds in its
  `snapshot_taken` call, and its checks in `uk_snapshot`; a host value the
  restored kernel will not tell again goes in both, and `uk_vm`'s
  `start/1` gives it back. Then run `uk_snapshot_SUITE` and
  `uk_restore_SUITE`.
- **What the guest may do in a shared directory**: `uk_9p`, the `op/3`
  clauses for each request and `host/2` for the path check; then run
  `uk_9p_SUITE`.
