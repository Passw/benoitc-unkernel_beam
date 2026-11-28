-module(unkernel_beam).
-moduledoc """
Boot unkernel, Linux compiled to WebAssembly, on erlang_wasm, and work with
it from Erlang the way the JavaScript SDK does from JavaScript.

    make run      # the console is this terminal; Ctrl-] quits
    make tcp      # the console is 127.0.0.1:2323

`start/1` boots and blocks until the kernel stops or the console is closed.
`boot/1` boots and returns the machine, which you then drive:

    {ok, Vm} = unkernel_beam:boot(#{output => self()}),
    ok = unkernel_beam:write(Vm, <<"uname -a\n">>),
    {ok, #{stdout := Out}} = unkernel_beam:exec(Vm, "uname", ["-a"]),
    {ok, Sh} = unkernel_beam:spawn(Vm),
    {ok, Conn} = unkernel_beam:connect(Vm, 8000),
    ok = unkernel_beam:stop(Vm).

| JavaScript SDK | here |
| --- | --- |
| `createKernel(opts)` | `boot/1` |
| `vm.output`, `vm.onOutput` | `subscribe/1`: `{unkernel_output, Vm, Bytes}` |
| `vm.write`, `vm.resize` | `write/2`, `resize/3` |
| `vm.exited` | `{unkernel_exit, Vm, Code, Reason}` to the caller of `boot/1` |
| `vm.exec(file, args, opts)` | `exec/3,4` |
| `vm.spawn(file, args, opts)` | `spawn/1,4`, then `uk_tty` |
| `vm.connect(port)` | `connect/2,3`, then `uk_vsock` |
| `vm.vsock.listen`, `vm.vsock.connect` | `vsock_listen/2`, `vsock_connect/2,3` |

Programs run through the guest's terminal server, kwtty, which the base
system starts on vsock once it has booted; `exec/4` and the others wait for
it, five minutes unless you pass `timeout`. One machine runs per node.
""".

-compile({no_auto_import, [spawn/1, spawn/4]}).

-export([main/0, main_tcp/0, start/0, start/1]).
-export([boot/1, stop/1, subscribe/1, unsubscribe/1, write/2, resize/3]).
-export([exec/3, exec/4, spawn/1, spawn/4, connect/2, connect/3]).
-export([vsock_listen/2, vsock_connect/2, vsock_connect/3]).

