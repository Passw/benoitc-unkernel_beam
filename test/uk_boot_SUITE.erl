-module(uk_boot_SUITE).
-moduledoc """
The whole machine: boot the kernel once and drive it through the public
API, as a user would.

A boot takes about 40 seconds on the interpreter, so this suite runs
only when `UNKERNEL_BOOT=1` is set and `priv/unkernel.wasm` is there
(`make fetch`); it skips otherwise. CI sets it.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0, suite/0, init_per_suite/1, end_per_suite/1]).
-export([exec_runs_a_program/1, exec_feeds_input/1, exec_reports_exit_and_stderr/1,
         spawn_a_shell_on_a_pty/1, guest_connects_to_a_vsock_listener/1,
         connect_reaches_a_guest_tcp_port/1, mount_shares_a_directory/1,
         read_only_mount_refuses_writes/1, console_round_trip/1]).

suite() -> [{timetrap, {minutes, 30}}].

all() ->
    [exec_runs_a_program, exec_feeds_input, exec_reports_exit_and_stderr,
     spawn_a_shell_on_a_pty, guest_connects_to_a_vsock_listener,
     connect_reaches_a_guest_tcp_port, mount_shares_a_directory,
     read_only_mount_refuses_writes, console_round_trip].

init_per_suite(Config) ->
    Kernel = filename:join(code:priv_dir(unkernel_beam), "unkernel.wasm"),
    case {os:getenv("UNKERNEL_BOOT"), filelib:is_regular(Kernel)} of
        {"1", true} ->
            Log = filename:join(?config(priv_dir, Config), "console.log"),
            Writer = spawn(fun() -> {ok, F} = file:open(Log, [write, raw, binary]),
                                    console_log(F) end),
            {ok, Vm} = unkernel_beam:boot(#{output => Writer}),
            unlink(Vm),
            ct:pal("console: ~s", [Log]),
            %% The first program waits for the base system to boot.
            Wait = #{timeout => timer:minutes(20)},
            {Us, {ok, #{exit_code := 0}}} =
                timer:tc(fun() -> unkernel_beam:exec(Vm, "true", [], Wait) end),
            ct:pal("booted: the first program answered ~.1f s after boot/1",
                   [Us / 1.0e6]),
            [{vm, Vm} | Config];
        {"1", false} ->
            {fail, "UNKERNEL_BOOT=1 but no priv/unkernel.wasm: run make fetch"};
        _ ->
            {skip, "set UNKERNEL_BOOT=1 to boot the kernel (about 40 seconds)"}
    end.

end_per_suite(Config) ->
    unkernel_beam:stop(?config(vm, Config)).

console_log(F) ->
    receive {unkernel_output, _, B} -> ok = file:write(F, B), console_log(F) end.

%%% --------------------------------------------------------------- cases ---

exec_runs_a_program(Config) ->
    {ok, #{stdout := <<"Linux", _/binary>>, exit_code := 0}} =
        unkernel_beam:exec(vm(Config), "uname", ["-s"]).

exec_feeds_input(Config) ->
    {ok, #{stdout := <<"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824  -\n">>}} =
        unkernel_beam:exec(vm(Config), "sha256sum", [], #{input => <<"hello">>}).

exec_reports_exit_and_stderr(Config) ->
    {ok, #{stdout := <<"out\n">>, stderr := <<"err\n">>, exit_code := 7}} =
        unkernel_beam:exec(vm(Config), "sh", ["-c", "echo out; echo err >&2; exit 7"]).

spawn_a_shell_on_a_pty(Config) ->
    {ok, Sh} = unkernel_beam:spawn(vm(Config)),
    ok = uk_tty:write(Sh, <<"echo pty-$((6*7)); exit 3\n">>),
    {{exit, 3}, Out} = pty_output(Sh, <<>>),
    {match, _} = re:run(Out, <<"pty-42\r\n">>).

guest_connects_to_a_vsock_listener(Config) ->
    Vm = vm(Config),
    {ok, L} = unkernel_beam:vsock_listen(Vm, 5000),
    Self = self(),
    spawn_link(fun() ->
        Self ! {ran, unkernel_beam:exec(Vm, "sh", ["-c", "echo hello | kwbox vsock connect 5000"])}
    end),
    C = receive {vsock_connection, L, Conn} -> Conn after 120000 -> ct:fail(no_connection) end,
    <<"hello\n">> = read_all(C, <<>>),
    ok = uk_vsock:close(C),
    {ok, #{exit_code := 0}} = receive {ran, R} -> R after 120000 -> ct:fail(no_exit) end.

connect_reaches_a_guest_tcp_port(Config) ->
    Vm = vm(Config),
    {ok, Srv} = unkernel_beam:spawn(Vm, "sh", ["-c", "echo hello-tcp | nc -l -p 8000"],
                                    #{pty => false}),
    C = connect_retry(Vm, 30),
    ok = uk_vsock:send(C, <<"from-erlang\n">>),
    <<"hello-tcp\n">> = receive {vsock, C, D} -> D after 60000 -> ct:fail(no_data) end,
    ok = uk_vsock:close(C),
    {{exit, 0}, <<"from-erlang\n">>} = pipe_output(Srv, <<>>).

mount_shares_a_directory(Config) ->
    Vm = vm(Config),
    Dir = share_dir(Config, "share"),
    ok = file:write_file(filename:join(Dir, "from-host.txt"), <<"hello from the host\n">>),
    {Us, ok} = timer:tc(fun() -> unkernel_beam:mount(Vm, "/mnt/host", Dir) end),
    ct:pal("mount took ~b ms", [Us div 1000]),
    {ok, #{stdout := <<"hello from the host\n">>}} =
        unkernel_beam:exec(Vm, "cat", ["/mnt/host/from-host.txt"]),
    {ok, #{exit_code := 0}} =
        unkernel_beam:exec(Vm, "sh", ["-c", "echo from-guest > /mnt/host/from-guest.txt"]),
    {ok, <<"from-guest\n">>} = file:read_file(filename:join(Dir, "from-guest.txt")),
    {ok, #{stdout := <<"from-guest.txt\nfrom-host.txt\n">>}} =
        unkernel_beam:exec(Vm, "ls", ["/mnt/host"]),
    ok = unkernel_beam:unmount(Vm, "/mnt/host"),
    {ok, #{stdout := <<>>}} = unkernel_beam:exec(Vm, "ls", ["/mnt/host"]).

read_only_mount_refuses_writes(Config) ->
    Vm = vm(Config),
    Dir = share_dir(Config, "ro"),
    ok = file:write_file(filename:join(Dir, "keep.txt"), <<"keep\n">>),
    ok = unkernel_beam:mount(Vm, "/mnt/ro", Dir, #{read_only => true}),
    {ok, #{stdout := <<"keep\n">>}} = unkernel_beam:exec(Vm, "cat", ["/mnt/ro/keep.txt"]),
    {ok, #{exit_code := Code}} =
        unkernel_beam:exec(Vm, "sh", ["-c", "echo no > /mnt/ro/new.txt"]),
    true = Code =/= 0,
    {ok, ["keep.txt"]} = file:list_dir(Dir),
    ok = unkernel_beam:unmount(Vm, "/mnt/ro").

console_round_trip(Config) ->
    Vm = vm(Config),
    ok = unkernel_beam:subscribe(Vm),
    ok = unkernel_beam:write(Vm, <<"echo console-$((40+2))\n">>),
    ok = wait_for(<<"console-42\r\n">>, <<>>),
    ok = unkernel_beam:unsubscribe(Vm).

%%% ------------------------------------------------------------- helpers ---

vm(Config) -> ?config(vm, Config).

share_dir(Config, Name) ->
    Dir = filename:join(?config(priv_dir, Config), Name),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    Dir.

pty_output(S, Acc) ->
    receive
        {unkernel_tty, S, {output, B}} -> pty_output(S, <<Acc/binary, B/binary>>);
        {unkernel_tty, S, End} -> {End, Acc}
    after 120000 -> ct:fail({timeout, Acc})
    end.

pipe_output(S, Acc) ->
    receive
        {unkernel_tty, S, {stdout, B}} -> pipe_output(S, <<Acc/binary, B/binary>>);
        {unkernel_tty, S, {stderr, _}} -> pipe_output(S, Acc);
        {unkernel_tty, S, End} -> {End, Acc}
    after 120000 -> ct:fail({timeout, Acc})
    end.

read_all(C, Acc) ->
    receive
        {vsock, C, D} -> read_all(C, <<Acc/binary, D/binary>>);
        {vsock_closed, C} -> Acc
    after 120000 -> ct:fail({timeout, Acc})
    end.

connect_retry(Vm, 0) -> ct:fail({no_tcp, unkernel_beam:connect(Vm, 8000)});
connect_retry(Vm, N) ->
    case unkernel_beam:connect(Vm, 8000) of
        {ok, C} -> C;
        {error, econnrefused} -> timer:sleep(2000), connect_retry(Vm, N - 1)
    end.

wait_for(Needle, Acc) ->
    receive
        {unkernel_output, _, B} ->
            All = <<Acc/binary, B/binary>>,
            case binary:match(All, Needle) of
                nomatch -> wait_for(Needle, All);
                _ -> ok
            end
    after 120000 -> ct:fail({timeout, Acc})
    end.
