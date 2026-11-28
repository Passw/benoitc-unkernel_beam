-module(uk_vsock_SUITE).
-moduledoc """
The host's end of vsock and the kwtty client, against a guest scripted in
the test: each case plays the guest's side of the packets by hand, so it
runs in milliseconds and needs no kernel.
""".

-export([all/0]).
-export([refused/1, connect_send_receive/1, credit_stalls_and_resumes/1,
         half_close/1, listen_accepts/1, passive_recv_gives_credit/1,
         unknown_port_is_refused/1, exec_collects_outputs/1,
         exec_reports_a_signal/1, connect_hands_over_the_stream/1]).

-define(OP_REQUEST, 1).
-define(OP_RESPONSE, 2).
-define(OP_RST, 3).
-define(OP_SHUTDOWN, 4).
-define(OP_RW, 5).
-define(OP_CREDIT_UPDATE, 6).
-define(OP_CREDIT_REQUEST, 7).

all() ->
    [refused, connect_send_receive, credit_stalls_and_resumes, half_close,
     listen_accepts, passive_recv_gives_credit, unknown_port_is_refused,
     exec_collects_outputs, exec_reports_a_signal,
     connect_hands_over_the_stream].

%%% --------------------------------------------------------------- cases ---

refused(_) ->
    V = start(),
    Caller = async(fun() -> uk_vsock:connect(V, 7, #{}) end),
    #{op := ?OP_REQUEST, src_port := L, dst_port := 7} = next(),
    guest(V, 7, L, ?OP_RST, 0, 0, 0, <<>>),
    {error, econnrefused} = await(Caller),
    nothing_more().

connect_send_receive(_) ->
    V = start(),
    {C, L} = established(V, 9000, 4096),
    ok = uk_vsock:send(C, <<"ping">>),
    #{op := ?OP_RW, payload := <<"ping">>, src_port := L} = next(),
    guest(V, 9000, L, ?OP_RW, 0, 4096, 0, <<"pong">>),
    <<"pong">> = receive {vsock, C, D} -> D after 1000 -> error(no_data) end,
    %% The guest closes both sides: the host says it is closed and answers
    %% with a RST.
    guest(V, 9000, L, ?OP_SHUTDOWN, 3, 4096, 4, <<>>),
    ok = receive {vsock_closed, C} -> ok after 1000 -> error(no_close) end,
    #{op := ?OP_RST} = next(),
    {error, closed} = uk_vsock:send(C, <<"late">>).

credit_stalls_and_resumes(_) ->
    V = start(),
    {C, L} = established(V, 9001, 10),
    Sender = async(fun() -> uk_vsock:send(C, binary:copy(<<"x">>, 25)) end),
    #{op := ?OP_RW, payload := P1} = next(),
    10 = byte_size(P1),
    #{op := ?OP_CREDIT_REQUEST} = next(),
    running = peek(Sender),
    guest(V, 9001, L, ?OP_CREDIT_UPDATE, 0, 10, 10, <<>>),
    #{op := ?OP_RW, payload := P2} = next(),
    10 = byte_size(P2),
    #{op := ?OP_CREDIT_REQUEST} = next(),
    guest(V, 9001, L, ?OP_CREDIT_UPDATE, 0, 10, 20, <<>>),
    #{op := ?OP_RW, payload := P3} = next(),
    5 = byte_size(P3),
    ok = await(Sender).

half_close(_) ->
    V = start(),
    {C, L} = established(V, 9002, 4096),
    ok = uk_vsock:shutdown(C),
    #{op := ?OP_SHUTDOWN, flags := 2} = next(),
    {error, closed} = uk_vsock:send(C, <<"x">>),
    %% Reading still works after a half-close.
    guest(V, 9002, L, ?OP_RW, 0, 4096, 0, <<"still">>),
    <<"still">> = receive {vsock, C, D} -> D after 1000 -> error(no_data) end,
    guest(V, 9002, L, ?OP_SHUTDOWN, 2, 4096, 0, <<>>),
    ok = receive {vsock_closed, C} -> ok after 1000 -> error(no_close) end,
    %% Both directions are done: the host shuts down both, then waits for
    %% the guest's RST.
    #{op := ?OP_SHUTDOWN, flags := 3} = next(),
    guest(V, 9002, L, ?OP_RST, 0, 0, 0, <<>>),
    nothing_more().

listen_accepts(_) ->
    V = start(),
    {ok, Listener} = uk_vsock:listen(V, 5000),
    {error, eaddrinuse} = uk_vsock:listen(V, 5000),
    guest(V, 1234, 5000, ?OP_REQUEST, 0, 4096, 0, <<>>),
    #{op := ?OP_RESPONSE, src_port := 5000, dst_port := 1234} = next(),
    C = receive {vsock_connection, Listener, Conn} -> Conn after 1000 -> error(none) end,
    guest(V, 1234, 5000, ?OP_RW, 0, 4096, 0, <<"hello\n">>),
    <<"hello\n">> = receive {vsock, C, D} -> D after 1000 -> error(no_data) end,
    ok = uk_vsock:unlisten(Listener),
    guest(V, 1235, 5000, ?OP_REQUEST, 0, 4096, 0, <<>>),
    #{op := ?OP_RST, dst_port := 1235} = next().

passive_recv_gives_credit(_) ->
    V = start(),
    {C, L} = established(V, 9003, 4096, false),
    Big = binary:copy(<<"y">>, 200000),
    guest(V, 9003, L, ?OP_RW, 0, 4096, 0, Big),
    %% Nothing is read yet: no credit goes back, and no message comes.
    nothing_more(),
    ok = receive {vsock, C, _} -> error(active) after 50 -> ok end,
    {ok, Big} = uk_vsock:recv(C, 1000),
    %% 200000 of the 262144 given are used, more than half: an update.
    #{op := ?OP_CREDIT_UPDATE, fwd_cnt := 200000} = next(),
    {error, timeout} = uk_vsock:recv(C, 10).

unknown_port_is_refused(_) ->
    V = start(),
    guest(V, 77, 5555, ?OP_RW, 0, 4096, 0, <<"stray">>),
    #{op := ?OP_RST, src_port := 5555, dst_port := 77} = next().

exec_collects_outputs(_) ->
    V = start(),
    Exec = async(fun() ->
                     uk_tty:exec(V, "sh", ["-c", "cat; echo err >&2"],
                                 #{input => <<"in">>, timeout => 5000})
                 end),
    {L, Open} = kwtty_open(V),
    %% The program, its arguments and pipes are in the OPEN frame.
    {_, _} = binary:match(Open, <<"sh">>),
    {_, _} = binary:match(Open, <<"cat; echo err >&2">>),
    {_, _} = binary:match(Open, <<133, 0, 0>>),
    {2, <<"in">>} = kwtty_frame(),
    {7, <<>>} = kwtty_frame(),
    to_kwtty(V, L, [tty(2, <<"in">>), tty(8, <<"err\n">>), tty(4, <<0, 3, 0>>)]),
    {ok, #{stdout := <<"in">>, stderr := <<"err\n">>, exit_code := 3,
           signal := undefined}} = await(Exec).

exec_reports_a_signal(_) ->
    V = start(),
    Exec = async(fun() -> uk_tty:exec(V, "sleep", ["9"], #{timeout => 5000}) end),
    {L, _} = kwtty_open(V),
    {7, <<>>} = kwtty_frame(),
    to_kwtty(V, L, [tty(4, <<1, 9, 0>>)]),
    {ok, #{exit_code := undefined, signal := 9}} = await(Exec).

connect_hands_over_the_stream(_) ->
    V = start(),
    Conn = async(fun() ->
                     {ok, C} = uk_tty:connect(V, 8000, #{timeout => 5000}),
                     %% Bytes that came with OPENED come first, as data.
                     First = receive {vsock, C, D} -> D after 1000 -> none end,
                     ok = uk_vsock:send(C, <<"GET">>),
                     {First, receive {vsock, C, D2} -> D2 after 1000 -> none end}
                 end),
    {L, Open} = kwtty_open(V, <<"HTTP">>),
    {_, _} = binary:match(Open, <<134, 2, 0, 8000:16/little>>),
    #{op := ?OP_RW, payload := <<"GET">>} = next(),
    guest(V, 1022, L, ?OP_RW, 0, 65536, 3, <<"/1.0">>),
    {<<"HTTP">>, <<"/1.0">>} = await(Conn).

%%% ------------------------------------------------------------- helpers ---

start() ->
    Self = self(),
    {ok, V} = uk_vsock:start_link(fun(P) -> Self ! {to_guest, decode(P)} end),
    V.

established(V, Port, Credit) -> established(V, Port, Credit, true).

established(V, Port, Credit, Active) ->
    Self = self(),
    Caller = async(fun() ->
                       {ok, C} = uk_vsock:connect(V, Port, #{active => Active}),
                       ok = uk_vsock:controlling_process(C, Self),
                       C
                   end),
    #{op := ?OP_REQUEST, src_port := L} = next(),
    guest(V, Port, L, ?OP_RESPONSE, 0, Credit, 0, <<>>),
    {await(Caller), L}.

%% Run Fun in a process of its own; the test stays the guest.
async(Fun) ->
    spawn_monitor(fun() -> exit({done, Fun()}) end).

await({_Pid, Ref}) ->
    receive {'DOWN', Ref, process, _, {done, R}} -> R;
            {'DOWN', Ref, process, _, Why} -> error(Why)
    after 5000 -> error(timeout)
    end.

peek({Pid, _}) ->
    case is_process_alive(Pid) of true -> running; false -> ended end.

next() ->
    receive {to_guest, P} -> P after 1000 -> error(no_packet) end.

nothing_more() ->
    receive {to_guest, P} -> error({unexpected, P}) after 50 -> ok end.

guest(V, Src, Dst, Op, Flags, BufAlloc, FwdCnt, Payload) ->
    uk_vsock:from_guest(V, <<2:64/little, 2:64/little, Src:32/little, Dst:32/little,
                             (byte_size(Payload)):32/little, 1:16/little,
                             Op:16/little, Flags:32/little, BufAlloc:32/little,
                             FwdCnt:32/little, Payload/binary>>).

decode(<<_:64, _:64, Src:32/little, Dst:32/little, _Len:32/little, _T:16/little,
         Op:16/little, Flags:32/little, BufAlloc:32/little, FwdCnt:32/little,
         Payload/binary>>) ->
    #{src_port => Src, dst_port => Dst, op => Op, flags => Flags,
      buf_alloc => BufAlloc, fwd_cnt => FwdCnt, payload => Payload}.

%% Play kwtty: accept the connection on port 1022, read OPEN, answer
%% OPENED, with `Extra' bytes after it in the same packet.
kwtty_open(V) -> kwtty_open(V, <<>>).

kwtty_open(V, Extra) ->
    #{op := ?OP_REQUEST, src_port := L, dst_port := 1022} = next(),
    guest(V, 1022, L, ?OP_RESPONSE, 0, 65536, 0, <<>>),
    {1, Open} = kwtty_frame(),
    <<1:16/little, _Size:8/binary, _/binary>> = Open,
    Features = 1 bor 2,
    Opened = tty(1, <<1:16/little, Features:32/little, 42:32/little, 0:32>>),
    to_kwtty(V, L, [Opened, Extra]),
    put(kwtty_port, L),
    {L, Open}.

kwtty_frame() ->
    #{op := ?OP_RW, payload := <<T, _F, Len:16/little, P:Len/binary>>} = next(),
    {T, P}.

to_kwtty(V, L, Frames) ->
    guest(V, 1022, L, ?OP_RW, 0, 65536, 0, iolist_to_binary(Frames)).

tty(Type, Payload) -> <<Type, 0, (byte_size(Payload)):16/little, Payload/binary>>.
