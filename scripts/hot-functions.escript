#!/usr/bin/env escript
%% Write `priv/unkernel.hot': the kernel functions a boot to the prompt
%% spends its time in, one function index per line, which `make unit'
%% compiles ahead of time. The indexes are those of one kernel build, so run
%% this again whenever `UNKERNEL_VERSION' changes, then `make unit'.
%%
%%     escript scripts/hot-functions.escript [BOOTS]
%%
%% From the repository, after `make fetch' and `rebar3 compile'. An
%% interpreted boot first records every function the kernel's tasks run on
%% the way to the prompt. Those are compiled at baseline quality into a unit
%% that only this script loads, and BOOTS compiled boots (20 unless given)
%% then sample each task's current function every millisecond. The functions
%% sampled at least once are the list; the rest of the kernel stays
%% interpreted. A function with little time can go unsampled in a few
%% boots: 5 boots found 157 functions where 20 found 329. About seven
%% minutes on an Apple M4 Pro.
-mode(compile).

-define(KERNEL, "priv/unkernel.wasm").
-define(OUT, "priv/unkernel.hot").

main(Args) ->
    Boots = case Args of
                [] -> 20;
                [N] -> list_to_integer(N)
            end,
    _ = [code:add_patha(E) || E <- filelib:wildcard("_build/default/lib/*/ebin")],
    {ok, _} = application:ensure_all_started(unkernel_beam),
    Ran = boot(fun ran/2, #{}),
    say("~b functions ran in an interpreted boot", [map_size(Ran)]),
    Functions = lists:sort(maps:keys(Ran)),
    {ok, Bin} = file:read_file(?KERNEL),
    {ok, Mod} = wasm:load(Bin),
    {ok, Unit, _} = wasm:precompile(Mod, #{functions => Functions, quality => baseline}),
    File = filename:join(filename:basedir(user_cache, "unkernel_beam"), "profile.unit"),
    ok = filelib:ensure_dir(File),
    ok = file:write_file(File, Unit),
    ok = hold(File),
    say("compiled ~b functions for the profile", [length(Functions)]),
    Samples = lists:foldl(fun(I, Acc) ->
                                  S = boot(fun sampled/2, Acc),
                                  say("boot ~b of ~b: ~b samples", [I, Boots, total(S)]),
                                  S
                          end, #{}, lists:seq(1, Boots)),
    Hot = lists:sort(maps:keys(Samples)),
    ok = file:write_file(?OUT, [[integer_to_list(I), $\n] || I <- Hot]),
    say("~ts: ~b functions, from ~b samples", [?OUT, length(Hot), total(Samples)]),
    halt(0).

%% One boot to the prompt, calling `Look(Tasks, Acc)' every millisecond
%% meanwhile. A path other than the default one, so the machine loads no
%% unit of its own: only what this script holds.
boot(Look, Acc0) ->
    Self = self(),
    Log = spawn_link(fun() -> watch(Self, <<>>) end),
    {ok, Vm} = unkernel_beam:boot(#{module => ?KERNEL, output => Log}),
    Acc = poll(Vm, Look, Acc0),
    ok = unkernel_beam:stop(Vm),
    unlink(Log),
    exit(Log, kill),
    Acc.

poll(Vm, Look, Acc) ->
    receive
        prompt -> Acc
    after 1 ->
        Tasks = [P || P <- element(2, process_info(Vm, links)), is_pid(P)],
        poll(Vm, Look, Look(Tasks, Acc))
    end.

%% The functions each task has run, which it keeps in its dictionary.
ran(Tasks, Acc) ->
    #{inst := Inst} = persistent_term:get({uk_vm, context}),
    Key = {wasm_ir_keys, wasm_instance:id(Inst)},
    lists:foldl(fun(P, A) ->
                        case process_info(P, {dictionary, Key}) of
                            {{dictionary, Key}, Fs} when is_list(Fs) ->
                                lists:foldl(fun(F, A1) -> A1#{F => true} end, A, Fs);
                            _ ->
                                A
                        end
                end, Acc, Tasks).

%% A task running compiled code is in a function named after its position
%% in its unit's function list: `wasm_f_K', or a closure of it.
sampled(Tasks, Acc) ->
    lists:foldl(fun(P, A) ->
                        case process_info(P, current_function) of
                            {current_function, {M, F, _}} -> count(M, F, A);
                            _ -> A
                        end
                end, Acc, Tasks).

count(M, F, Acc) ->
    case re:run(atom_to_list(F), "wasm_f_([0-9]+)", [{capture, all_but_first, list}]) of
        {match, [K]} ->
            case wasm_code_slots:functions(M) of
                {ok, Fs} ->
                    I = lists:nth(list_to_integer(K) + 1, Fs),
                    maps:update_with(I, fun(N) -> N + 1 end, 1, Acc);
                _ ->
                    Acc
            end;
        nomatch ->
            Acc
    end.

total(Samples) -> lists:sum(maps:values(Samples)).

%% The process that loads a unit holds it for as long as it lives.
hold(File) ->
    Self = self(),
    spawn(fun() ->
                  Self ! {held, wasm:preload(File)},
                  receive stop -> ok end
          end),
    receive {held, R} -> R end.

watch(Main, Buf) ->
    receive
        {unkernel_output, _, Bytes} ->
            All = <<Buf/binary, Bytes/binary>>,
            case binary:match(All, <<"~ # ">>) of
                nomatch ->
                    Keep = min(64, byte_size(All)),
                    watch(Main, binary:part(All, byte_size(All) - Keep, Keep));
                _ ->
                    Main ! prompt,
                    watch(Main, <<>>)
            end;
        _ ->
            watch(Main, Buf)
    end.

say(Fmt, Args) ->
    io:format("hot-functions: " ++ Fmt ++ "~n", Args).
