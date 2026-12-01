-module(uk_restore_SUITE).
-moduledoc """
Snapshots of the whole machine: boot the base system once, with a host
directory mounted, save it twice, once going on and once stopping, then
restore each save and check what the restored machines have.

It boots the kernel, so it runs only when `UNKERNEL_BOOT=1` is set and
`priv/unkernel.wasm` is there (`make fetch`); it skips otherwise. CI sets
it. The cases run in order: the first one makes the files the others
restore.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0, suite/0, init_per_suite/1, end_per_suite/1]).
-export([snapshot_lets_the_machine_go_on/1, restore_takes_up_where_it_was_saved/1,
         two_restores_draw_their_own_random/1, snapshot_with_stop_keeps_the_end/1,
         restore_refuses_an_option_that_differs/1]).

suite() -> [{timetrap, {minutes, 40}}].

all() ->
    [snapshot_lets_the_machine_go_on, restore_takes_up_where_it_was_saved,
     two_restores_draw_their_own_random, snapshot_with_stop_keeps_the_end,
     restore_refuses_an_option_that_differs].

init_per_suite(Config) ->
    Kernel = filename:join(code:priv_dir(unkernel_beam), "unkernel.wasm"),
    case {os:getenv("UNKERNEL_BOOT"), filelib:is_regular(Kernel)} of
        {"1", true} -> Config;
        {"1", false} -> {fail, "UNKERNEL_BOOT=1 but no priv/unkernel.wasm: run make fetch"};
        _ -> {skip, "set UNKERNEL_BOOT=1 to boot the kernel (about 40 seconds)"}
    end.

end_per_suite(_Config) ->
    ok.

%%% --------------------------------------------------------------- cases ---

%% The machine is saved with a share mounted and a guest program holding
%% one of its files open, and goes on; a second save, with `stop', ends it.
snapshot_lets_the_machine_go_on(Config) ->
    Vm = boot(Config, #{}, "console-boot.log"),
    Share = share(Config),
    ok = filelib:ensure_path(Share),
    ok = file:write_file(filename:join(Share, "hello.txt"), <<"from the host\n">>),
    ok = file:write_file(filename:join(Share, "held.txt"), <<"held open\n">>),
    ok = unkernel_beam:mount(Vm, "/mnt/host", Share),
    %% It reads the file it opened once /tmp/go appears, after a restore.
    {ok, #{exit_code := 0}} =
        sh(Vm, "setsid sh -c 'exec 3</mnt/host/held.txt; "
               "while [ ! -e /tmp/go ]; do sleep 0.1; done; cat <&3 > /tmp/held.out' "
               "</dev/null >/dev/null 2>&1 &"),
    {ok, #{exit_code := 0}} = sh(Vm, "echo kept > /tmp/before"),
    {ok, #{stdout := Uptime}} = unkernel_beam:exec(Vm, "cat", ["/proc/uptime"]),
    ok = file:write_file(file(Config, "uptime"), Uptime),
    ok = unkernel_beam:snapshot(Vm, file(Config, "going-on.snap")),
    {ok, #{exit_code := 0}} = sh(Vm, "echo later > /tmp/after"),
    ok = unkernel_beam:snapshot(Vm, file(Config, "stopped.snap"), #{stop => true}),
    false = is_process_alive(Vm),
    ct:pal("snapshots: ~b and ~b KiB",
           [filelib:file_size(file(Config, F)) div 1024 || F <- ["going-on.snap", "stopped.snap"]]).

%% What the machine held then, and nothing it did after; its clock goes on,
%% and its share is still there, the file held open across it included.
restore_takes_up_where_it_was_saved(Config) ->
    Vm = restore(Config, "going-on.snap"),
    try
        {ok, #{stdout := <<"kept\n">>}} = unkernel_beam:exec(Vm, "cat", ["/tmp/before"]),
        {ok, #{exit_code := 1}} = sh(Vm, "test -e /tmp/after"),
        {ok, #{stdout := Uptime}} = unkernel_beam:exec(Vm, "cat", ["/proc/uptime"]),
        {ok, Saved} = file:read_file(file(Config, "uptime")),
        true = seconds(Uptime) >= seconds(Saved),
        {ok, #{stdout := <<"from the host\n">>}} =
            unkernel_beam:exec(Vm, "cat", ["/mnt/host/hello.txt"]),
        {ok, #{exit_code := 0}} = sh(Vm, "echo back > /mnt/host/back.txt"),
        {ok, <<"back\n">>} = file:read_file(filename:join(share(Config), "back.txt")),
        {ok, #{exit_code := 0}} = sh(Vm, "touch /tmp/go"),
        {ok, #{stdout := <<"held open\n">>}} =
            sh(Vm, "i=0; while [ ! -s /tmp/held.out ] && [ $i -lt 100 ]; do "
                   "sleep 0.1; i=$((i+1)); done; cat /tmp/held.out")
    after
        unkernel_beam:stop(Vm)
    end.

%% The kernel reseeds its random numbers on each restore: two machines from
%% one file do not share them.
two_restores_draw_their_own_random(Config) ->
    [A, B] = [begin
                  Vm = restore(Config, "going-on.snap"),
                  try
                      {ok, #{stdout := R}} = sh(Vm, "head -c 16 /dev/urandom | od -An -tx1"),
                      R
                  after
                      unkernel_beam:stop(Vm)
                  end
              end || _ <- [1, 2]],
    true = A =/= B.

snapshot_with_stop_keeps_the_end(Config) ->
    Vm = restore(Config, "stopped.snap"),
    try
        {ok, #{stdout := <<"kept\nlater\n">>}} =
            unkernel_beam:exec(Vm, "cat", ["/tmp/before", "/tmp/after"])
    after
        unkernel_beam:stop(Vm)
    end.

restore_refuses_an_option_that_differs(Config) ->
    process_flag(trap_exit, true),
    File = file(Config, "stopped.snap"),
    {error, {restore, File, {differs, [memory_mib]}}} =
        unkernel_beam:boot(#{restore => File, memory_mib => 256}),
    {error, {restore, _, not_a_snapshot}} =
        unkernel_beam:boot(#{restore => file(Config, "uptime")}),
    %% The shared directory has to be there to be served again.
    Share = share(Config),
    ok = file:rename(Share, Share ++ ".away"),
    Missing = iolist_to_binary(filename:absname(Share)),
    try
        {error, {restore, File, {share_missing, Missing}}} =
            unkernel_beam:boot(#{restore => File})
    after
        ok = file:rename(Share ++ ".away", Share)
    end.

%%% ------------------------------------------------------------- helpers ---

boot(Config, Opts, LogName) ->
    Vm = start(Config, Opts, LogName),
    %% The first program waits for the base system to boot.
    Wait = #{timeout => timer:minutes(20)},
    {Us, {ok, #{exit_code := 0}}} =
        timer:tc(fun() -> unkernel_beam:exec(Vm, "true", [], Wait) end),
    ct:pal("booted: the first program answered ~.1f s after boot/1", [Us / 1.0e6]),
    Vm.

restore(Config, Name) ->
    Vm = start(Config, #{restore => file(Config, Name)},
               "console-" ++ Name ++ "-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".log"),
    {Us, {ok, #{exit_code := 0}}} =
        timer:tc(fun() -> unkernel_beam:exec(Vm, "true", [], #{timeout => timer:minutes(20)}) end),
    ct:pal("restored ~s: the first program answered ~.1f s after boot/1", [Name, Us / 1.0e6]),
    Vm.

start(Config, Opts, LogName) ->
    Log = filename:join(?config(priv_dir, Config), LogName),
    Writer = spawn(fun() -> {ok, F} = file:open(Log, [write, raw, binary]),
                            console_log(F) end),
    {ok, Vm} = unkernel_beam:boot(Opts#{output => Writer}),
    unlink(Vm),
    Vm.

sh(Vm, Cmd) -> unkernel_beam:exec(Vm, "sh", ["-c", Cmd]).

share(Config) -> filename:join(?config(priv_dir, Config), "share").

file(Config, Name) -> filename:join(?config(priv_dir, Config), Name).

seconds(Uptime) ->
    [S | _] = string:split(Uptime, " "),
    binary_to_float(S).

console_log(F) ->
    receive {unkernel_output, _, B} -> ok = file:write(F, B), console_log(F) end.
