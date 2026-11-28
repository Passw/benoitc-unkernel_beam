# Getting started

This page takes you from nothing to a Linux machine you drive from an
Erlang shell: you boot it, run a program in it, share a directory with it
and stop it. Read it first; the other guides go deeper into each part.

## What you need

Erlang/OTP 29, rebar3, and `npm` to fetch the kernel once. No C or
WebAssembly toolchain.

```sh
git clone https://github.com/benoitc/unkernel_beam
cd unkernel_beam
make fetch    # downloads unkernel.wasm (11 MB) from npm, once
make shell    # compiles, then an Erlang shell with everything loaded
```

## Boot a machine

```erlang
1> {ok, Vm} = unkernel_beam:boot(#{}).
{ok,<0.139.0>}
```

`boot/1` returns once the kernel has started; it keeps booting in the
background. The machine is linked to your shell, and one machine runs per
node.

## Run a program

```erlang
2> {ok, #{stdout := Uname}} = unkernel_beam:exec(Vm, "uname", ["-a"]).
{ok,#{stdout =>
          <<"Linux unkernel 7.3.4+ #61333373f687 Tue Nov 24 17:43:08 UTC 2026 aarch64 Linux\n">>,
      stderr => <<>>,signal => undefined,exit_code => 0}}
3> io:put_chars(Uname).
Linux unkernel 7.3.4+ #61333373f687 Tue Nov 24 17:43:08 UTC 2026 aarch64 Linux
ok
```

The first program waits for the base system to boot: about 40 seconds on
an Apple M4 Pro, longer on a slower machine;
the shell says the command is taking a long time, which is expected. After
that, each program takes a few seconds.

## Share a directory

```erlang
4> file:make_dir("/tmp/share"), file:write_file("/tmp/share/hello.txt", <<"hello from the host\n">>).
ok
5> unkernel_beam:mount(Vm, "/mnt/host", "/tmp/share").
ok
6> unkernel_beam:exec(Vm, "cat", ["/mnt/host/hello.txt"]).
{ok,#{stdout => <<"hello from the host\n">>,stderr => <<>>,
      signal => undefined,exit_code => 0}}
7> unkernel_beam:exec(Vm, "sh", ["-c", "echo from the guest > /mnt/host/guest.txt"]).
{ok,#{stdout => <<>>,stderr => <<>>,signal => undefined,
      exit_code => 0}}
8> file:read_file("/tmp/share/guest.txt").
{ok,<<"from the guest\n">>}
```

## Talk to a shell on a pty

```erlang
9> {ok, Sh} = unkernel_beam:spawn(Vm).
{ok,<0.236.0>}
10> uk_tty:write(Sh, <<"echo $((6*7)); exit\n">>).
ok
11> flush().
Shell got {unkernel_tty,<0.236.0>,{output,<<"echo $((6*7)); exit\r\n">>}}
...
Shell got {unkernel_tty,<0.236.0>,{output,<<"42\r\n">>}}
Shell got {unkernel_tty,<0.236.0>,{exit,0}}
ok
```

The shell echoes what you typed, prints `42` and exits; the session ends
with its exit status.

## Watch and type at the console

```erlang
12> ok = unkernel_beam:subscribe(Vm).
13> ok = unkernel_beam:write(Vm, <<"ls /\n">>).
14> flush().
```

You get everything the console printed since boot first, then what comes,
as `{unkernel_output, Vm, Bytes}`.

## Stop

```erlang
15> unkernel_beam:stop(Vm).
ok
```

## The console as a terminal

To use the guest's shell directly instead, boot with the console on your
terminal (Ctrl-] quits):

```sh
make run
```

## Next

- [Run programs](programs.md): input, environment, programs on a pty.
- [Talk over vsock](vsock.md): byte streams to guest programs and TCP ports.
- [Share files](sharing-files.md): read-only mounts and what the guest can
  reach.
