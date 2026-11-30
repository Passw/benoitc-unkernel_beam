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
-export([boots_alpine/1, distro_disk_is_read_only/1, data_disk_keeps_changes/1]).

suite() -> [{timetrap, {minutes, 40}}].

all() ->
    [boots_alpine, distro_disk_is_read_only, data_disk_keeps_changes].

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

%%% ------------------------------------------------------------- helpers ---

boot(Config, Data, LogName) ->
    Log = filename:join(?config(priv_dir, Config), LogName),
    Writer = spawn(fun() -> {ok, F} = file:open(Log, [write, raw, binary]),
                            console_log(F) end),
    {ok, Vm} = unkernel_beam:boot(#{distro => alpine, data => Data, output => Writer}),
    unlink(Vm),
    ct:pal("console: ~s", [Log]),
    %% The first program waits for Alpine to boot.
    {Us, {ok, #{exit_code := 0}}} =
        timer:tc(fun() -> unkernel_beam:exec(Vm, "true", [], #{timeout => timer:minutes(20)}) end),
    ct:pal("booted: the first program answered ~.1f s after boot/1", [Us / 1.0e6]),
    Vm.

console_log(F) ->
    receive {unkernel_output, _, B} -> ok = file:write(F, B), console_log(F) end.
