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
set) and `cmdline` for extra kernel arguments.

## Use it from Erlang

`unkernel_beam` gives you the machine the way the JavaScript SDK's
`createKernel()` does: you boot it, read and type at its console, run
programs in it and open byte streams to it. Each call below has its SDK
counterpart.

```erlang
{ok, Vm} = unkernel_beam:boot(#{}),       % linked to you; the console is yours
```

You get `{unkernel_exit, Vm, Code, Reason}` when the kernel stops, and
`unkernel_beam:stop(Vm)` stops it at once. One machine runs per node.

### Console

```erlang
ok = unkernel_beam:subscribe(Vm),         % {unkernel_output, Vm, Bytes}
ok = unkernel_beam:write(Vm, <<"ls /\n">>),
ok = unkernel_beam:resize(Vm, 120, 40),   % the foreground program gets SIGWINCH
```

A subscriber first gets the output kept since boot (the last MiB), then the
output as it comes, like the SDK's `vm.output`. Pass `output => Pid` to
`boot/1` to subscribe from the first byte.

### Run programs

```erlang
{ok, #{stdout := Out, exit_code := 0}} = unkernel_beam:exec(Vm, "uname", ["-a"]),
{ok, #{stdout := Sum}} = unkernel_beam:exec(Vm, "sha256sum", [], #{input => <<"hello">>}),
```

`exec/4` runs a program on pipes and answers
`{ok, #{stdout, stderr, exit_code, signal}}`, also for a non-zero exit. It
takes `input`, `env` (a map), `cwd` and `user`. The first call waits for the
guest's terminal server, which starts once the base system has booted:
pass `timeout` (in milliseconds, five minutes unless set) to wait less.

```erlang
{ok, Sh} = unkernel_beam:spawn(Vm),       % a login shell on its own pty
ok = uk_tty:write(Sh, <<"echo hi; exit\n">>),
%% {unkernel_tty, Sh, {output, Bytes}} ..., then {unkernel_tty, Sh, {exit, 0}}

{ok, Gz} = unkernel_beam:spawn(Vm, "gzip", ["-c"], #{pty => false}),
ok = uk_tty:write(Gz, <<"hello\n">>),
ok = uk_tty:eof(Gz),
%% {unkernel_tty, Gz, {stdout, Bytes}} ..., then {unkernel_tty, Gz, {exit, 0}}
```

A session is a process that sends its owner `{output, Bytes}` on a pty,
`{stdout, Bytes}` and `{stderr, Bytes}` on pipes, and at the end
`{exit, Code}`, `{signal, Number}` or `{error, Reason}`. `uk_tty` also has
`resize/3`, `kill/1,2` and `close/1` (a hangup).

### Talk over vsock

```erlang
{ok, L} = unkernel_beam:vsock_listen(Vm, 5000),   % guest programs connect to CID 2
%% in the guest: echo hello | kwbox vsock connect 5000
receive {vsock_connection, L, Conn} -> ok end,
receive {vsock, Conn, Data} -> Data end,          % <<"hello\n">>

{ok, C} = unkernel_beam:vsock_connect(Vm, 6000),  % a guest program listening on 6000
ok = uk_vsock:send(C, <<"ping">>),
```

A connection works like a `gen_tcp` socket in active mode: `{vsock, Conn,
Bytes}`, then `{vsock_closed, Conn}`; `uk_vsock:send/2` returns once the
guest has room for the data, `shutdown/1` is a half-close and `close/1`
closes. With `active => false` you read with `uk_vsock:recv/2`, and the
guest waits while you do not.

```erlang
{ok, Sock} = unkernel_beam:connect(Vm, 8000),     % TCP to the guest's 127.0.0.1:8000
```

`connect/2` reaches a TCP server on the guest's loopback through the
guest's terminal server, over vsock, so the guest needs no network. It
answers a vsock connection that carries the TCP stream byte for byte, or
`{error, econnrefused}` when nothing listens there.

## What to expect

It is slow, and it is Linux. Measured on an Apple M4 Pro with OTP 29.1.3 and
erlang_wasm 0.13.0, on the interpreter:

| step | time |
| --- | ---: |
| the kernel reaches `/init` | about 20 s |
| the shell prompt, from launch | 170 s |
| `echo`, `uname -a`, `ls /` at the prompt | 4 to 11 s each |
| the first `exec/3` answers, from launch | 178 s |
| each `exec/3` after that | 4 to 5 s |
| a guest program connects to `vsock_listen/2` and sends a line | 8 s |
| `connect/2` to a guest `nc -l`, one line each way | 14 s |

The kernel runs as WebAssembly on an interpreter written in Erlang, and every
user program is aarch64 code that the kernel's own emulator runs on top of
that.

## What the machine has

The base system that ships inside `unkernel.wasm`: busybox in an initramfs,
one CPU, 128 MiB of memory, a console and vsock. Nothing else is attached: no
disk, so no Alpine or Debian; no network; no display, input, sound or shared
memory, each of which the kernel reports as absent at boot. The kernel's
user-code JIT is off, because it asks the host to compile wasm at run time.

`compile => true` turns on erlang_wasm's compiled tier, and changes nothing
measurable here: the tier compiles once enough calls into the module have
returned (`compile_after`), and the kernel's entry calls never return.

## How it works

`unkernel.wasm` imports 56 functions: WASI for its console, clocks and initrd,
and an `unkernel` interface for the context switch and the devices. The host
here implements them for a machine with a console and vsock.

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
- **vsock is packets in a queue.** The guest's driver hands each packet it
  sends to the host's end, `uk_vsock`, which speaks the SDK's protocol:
  connections, credit-based flow control, half-close. Packets for the guest
  wait in a queue on the machine and raise the vsock bit of the IRQ word;
  the driver reads them one at a time.
- **Programs run through kwtty.** The base system starts `kwbox tty serve`
  on vsock port 1022. `uk_tty` is its client, as the SDK has one: one OPEN
  frame names the program, its arguments, environment and user, and pty or
  pipes, then frames carry the bytes, sizes, signals and the exit status.
- **The initrd and command line come from the module**, from its
  `unkernel.initrd` and `unkernel.cmdline` custom sections, as the SDK reads
  them.

| module | what it does |
| --- | --- |
| `unkernel_beam` | boot a machine and drive it: the API above |
| `uk_vm` | the machine: owns the instance, the input, the files, the vsock queue, the parked tasks |
| `uk_host` | the kernel's imports |
| `uk_console` | the console: raw stdio, a TCP port, a log, or nothing, and its subscribers |
| `uk_vsock` | the host's end of vsock: connections and listeners |
| `uk_tty` | the kwtty client: sessions on a pty or pipes, `exec`, `connect` |

`rebar3 ct` runs `uk_vsock` and `uk_tty` against a guest scripted in the
test, in well under a second; it needs no kernel.

## License

The host is Apache-2.0. `unkernel.wasm` is GPL-2.0 and is not in this
repository; `make fetch` downloads it from the unkernel npm package.
