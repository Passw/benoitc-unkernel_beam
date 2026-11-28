-module(unkernel_beam).
-moduledoc """
Boot unkernel, Linux compiled to WebAssembly, on erlang_wasm, and give it a
terminal.

    make run      # the console is this terminal; Ctrl-] quits
    make tcp      # the console is 127.0.0.1:2323

`start/1` is the same from a shell: it blocks until the kernel stops or the
console is closed, and answers how it ended.
""".

-export([main/0, main_tcp/0, start/0, start/1]).

-doc "Boot with the console on this terminal, then halt the node.".
main() -> halt_with(start(#{console => stdio})).

-doc "Boot with the console on `127.0.0.1:2323`, then halt the node.".
main_tcp() -> halt_with(start(#{console => {tcp, 2323}})).

start() -> start(#{}).

-doc """
Boot and wait. `Opts`: `console`, `stdio` (the default) or `{tcp, Port}`;
`memory_mib`, guest memory; `cmdline`, extra kernel arguments; `compile`,
`true` for erlang_wasm's compiled tier.
""".
start(Opts) ->
    {ok, _} = application:ensure_all_started(wasm),
    {ok, Console} = uk_console:start_link(maps:get(console, Opts, stdio), self()),
    {ok, Vm} = uk_vm:start_link(Opts#{console => Console, owner => self()}),
    unlink(Vm),
    Result = receive
                 {unkernel_exit, Code, Reason} -> {exit, Code, Reason};
                 uk_console_quit -> quit
             end,
    try uk_vm:stop() catch exit:_ -> ok end,
    Result.

halt_with(Result) ->
    io:format("~n[unkernel_beam] ~p~n", [Result]),
    erlang:halt(case Result of quit -> 0; {exit, Code, _} -> Code end).
