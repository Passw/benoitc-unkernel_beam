-module(uk_distro_SUITE).
-moduledoc """
A distro on the block device: boot Alpine from its image with a data disk,
then boot it again on the same data disk, and drive it through the public
API.

Each boot runs Alpine's init after the kernel's, so this suite runs only
when `UNKERNEL_DISTRO=1` is set and `priv/unkernel.wasm` and
`priv/alpine.erofs` are there (`make fetch alpine`); it skips otherwise. CI
sets it.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0, suite/0, init_per_suite/1, end_per_suite/1]).
-export([boots_alpine/1, distro_disk_is_read_only/1, data_disk_keeps_changes/1,
         restore_needs_the_data_disk_as_it_was/1, prepared_once_restores_many_times/1]).

suite() -> [{timetrap, {minutes, 40}}].

all() ->
    [boots_alpine, distro_disk_is_read_only, data_disk_keeps_changes,
     restore_needs_the_data_disk_as_it_was, prepared_once_restores_many_times].

init_per_suite(Config) ->
    Priv = code:priv_dir(unkernel_beam),
    Need = [filename:join(Priv, F) || F <- ["unkernel.wasm", "alpine.erofs"]],
    case {os:getenv("UNKERNEL_DISTRO"), lists:all(fun filelib:is_regular/1, Need)} of
        {"1", true} ->
            Data = filename:join(?config(priv_dir, Config), "data.img"),
            [{data, Data}, {vm, boot(Config, Data, "console-1.log")} | Config];
        {"1", false} ->
            {fail, "UNKERNEL_DISTRO=1 but no priv/unkernel.wasm or priv/alpine.erofs: "
                   "run make fetch alpine"};
        _ ->
            {skip, "set UNKERNEL_DISTRO=1 to boot Alpine (a few minutes)"}
    end.

end_per_suite(Config) ->
    unkernel_beam:stop(?config(vm, Config)).

%%% --------------------------------------------------------------- cases ---

boots_alpine(Config) ->
    {ok, #{stdout := Release, exit_code := 0}} =
        unkernel_beam:exec(?config(vm, Config), "cat", ["/etc/os-release"]),
    {match, _} = re:run(Release, <<"^ID=alpine$">>, [multiline]),
    {ok, #{stdout := Mounts}} = unkernel_beam:exec(?config(vm, Config), "cat", ["/proc/mounts"]),
    {match, _} = re:run(Mounts, <<"^/dev/wda \\S+ erofs ro">>, [multiline]),
    {match, _} = re:run(Mounts, <<"^/dev/wdb /data ext4 rw">>, [multiline]).

%% The guest cannot write its image, even as root.
distro_disk_is_read_only(Config) ->
    {ok, #{exit_code := Code}} =
        unkernel_beam:exec(?config(vm, Config), "sh", ["-c", "echo x > /dev/wda"],
                           #{user => 0}),
    true = Code =/= 0.

%% A file written in one boot is there in the next, on the same data disk.
data_disk_keeps_changes(Config) ->
    {ok, #{exit_code := 0}} =
        unkernel_beam:exec(?config(vm, Config), "sh",
                           ["-c", "echo kept > /home/user/kept.txt && sync"]),
    ok = unkernel_beam:stop(?config(vm, Config)),
    Vm = boot(Config, ?config(data, Config), "console-2.log"),
    try
        {ok, #{stdout := <<"kept\n">>, exit_code := 0}} =
            unkernel_beam:exec(Vm, "cat", ["/home/user/kept.txt"])
    after
        unkernel_beam:stop(Vm)
    end.

%% A snapshot does not copy the data disk: a restore needs it as it was,
%% and refuses it once anything has written it since.
restore_needs_the_data_disk_as_it_was(Config) ->
    Data = ?config(data, Config),
    File = filename:join(?config(priv_dir, Config), "alpine.snap"),
    Vm = boot(Config, Data, "console-3.log"),
    {ok, #{exit_code := 0}} =
        unkernel_beam:exec(Vm, "sh", ["-c", "echo saved > /home/user/saved.txt"]),
    ok = unkernel_beam:snapshot(Vm, File, #{stop => true}),
    ct:pal("snapshot: ~b KiB", [filelib:file_size(File) div 1024]),
    Vm2 = restore(Config, File, "console-4.log"),
    try
        {ok, #{stdout := <<"saved\n">>}} =
            unkernel_beam:exec(Vm2, "cat", ["/home/user/saved.txt"]),
        {ok, #{exit_code := 0}} =
            unkernel_beam:exec(Vm2, "sh", ["-c", "echo on > /home/user/on.txt && sync"])
    after
        unkernel_beam:stop(Vm2)
    end,
    process_flag(trap_exit, true),
    Changed = unicode:characters_to_binary(filename:absname(Data)),
    {error, {restore, File, {disk_changed, Changed}}} = unkernel_beam:boot(#{restore => File}).

%% A machine prepared once, without a data disk: what it installs lives in
%% the overlay in its memory, so in the snapshot, and every restore of the
%% file has it. Installed here by hand, as `apk' would, with no network.
prepared_once_restores_many_times(Config) ->
    File = filename:join(?config(priv_dir, Config), "prepared.snap"),
    Vm = start(Config, #{distro => alpine}, "console-5.log"),
    {ok, #{exit_code := 0}} =
        unkernel_beam:exec(Vm, "sh", ["-c", "printf '#!/bin/sh\\necho prepared\\n' "
                                            "> /usr/local/bin/hello && "
                                            "chmod +x /usr/local/bin/hello && adduser -D worker"],
                           #{user => 0}),
    ok = unkernel_beam:snapshot(Vm, File, #{stop => true}),
    [begin
         Vm2 = restore(Config, File, "console-6-" ++ integer_to_list(N) ++ ".log"),
         try
             {ok, #{stdout := <<"prepared\n">>}} =
                 unkernel_beam:exec(Vm2, "/usr/local/bin/hello", []),
             {ok, #{stdout := <<"worker\n">>}} = unkernel_beam:exec(Vm2, "id", ["-un", "worker"])
         after
             unkernel_beam:stop(Vm2)
         end
     end || N <- [1, 2]].

%%% ------------------------------------------------------------- helpers ---

boot(Config, Data, LogName) ->
    start(Config, #{distro => alpine, data => Data}, LogName).

start(Config, Opts, LogName) ->
    Log = filename:join(?config(priv_dir, Config), LogName),
    Writer = spawn(fun() -> {ok, F} = file:open(Log, [write, raw, binary]),
                            console_log(F) end),
    {ok, Vm} = unkernel_beam:boot(Opts#{output => Writer}),
    unlink(Vm),
    ct:pal("console: ~s", [Log]),
    %% The first program waits for Alpine to boot.
    {Us, {ok, #{exit_code := 0}}} =
        timer:tc(fun() -> unkernel_beam:exec(Vm, "true", [], #{timeout => timer:minutes(20)}) end),
    ct:pal("booted: the first program answered ~.1f s after boot/1", [Us / 1.0e6]),
    Vm.

restore(Config, File, LogName) ->
    Log = filename:join(?config(priv_dir, Config), LogName),
    Writer = spawn(fun() -> {ok, F} = file:open(Log, [write, raw, binary]),
                            console_log(F) end),
    T0 = erlang:monotonic_time(millisecond),
    {ok, Vm} = unkernel_beam:boot(#{restore => File, output => Writer}),
    unlink(Vm),
    {ok, #{exit_code := 0}} = unkernel_beam:exec(Vm, "true", [], #{timeout => timer:minutes(20)}),
    ct:pal("restored: the first program answered ~b ms after boot/1",
           [erlang:monotonic_time(millisecond) - T0]),
    Vm.

console_log(F) ->
    receive {unkernel_output, _, B} -> ok = file:write(F, B), console_log(F) end.
