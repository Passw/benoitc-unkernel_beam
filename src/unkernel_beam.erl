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
| `vm.mount(path, nodeFs(dir))` | `mount/3,4`, `unmount/2` |
| `createKernel({ distro, disks })` | `boot/1` with `distro`, `disks`, `data` |
| `createKernel({ net: directBackend() })` | `boot/1` with `net` |
| `kernel.snapshot()` | `snapshot/2,3` |
| `createKernel({ restore })` | `boot/1` with `restore` |

Programs run through the guest's terminal server, kwtty, which the base
system starts on vsock once it has booted; `exec/4` and the others wait for
it, five minutes unless you pass `timeout`. One machine runs per node.
""".

-compile({no_auto_import, [spawn/1, spawn/4]}).

-export([main/0, main/1, main_tcp/0, start/0, start/1]).
-export([boot/1, stop/1, subscribe/1, unsubscribe/1, write/2, resize/3]).
-export([exec/3, exec/4, spawn/1, spawn/4, connect/2, connect/3]).
-export([vsock_listen/2, vsock_connect/2, vsock_connect/3]).
-export([mount/3, mount/4, unmount/2]).
-export([snapshot/2, snapshot/3]).

-export_type([vm/0, boot_opts/0, exec_opts/0, exec_result/0, spawn_opts/0,
              snapshot_opts/0]).

-doc "A running machine: the `uk_vm` process.".
-type vm() :: pid().

-doc "What `boot/1` takes.".
-type boot_opts() :: #{console => none | stdio | log | {tcp, inet:port_number()},
                       output => pid(),
                       memory_mib => pos_integer(),
                       cmdline => iodata(),
                       vsock => boolean(),
                       compile => boolean(),
                       distro => alpine | debian | file:filename_all(),
                       disks => [file:filename_all()
                                 | #{path := file:filename_all(),
                                     read_only => boolean()}],
                       data => file:filename_all(),
                       net => boolean() | #{host_loopback => boolean()},
                       restore => file:filename_all()}.

-doc "What `snapshot/3` takes.".
-type snapshot_opts() :: #{stop => boolean(),
                           drop_caches => boolean(),
                           timeout => timeout()}.

-doc "What `exec/4` takes.".
-type exec_opts() :: #{input => iodata(),
                       env => #{unicode:chardata() => unicode:chardata()},
                       cwd => unicode:chardata(),
                       user => unicode:chardata() | non_neg_integer(),
                       timeout => timeout(),
                       max_buffer => non_neg_integer()}.

-doc """
How a program ended: `exit_code` when it exited, `signal` (its number) when
a signal ended it; the other one is `undefined`.
""".
-type exec_result() :: #{stdout := binary(),
                         stderr := binary(),
                         exit_code := non_neg_integer() | undefined,
                         signal := non_neg_integer() | undefined}.

-doc "What `spawn/4` takes.".
-type spawn_opts() :: #{pty => boolean(),
                        cols => non_neg_integer(),
                        rows => non_neg_integer(),
                        term => unicode:chardata(),
                        env => #{unicode:chardata() => unicode:chardata()},
                        cwd => unicode:chardata(),
                        user => unicode:chardata() | non_neg_integer(),
                        timeout => timeout()}.

-doc "Boot with the console on this terminal, then halt the node.".
-spec main() -> no_return().
main() -> main([]).

-doc """
`main/0` with `boot/1` options from the command line, as `-s` passes them:
`distro=alpine`, `data=PATH`, `net`, `restore=PATH`.
""".
-spec main([atom()]) -> no_return().
main(Args) -> halt_with(start(maps:merge(#{console => stdio}, cli_opts(Args)))).

-doc "Boot with the console on `127.0.0.1:2323`, then halt the node.".
-spec main_tcp() -> no_return().
main_tcp() -> halt_with(start(#{console => {tcp, 2323}})).

-doc #{equiv => start(#{})}.
-spec start() -> {exit, integer(), term()} | quit.
start() -> start(#{}).

-doc """
Boot and wait. `Opts` are `boot/1`'s, with `console` `stdio` unless set.
Answers how it ended: `{exit, Code, Reason}`, or `quit` after Ctrl-] or a
closed console connection.
""".
-spec start(boot_opts()) -> {exit, integer(), term()} | quit.
start(Opts) ->
    {ok, Vm} = boot(maps:merge(#{console => stdio}, Opts)),
    unlink(Vm),
    Result = receive
                 {unkernel_exit, Vm, Code, Reason} -> {exit, Code, Reason};
                 uk_console_quit -> quit
             end,
    ok = stop(Vm),
    Result.

cli_opts(Args) ->
    maps:from_list([cli_opt(string:split(atom_to_list(A), "=")) || A <- Args]).

cli_opt(["distro", Name]) ->
    {distro, case Name of
                 "alpine" -> alpine;
                 "debian" -> debian;
                 Path -> Path
             end};
cli_opt(["data", Path]) -> {data, Path};
cli_opt(["net"]) -> {net, true};
cli_opt(["restore", Path]) -> {restore, Path};
cli_opt(Other) -> error({bad_argument, lists:join("=", Other)}).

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
- `compile`: `false` to boot interpreted even when `make unit` has built
  the kernel's compiled code; `true`, the default, runs it;
- `distro`: `alpine` or `debian`, an image `make alpine` or `make debian`
  fetched, or the path of a distro image; the guest boots it under an
  overlay root instead of the base shell, with 512 MiB unless
  `memory_mib` says otherwise;
- `disks`: more disks, each a path or `#{path, read_only}`;
- `data`: the path of the data disk, which keeps the distro's changes
  between boots; made from the kernel's template when it does not exist;
- `net`: `true` to give the guest a network, which reaches what this node
  reaches; `#{host_loopback => true}` also makes the gateway, `10.0.2.2`,
  the host's `127.0.0.1`. Off unless set;
- `restore`: a file `snapshot/3` wrote; the machine starts where that one
  was saved, with its options (`memory_mib`, `cmdline`, `vsock`, `distro`,
  `disks`, `data`, `net`). One given beside it must say the same.
  `{error, {restore, File, Why}}` when it cannot: another kernel build
  (`another_kernel`), a disk written since (`{disk_changed, Path}`), a
  shared directory that is gone (`{share_missing, Dir}`), an option that
  differs (`{differs, Keys}`), or a file that is not a snapshot.
""".
-spec boot(boot_opts()) -> {ok, vm()} | {error, term()}.
boot(Opts) ->
    {ok, _} = application:ensure_all_started(wasm),
    uk_vm:start_link(Opts#{owner => self()}).

-doc #{equiv => snapshot(Vm, File, #{})}.
-spec snapshot(vm(), file:filename_all()) -> ok | {error, term()}.
snapshot(Vm, File) -> snapshot(Vm, File, #{}).

-doc """
Save the running machine to `File`, for `boot/1` with `restore` to start
from: what runs in it, what it holds in memory, its clock. The kernel parks
every task at a point where all of its state is in memory, the host copies
that memory but for its free pages, and the machine goes on. `Opts`:

- `stop`: `true` to stop the machine at the snapshot, so that nothing runs
  after it and its disks stay as the snapshot has them;
- `drop_caches`: sync and drop the guest's file cache first, for a smaller
  file; as `stop` unless set;
- `timeout`: how long to wait for every task to park, 60 s unless set.

A restore needs the disks as they were: a data disk the machine writes
after a snapshot without `stop` makes that snapshot one it refuses. Host
directories mounted with `mount/3,4` stay mounted, and a restore serves
them again from the same host directories; other connections do not
survive it. A task that does not park in time (`{not_parked, Task}`) or
packets still on their way to the guest (`{busy, What}`) make the kernel
resume everything, and the snapshot is tried again every 100 ms until
`timeout`; one of them is the error when it runs out. Other errors:
`timeout`, `in_progress`.
""".
-spec snapshot(vm(), file:filename_all(), snapshot_opts()) -> ok | {error, term()}.
snapshot(Vm, File, Opts) -> uk_vm:snapshot(Vm, File, Opts).

-doc "Stop the machine at once.".
-spec stop(vm()) -> ok.
stop(Vm) ->
    try uk_vm:stop(Vm) catch exit:_ -> ok end.

-doc """
Get the console's output as `{unkernel_output, Vm, Bytes}`: what is kept
since boot (the last MiB), then everything as it comes.
""".
-spec subscribe(vm()) -> ok.
subscribe(Vm) -> uk_console:subscribe(uk_vm:console(Vm), self()).

-doc "Stop getting the console's output.".
-spec unsubscribe(vm()) -> ok.
unsubscribe(Vm) -> uk_console:unsubscribe(uk_vm:console(Vm), self()).

-doc "Type `Bytes` at the console.".
-spec write(vm(), iodata()) -> ok.
write(Vm, Bytes) -> uk_vm:input(Vm, iolist_to_binary(Bytes)).

-doc "Resize the console; the foreground program gets `SIGWINCH`.".
-spec resize(vm(), non_neg_integer(), non_neg_integer()) -> ok.
resize(Vm, Cols, Rows) when is_integer(Cols), is_integer(Rows) ->
    uk_vm:console_size(Vm, Cols, Rows).

%%% ------------------------------------------------------------ programs ---

-doc #{equiv => exec(Vm, File, Args, #{})}.
-spec exec(vm(), unicode:chardata(), [unicode:chardata()]) ->
          {ok, exec_result()} | {error, term()}.
exec(Vm, File, Args) -> exec(Vm, File, Args, #{}).

-doc """
Run `File` with `Args` on pipes and wait for it:
`{ok, #{stdout, stderr, exit_code, signal}}`, also for a non-zero exit.
`Opts`: `input`, fed to its stdin; `env`, a map; `cwd`; `user`; `timeout`,
how long to wait for the guest's kwtty; `max_buffer`. See `uk_tty:exec/4`.
""".
-spec exec(vm(), unicode:chardata(), [unicode:chardata()], exec_opts()) ->
          {ok, exec_result()} | {error, term()}.
exec(Vm, File, Args, Opts) ->
    with_vsock(Vm, fun(V) -> uk_tty:exec(V, File, Args, Opts) end).

-doc "A login shell on its own pty.".
-spec spawn(vm()) -> {ok, uk_tty:session()} | {error, term()}.
spawn(Vm) -> spawn(Vm, undefined, [], #{}).

-doc """
Start `File` with `Args`, on a pty unless `Opts` has `pty => false`, and
return the session. The caller gets `{unkernel_tty, Session, Event}`;
`uk_tty` has the events and `write/2`, `resize/3`, `kill/1,2`, `eof/1` and
`close/1`. `Opts` on a pty: `cols`, `rows`, `term`; and `env`, `cwd`,
`user`, `timeout`.
""".
-spec spawn(vm(), unicode:chardata() | undefined, [unicode:chardata()], spawn_opts()) ->
          {ok, uk_tty:session()} | {error, term()}.
spawn(Vm, File, Args, Opts) ->
    Kind = case maps:get(pty, Opts, true) of
               true -> pty;
               false -> pipes
           end,
    with_vsock(Vm, fun(V) -> uk_tty:open(V, Kind, File, Args, Opts) end).

-doc #{equiv => connect(Vm, Port, #{})}.
-spec connect(vm(), 1..65535) -> {ok, uk_vsock:conn()} | {error, term()}.
connect(Vm, Port) -> connect(Vm, Port, #{}).

-doc """
Connect to TCP port `Port` on the guest's loopback, through kwtty, with no
network: a `uk_vsock` connection owned by the caller. `{error, econnrefused}`
when nothing listens there.
""".
-spec connect(vm(), 1..65535, #{timeout => timeout(), active => boolean()}) ->
          {ok, uk_vsock:conn()} | {error, term()}.
connect(Vm, Port, Opts) ->
    with_vsock(Vm, fun(V) -> uk_tty:connect(V, Port, Opts) end).

%%% --------------------------------------------------------------- vsock ---

-doc """
Listen on vsock port `Port`: guest programs connect to CID 2 there, for
example `kwbox vsock connect 5000`. The caller gets
`{vsock_connection, Listener, Conn}` for each.
""".
-spec vsock_listen(vm(), non_neg_integer()) -> {ok, uk_vsock:listener()} | {error, term()}.
vsock_listen(Vm, Port) -> with_vsock(Vm, fun(V) -> uk_vsock:listen(V, Port) end).

-doc #{equiv => vsock_connect(Vm, Port, #{})}.
-spec vsock_connect(vm(), non_neg_integer()) -> {ok, uk_vsock:conn()} | {error, term()}.
vsock_connect(Vm, Port) -> vsock_connect(Vm, Port, #{}).

-doc "Connect to a guest program listening on vsock port `Port`.".
-spec vsock_connect(vm(), non_neg_integer(), #{timeout => timeout(), active => boolean()}) ->
          {ok, uk_vsock:conn()} | {error, term()}.
vsock_connect(Vm, Port, Opts) ->
    with_vsock(Vm, fun(V) -> uk_vsock:connect(V, Port, Opts) end).

%%% -------------------------------------------------------------- mounts ---

-doc #{equiv => mount(Vm, GuestPath, HostDir, #{})}.
-spec mount(vm(), unicode:chardata(), file:filename_all()) -> ok | {error, term()}.
mount(Vm, GuestPath, HostDir) -> mount(Vm, GuestPath, HostDir, #{}).

-doc """
Share host directory `HostDir` with the guest at `GuestPath`, over 9p:
what the guest writes there lands in `HostDir`, and what you change in
`HostDir` the guest sees. It returns once the guest has mounted it.
`Opts`: `read_only`, `true` to refuse every change from the guest;
`timeout`, how long to wait for the guest's kwtty. See `uk_9p` for what
the guest can and cannot reach.
""".
-spec mount(vm(), unicode:chardata(), file:filename_all(),
            #{read_only => boolean(), timeout => timeout()}) -> ok | {error, term()}.
mount(Vm, GuestPath, HostDir, Opts) ->
    Path = guest_path(GuestPath),
    ReadOnly = maps:get(read_only, Opts, false),
    with_vsock(Vm, fun(V) ->
        P9 = uk_vm:ninep(Vm),
        case uk_9p:add(P9, HostDir, ReadOnly, Path) of
            {ok, Name} ->
                Args = [<<"9p">>, Name, Path | [<<"ro">> || ReadOnly]],
                case guest_run(V, <<"/usr/bin/kwbox">>, Args, Opts) of
                    ok -> ok;
                    {error, _} = E -> ok = uk_9p:remove(P9, Name), E
                end;
            {error, _} = E ->
                E
        end
    end).

-doc "Unmount `GuestPath` in the guest and stop serving it.".
-spec unmount(vm(), unicode:chardata()) -> ok | {error, term()}.
unmount(Vm, GuestPath) ->
    Path = guest_path(GuestPath),
    with_vsock(Vm, fun(V) ->
        P9 = uk_vm:ninep(Vm),
        case uk_9p:export_at(P9, Path) of
            {ok, Name} ->
                R = guest_run(V, <<"umount">>, [Path], #{}),
                ok = uk_9p:remove(P9, Name),
                R;
            {error, _} = E ->
                E
        end
    end).

%% Run a tool as root and turn a failure into its last line of output.
guest_run(V, File, Args, Opts) ->
    case uk_tty:exec(V, File, Args, Opts#{user => root}) of
        {ok, #{exit_code := 0}} ->
            ok;
        {ok, #{stdout := Out, stderr := Err}} ->
            Text = case string:trim(Err) of <<>> -> string:trim(Out); T -> T end,
            {error, {guest, lists:last([<<>> | binary:split(Text, <<"\n">>, [global])])}};
        {error, _} = E ->
            E
    end.

%% An absolute guest path, not the root, with no `..', as the SDK takes it.
guest_path(P) ->
    B = unicode:characters_to_binary(P),
    Parts = [X || X <- binary:split(B, <<"/">>, [global]), X =/= <<>>, X =/= <<".">>],
    Bad = not is_binary(B) orelse binary:first(B) =/= $/ orelse Parts =:= []
        orelse lists:member(<<"..">>, Parts)
        orelse binary:match(B, [<<0>>, <<",">>]) =/= nomatch,
    Bad andalso error(badarg),
    iolist_to_binary([[$/, X] || X <- Parts]).

with_vsock(Vm, Fun) ->
    case uk_vm:vsock(Vm) of
        undefined -> {error, enodev};
        V -> Fun(V)
    end.