-doc "Boot with the console on this terminal, then halt the node.".
main() -> halt_with(start(#{console => stdio})).

-doc "Boot with the console on `127.0.0.1:2323`, then halt the node.".
main_tcp() -> halt_with(start(#{console => {tcp, 2323}})).

start() -> start(#{}).

-doc """
Boot and wait. `Opts` are `boot/1`'s, with `console` `stdio` unless set.
Answers how it ended: `{exit, Code, Reason}`, or `quit` after Ctrl-] or a
closed console connection.
""".
start(Opts) ->
    {ok, Vm} = boot(maps:merge(#{console => stdio}, Opts)),
    unlink(Vm),
    Result = receive
                 {unkernel_exit, Vm, Code, Reason} -> {exit, Code, Reason};
                 uk_console_quit -> quit
             end,
    ok = stop(Vm),
    Result.

halt_with(Result) ->
    io:format("~n[unkernel_beam] ~p~n", [Result]),
    erlang:halt(case Result of quit -> 0; {exit, Code, _} -> Code end).

%%% ------------------------------------------------------------- machine ---

-doc """
Boot a machine, linked to the caller, and return it once the kernel has
started. The caller gets `{unkernel_exit, Vm, Code, Reason}` when the kernel
stops. `Opts`:

- `console`: `none` (the default), `stdio`, `{tcp, Port}` or `log`;
- `output`: a pid that gets the console's output from the first byte;
- `memory_mib`: guest memory, 128 unless set;
- `cmdline`: kernel arguments after the bundled ones;
- `vsock`: `false` to leave the device out, and with it `exec`, `spawn`
  and `connect`;
- `compile`: `true` for erlang_wasm's compiled tier.
""".
boot(Opts) ->
    {ok, _} = application:ensure_all_started(wasm),
    uk_vm:start_link(Opts#{owner => self()}).

-doc "Stop the machine at once.".
stop(Vm) ->
    try uk_vm:stop(Vm) catch exit:_ -> ok end.

-doc """
Get the console's output as `{unkernel_output, Vm, Bytes}`: what is kept
since boot (the last MiB), then everything as it comes.
""".
subscribe(Vm) -> uk_console:subscribe(uk_vm:console(Vm), self()).

unsubscribe(Vm) -> uk_console:unsubscribe(uk_vm:console(Vm), self()).

-doc "Type `Bytes` at the console.".
write(Vm, Bytes) -> uk_vm:input(Vm, iolist_to_binary(Bytes)).

-doc "Resize the console; the foreground program gets `SIGWINCH`.".
resize(Vm, Cols, Rows) when is_integer(Cols), is_integer(Rows) ->
    uk_vm:console_size(Vm, Cols, Rows).

%%% ------------------------------------------------------------ programs ---

-doc #{equiv => exec(Vm, File, Args, #{})}.
exec(Vm, File, Args) -> exec(Vm, File, Args, #{}).

-doc """
Run `File` with `Args` on pipes and wait for it:
`{ok, #{stdout, stderr, exit_code, signal}}`, also for a non-zero exit.
`Opts`: `input`, fed to its stdin; `env`, a map; `cwd`; `user`; `timeout`,
how long to wait for the guest's kwtty; `max_buffer`. See `uk_tty:exec/4`.
""".
exec(Vm, File, Args, Opts) ->
    with_vsock(Vm, fun(V) -> uk_tty:exec(V, File, Args, Opts) end).

-doc "A login shell on its own pty.".
spawn(Vm) -> spawn(Vm, undefined, [], #{}).

-doc """
Start `File` with `Args`, on a pty unless `Opts` has `pty => false`, and
return the session. The caller gets `{unkernel_tty, Session, Event}`;
`uk_tty` has the events and `write/2`, `resize/3`, `kill/1,2`, `eof/1` and
`close/1`. `Opts` on a pty: `cols`, `rows`, `term`; and `env`, `cwd`,
`user`, `timeout`.
""".
spawn(Vm, File, Args, Opts) ->
    Kind = case maps:get(pty, Opts, true) of
               true -> pty;
               false -> pipes
           end,
    with_vsock(Vm, fun(V) -> uk_tty:open(V, Kind, File, Args, Opts) end).

-doc #{equiv => connect(Vm, Port, #{})}.
connect(Vm, Port) -> connect(Vm, Port, #{}).

-doc """
Connect to TCP port `Port` on the guest's loopback, through kwtty, with no
network: a `uk_vsock` connection owned by the caller. `{error, econnrefused}`
when nothing listens there.
""".
connect(Vm, Port, Opts) ->
    with_vsock(Vm, fun(V) -> uk_tty:connect(V, Port, Opts) end).

%%% --------------------------------------------------------------- vsock ---

-doc """
Listen on vsock port `Port`: guest programs connect to CID 2 there, for
example `kwbox vsock connect 5000`. The caller gets
`{vsock_connection, Listener, Conn}` for each.
""".
vsock_listen(Vm, Port) -> with_vsock(Vm, fun(V) -> uk_vsock:listen(V, Port) end).

-doc #{equiv => vsock_connect(Vm, Port, #{})}.
vsock_connect(Vm, Port) -> vsock_connect(Vm, Port, #{}).

-doc "Connect to a guest program listening on vsock port `Port`.".
vsock_connect(Vm, Port, Opts) ->
    with_vsock(Vm, fun(V) -> uk_vsock:connect(V, Port, Opts) end).

with_vsock(Vm, Fun) ->
    case uk_vm:vsock(Vm) of
        undefined -> {error, enodev};
        V -> Fun(V)
    end.
