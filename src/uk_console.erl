-module(uk_console).
-moduledoc """
The guest's terminal: its output, and what you type into it.

Two ends. `stdio` is the terminal `erl` runs in, switched to raw mode so
every keystroke reaches the guest as it is typed and the guest's own tty
does the echoing and line editing. `{tcp, Port}` listens on the loopback
interface instead and serves one connection; connect with
`socat -,raw,echo=0 TCP:127.0.0.1:Port`. Output written before anybody
connects is kept and sent on connect.

Ctrl-] ends the session either way, as it does in `npx unkernel`.
""".

-export([start_link/2, write/2]).

%% Ctrl-]
-define(QUIT, 16#1D).

-doc "Start the console. `Owner` is told `uk_console_quit` on Ctrl-].".
start_link(stdio, Owner) ->
    Self = self(),
    Pid = spawn_link(fun() -> stdio_init(Owner, Self) end),
    receive {Pid, ready} -> {ok, Pid} end;
start_link(log, _Owner) ->
    %% Output only, for a run with no terminal: a boot log, or a test.
    Self = self(),
    Pid = spawn_link(fun() -> Self ! {self(), ready}, stdio_loop() end),
    receive {Pid, ready} -> {ok, Pid} end;
start_link({tcp, Port}, Owner) ->
    Self = self(),
    Pid = spawn_link(fun() -> tcp_init(Port, Owner, Self) end),
    receive {Pid, ready} -> {ok, Pid} end.

-doc "Write the guest's output, in order: returns once it is written.".
write(Pid, Bytes) ->
    Ref = monitor(process, Pid),
    Pid ! {write, self(), Ref, Bytes},
    receive
        {Ref, ok} -> demonitor(Ref, [flush]), ok;
        {'DOWN', Ref, process, Pid, _} -> ok
    end.

%%% --------------------------------------------------------------- stdio ---

stdio_init(Owner, Parent) ->
    _ = shell:start_interactive({noshell, raw}),
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    Self = self(),
    spawn_link(fun() -> stdio_reader(Self, Owner) end),
    Parent ! {self(), ready},
    stdio_loop().

stdio_loop() ->
    receive
        {write, From, Ref, Bytes} ->
            ok = io:put_chars(standard_io, Bytes),
            From ! {Ref, ok},
            stdio_loop()
    end.

stdio_reader(Console, Owner) ->
    case io:get_chars(standard_io, "", 1) of
        <<?QUIT>> -> Owner ! uk_console_quit;
        Bytes when is_binary(Bytes) ->
            uk_vm:input(Bytes),
            stdio_reader(Console, Owner);
        eof -> Owner ! uk_console_quit;
        {error, _} -> Owner ! uk_console_quit
    end.

%%% ----------------------------------------------------------------- tcp ---

tcp_init(Port, Owner, Parent) ->
    {ok, L} = gen_tcp:listen(Port, [binary, {active, false}, {reuseaddr, true},
                                    {ip, loopback}]),
    io:format("[unkernel_beam] console on 127.0.0.1:~b; "
              "connect with: socat -,raw,echo=0 TCP:127.0.0.1:~b~n", [Port, Port]),
    Self = self(),
    spawn_link(fun() -> accept(L, Self) end),
    Parent ! {self(), ready},
    tcp_loop(undefined, [], Owner).

accept(L, Console) ->
    {ok, S} = gen_tcp:accept(L),
    ok = gen_tcp:controlling_process(S, Console),
    Console ! {connected, S}.

tcp_loop(Sock, Held, Owner) ->
    receive
        {connected, S} ->
            ok = gen_tcp:send(S, lists:reverse(Held)),
            ok = inet:setopts(S, [{active, true}]),
            tcp_loop(S, [], Owner);
        {write, From, Ref, Bytes} when Sock =:= undefined ->
            From ! {Ref, ok},
            tcp_loop(Sock, [Bytes | Held], Owner);
        {write, From, Ref, Bytes} ->
            _ = gen_tcp:send(Sock, Bytes),
            From ! {Ref, ok},
            tcp_loop(Sock, Held, Owner);
        {tcp, Sock, Data} ->
            case binary:split(Data, <<?QUIT>>) of
                [Before, _] -> send_input(Before), Owner ! uk_console_quit;
                [All] -> send_input(All)
            end,
            tcp_loop(Sock, Held, Owner);
        {tcp_closed, Sock} ->
            Owner ! uk_console_quit
    end.

send_input(<<>>) -> ok;
send_input(Bytes) -> uk_vm:input(Bytes).
