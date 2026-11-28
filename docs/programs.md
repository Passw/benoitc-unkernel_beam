# Run programs

This page shows you how to run programs in the guest from Erlang: one
program whose output you want back (`exec`), or a program you talk to while
it runs, on a pty or on pipes (`spawn`). You need it whenever you want the
guest to do work for you without typing at its console.

Programs are started by the guest's terminal server, kwtty, which the base
system starts once it has booted. The first call after `boot/1` waits for
it, up to five minutes unless you pass `timeout` (in milliseconds).

## Run a program and get its output

```erlang
{ok, R} = unkernel_beam:exec(Vm, "uname", ["-a"]),
#{stdout := Out, stderr := Err, exit_code := 0, signal := undefined} = R.
```

`exec/3,4` runs the program on pipes and waits until it ends. It answers
`{ok, Result}` also when the program fails: a non-zero `exit_code`, or the
number of the `signal` that ended it.

```erlang
{ok, #{stdout := <<"out\n">>, stderr := <<"err\n">>, exit_code := 7}} =
    unkernel_beam:exec(Vm, "sh", ["-c", "echo out; echo err >&2; exit 7"]).
```

Give it input, environment variables, a working directory or a user:

```erlang
{ok, #{stdout := Sum}} =
    unkernel_beam:exec(Vm, "sha256sum", [], #{input => <<"hello">>}),
{ok, #{stdout := <<"hi\n/tmp\n">>}} =
    unkernel_beam:exec(Vm, "sh", ["-c", "echo $GREETING; pwd"],
                       #{env => #{"GREETING" => "hi"}, cwd => "/tmp"}).
```

Notes:

- `input` is written to the program's stdin, then stdin is closed.
- Each output keeps at most `max_buffer` bytes (64 MiB unless set). A
  program that writes more gets `SIGKILL`, and `exec` answers
  `{error, enobufs}`.
- The base shell's programs run as root. `user` takes a name or a uid.

## Run a program on a pty

```erlang
{ok, Sh} = unkernel_beam:spawn(Vm),          % a login shell
ok = uk_tty:write(Sh, <<"echo hello; exit 3\n">>),
flush().
%% Shell got {unkernel_tty, Sh, {output, <<"...hello\r\n">>}}
%% Shell got {unkernel_tty, Sh, {exit, 3}}
```

`spawn/1` starts a login shell on a pty of its own. `spawn/4` starts any
program:

```erlang
{ok, Top} = unkernel_beam:spawn(Vm, "top", [], #{cols => 120, rows => 40}).
```

The process that calls `spawn` owns the session and gets its events:

| message | when |
| --- | --- |
| `{unkernel_tty, S, {output, Bytes}}` | the program wrote to its pty |
| `{unkernel_tty, S, {exit, Code}}` | it exited; the session is over |
| `{unkernel_tty, S, {signal, Number}}` | a signal ended it; the session is over |
| `{unkernel_tty, S, {error, Reason}}` | the session was lost |

Drive it with `uk_tty`:

```erlang
ok = uk_tty:write(Top, <<"q">>),             % what you type
ok = uk_tty:resize(Top, 80, 24),             % the program gets SIGWINCH
ok = uk_tty:kill(Top, "INT"),                % a signal, by name
ok = uk_tty:close(Top).                      % hang up
```

## Run a program on pipes

```erlang
{ok, Gz} = unkernel_beam:spawn(Vm, "gzip", ["-c"], #{pty => false}),
ok = uk_tty:write(Gz, <<"hello\n">>),
ok = uk_tty:eof(Gz).                         % end of stdin
%% {unkernel_tty, Gz, {stdout, Bytes}} ..., then {unkernel_tty, Gz, {exit, 0}}
```

With `pty => false` the program gets plain pipes: what you write is its
stdin, byte for byte, and you get `{stdout, Bytes}` and `{stderr, Bytes}`
apart. `uk_tty:eof/1` closes its stdin; `uk_tty:kill/1` sends `SIGTERM`.

## Notes

- Everything a program writes is sent to you as it comes. A program never
  waits for you to read.
- Programs are aarch64 code emulated inside a kernel that runs on an
  interpreter, so each one takes seconds to start. See the timings in the
  README.
- `exec` and `spawn` answer `{error, enodev}` on a machine booted with
  `vsock => false`.
