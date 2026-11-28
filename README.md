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
make fetch    # downloads unkernel.wasm (11 MB) from npm, once
make run      # the console is this terminal; Ctrl-] quits
```

Or put the console on a TCP port and connect from any terminal:

```sh
make tcp
socat -,raw,echo=0 TCP:127.0.0.1:2323
```

From a shell, `unkernel_beam:start(#{console => stdio})` boots and blocks
until the kernel stops or you quit. It also takes `memory_mib` (128 unless
set), `cmdline` for extra kernel arguments, and `compile => true` for
erlang_wasm's compiled tier.

## What to expect

It is slow, and it is Linux. Measured on an Apple M4 Pro with OTP 29.1.2 and
erlang_wasm 0.13.0, on the interpreter:

| step | time |
| --- | ---: |
| the kernel reaches `/init` | about 20 s |
| the shell prompt, from launch | 170 s |
| `echo`, `uname -a`, `ls /` at the prompt | 4 to 11 s each |

The kernel runs as WebAssembly on an interpreter written in Erlang, and every
user program is aarch64 code that the kernel's own emulator runs on top of
that.

## What the machine has

The base system that ships inside `unkernel.wasm`: busybox in an initramfs,
one CPU, 128 MiB of memory, and a console. Nothing else is attached: no disk,
so no Alpine or Debian; no network; no display, input, sound, vsock or shared
memory, each of which the kernel reports as absent at boot. The kernel's
user-code JIT is off, because it asks the host to compile wasm at run time.

## How it works

`unkernel.wasm` imports 56 functions: WASI for its console, clocks and initrd,
and an `unkernel` interface for the context switch and the devices. The host
here implements them for a console-only machine.

- **A task is a process.** Under JavaScript, each kernel task runs on a stack
  of its own and `wasm_switch_to` suspends one stack and resumes another,
  through JSPI. Here each task is an Erlang process calling into the same
  instance, and a switch hands control from one process to the next, so one
  of them runs wasm at a time. A new task starts by calling the
  `ret_from_fork` export in a new process.
- **The instance's state travels with the switch.** erlang_wasm threads an
  instance's globals and tables through a call and writes them back at the
  end. The task that parks commits them
  (`wasm_instance:commit_inflight/0`) and the one that resumes reads them back
  (`wasm_instance:refresh_inflight/0`), which is how erlang_wasm runs the
  Component Model's cooperative threads.
- **Idle is a `receive`.** The kernel's idle loop calls `poll_oneoff` with a
  clock deadline; the host blocks the idle task until the deadline or until
  you type something.
- **Interrupts are bits in guest memory.** Typing queues bytes and sets the
  console bit of the kernel's IRQ word, which the running task applies inside
  one of its host calls, so nothing writes that word while wasm runs.
- **The initrd and command line come from the module**, from its
  `unkernel.initrd` and `unkernel.cmdline` custom sections, as the SDK reads
  them.

| module | what it does |
| --- | --- |
| `unkernel_beam` | start a machine and wait for it |
| `uk_vm` | the machine: owns the instance, the input, the files, the parked tasks |
| `uk_host` | the kernel's imports |
| `uk_console` | the terminal: raw stdio, a TCP port, or a log |

## License

The host is Apache-2.0. `unkernel.wasm` is GPL-2.0 and is not in this
repository; `make fetch` downloads it from the unkernel npm package.
