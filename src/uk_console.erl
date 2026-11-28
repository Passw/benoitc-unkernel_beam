-module(uk_console).
-moduledoc """
The guest's console: where its output goes, and what you type into it.

The console has one terminal end, or none:

- `stdio` is the terminal `erl` runs in, switched to raw mode so every
  keystroke reaches the guest as it is typed and the guest's own tty does the
  echoing and line editing;
- `{tcp, Port}` listens on the loopback interface instead and serves one
  connection; connect with `socat -,raw,echo=0 TCP:127.0.0.1:Port`;
- `log` writes the output to this node's standard output and reads nothing;
- `none` has no terminal: you write with `unkernel_beam:write/2` and read
  by subscribing.

Ctrl-] on a terminal end ends the session, as it does in `npx unkernel`.

Any process can subscribe: it gets `{unkernel_output, Vm, Bytes}`, first
everything kept since boot (the last MiB), then the output as it comes, as
the SDK's `vm.output` stream does.
""".

-export([start_link/2, write/2, subscribe/2, unsubscribe/2]).

%% Ctrl-]
-define(QUIT, 16#1D).
%% How much output is kept for subscribers that come later, as the SDK does.
-define(BACKLOG, 1 bsl 20).

-record(st, {dev, vm, owner, subs = #{}, backlog = queue:new(), kept = 0}).

-doc """
Start the console for machine `Vm`. `Mode`: `stdio`, `{tcp, Port}`, `log`
or `none`. `Opts`: `owner`, told `uk_console_quit` on Ctrl-]; `output`, a
pid subscribed from the start.
""".
start_link(Mode, Opts) ->
    Self = self(),
    Pid = spawn_link(fun() -> init(Mode, Opts, Self) end),
    receive {Pid, ready} -> {ok, Pid} end.

-doc "Write the guest's output, in order: returns once it is written.".
write(Pid, Bytes) ->
    Ref = monitor(process, Pid),
    Pid ! {write, self(), Ref, Bytes},
    receive
        {Ref, ok} -> demonitor(Ref, [flush]), ok;
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

subscribe(Pid, Sub) -> Pid ! {subscribe, Sub}, ok.
unsubscribe(Pid, Sub) -> Pid ! {unsubscribe, Sub}, ok.

%%% ---------------------------------------------------------------- loop ---

init(Mode, Opts, Parent) ->
    Owner = maps:get(owner, Opts, undefined),
    Dev = device(Mode, Owner),
    St0 = #st{dev = Dev, vm = maps:get(vm, Opts, Parent), owner = Owner},
    St = case maps:get(output, Opts, undefined) of
             undefined -> St0;
             Sub -> add_sub(Sub, St0)
         end,
    Parent ! {self(), ready},
    loop(St).

device(stdio, Owner) ->
    _ = shell:start_interactive({noshell, raw}),
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    spawn_link(fun() -> stdio_reader(Owner) end),
    stdio;
device(log, _Owner) ->
    stdio;
device(none, _Owner) ->
    none;
device({tcp, Port}, _Owner) ->
    {ok, L} = gen_tcp:listen(Port, [binary, {active, false}, {reuseaddr, true},
                                    {ip, loopback}]),
    io:format("[unkernel_beam] console on 127.0.0.1:~b; "
              "connect with: socat -,raw,echo=0 TCP:127.0.0.1:~b~n", [Port, Port]),
    Self = self(),
    spawn_link(fun() -> accept(L, Self) end),
    {tcp, undefined}.

loop(#st{dev = Dev, subs = Subs, vm = Vm} = St) ->
    receive
        {write, From, Ref, Bytes} ->
            ok = put_out(Dev, Bytes),
            _ = [S ! {unkernel_output, Vm, Bytes} || S <- maps:keys(Subs)],
            From ! {Ref, ok},
            loop(keep(Bytes, St));
        {subscribe, Sub} ->
            loop(add_sub(Sub, St));
        {unsubscribe, Sub} ->
            case maps:take(Sub, Subs) of
                {Mon, Subs1} -> demonitor(Mon, [flush]), loop(St#st{subs = Subs1});
                error -> loop(St)
            end;
        {'DOWN', _, process, Sub, _} ->
            loop(St#st{subs = maps:remove(Sub, Subs)});
        {connected, S} ->
            %% Everything kept so far, then live.
            _ = gen_tcp:send(S, queue:to_list(St#st.backlog)),
            ok = inet:setopts(S, [{active, true}]),
            loop(St#st{dev = {tcp, S}});
        {tcp, S, Data} when Dev =:= {tcp, S} ->
            case binary:split(Data, <<?QUIT>>) of
                [Before, _] -> send_input(Before), quit(St);
                [All] -> send_input(All)
            end,
            loop(St);
        {tcp_closed, S} when Dev =:= {tcp, S} ->
            quit(St),
            loop(St#st{dev = {tcp, undefined}})
    end.

put_out(stdio, Bytes) -> io:put_chars(standard_io, Bytes);
put_out({tcp, undefined}, _Bytes) -> ok;
put_out({tcp, S}, Bytes) -> _ = gen_tcp:send(S, Bytes), ok;
put_out(none, _Bytes) -> ok.

add_sub(Sub, #st{subs = Subs, vm = Vm, backlog = B} = St) ->
    case maps:is_key(Sub, Subs) of
        true -> St;
        false ->
            _ = [Sub ! {unkernel_output, Vm, Bytes} || Bytes <- queue:to_list(B)],
            St#st{subs = Subs#{Sub => monitor(process, Sub)}}
    end.

%% The last MiB or so: whole writes, the oldest dropped first, the newest
%% always kept.
keep(Bytes, #st{backlog = B, kept = K} = St) ->
    trim(St#st{backlog = queue:in(Bytes, B), kept = K + byte_size(Bytes)}).

trim(#st{kept = K, backlog = B} = St) when K > ?BACKLOG ->
    case queue:out(B) of
        {{value, Old}, B1} ->
            case queue:is_empty(B1) of
                true -> St;
                false -> trim(St#st{backlog = B1, kept = K - byte_size(Old)})
            end
    end;
trim(St) ->
    St.

quit(#st{owner = undefined}) -> ok;
quit(#st{owner = Owner}) -> Owner ! uk_console_quit, ok.

%%% ------------------------------------------------------------- readers ---

stdio_reader(Owner) ->
    case io:get_chars(standard_io, "", 1) of
        <<?QUIT>> -> tell_quit(Owner);
        Bytes when is_binary(Bytes) ->
            uk_vm:input(Bytes),
            stdio_reader(Owner);
        eof -> tell_quit(Owner);
        {error, _} -> tell_quit(Owner)
    end.

tell_quit(undefined) -> ok;
tell_quit(Owner) -> Owner ! uk_console_quit, ok.

accept(L, Console) ->
    {ok, S} = gen_tcp:accept(L),
    ok = gen_tcp:controlling_process(S, Console),
    Console ! {connected, S}.

send_input(<<>>) -> ok;
send_input(Bytes) -> uk_vm:input(Bytes).
