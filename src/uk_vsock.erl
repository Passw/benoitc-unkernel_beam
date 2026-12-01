-module(uk_vsock).
-moduledoc """
The host's end of vsock: byte streams between Erlang processes and programs
in the guest, over the kernel's virtio-vsock device, with no network in
between.

You normally reach it through `unkernel_beam`: `vsock_connect/2,3`,
`vsock_listen/2`, and `connect/2,3`, `exec/3,4` and `spawn/1,4`, which run
over it. A connection works like a `gen_tcp` socket:

    {ok, Conn} = uk_vsock:connect(Vsock, 6000, #{}),
    ok = uk_vsock:send(Conn, <<"ping">>),
    receive {vsock, Conn, Data} -> Data end,
    ok = uk_vsock:close(Conn).

The process that connects, or that listens, owns the connection and gets
its messages: `{vsock, Conn, Bytes}` for data, then `{vsock_closed, Conn}`
once the guest sends nothing more, and `{vsock_connection, Listener, Conn}`
for each guest program that connects to a port it listens on. With
`active => false` nothing is sent; you read with `recv/2`, and the guest
waits while you do not, because the host only gives it credit for what has
been read.

The protocol is the one the JavaScript SDK's `VsockHost` speaks: the host is
CID 2, every packet is a 44-byte header and up to the device's receive size
of payload, and each side tells the other how much it may send (`bufAlloc`
and `fwdCnt`, credit updates and requests). A send returns once the guest
has room for all of it.
""".
-behaviour(gen_server).

-export([start_link/1]).
-export([connect/2, connect/3, listen/2, listen/3, unlisten/1, send/2, recv/2,
         shutdown/1, close/1, setopts/2, unrecv/2, controlling_process/2]).
-export([from_guest/2, device_ready/3]).
-export([snapshot_state/1, adopt/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-export_type([conn/0, listener/0]).

-doc "A connection to a guest program.".
-opaque conn() :: {uk_vsock, pid(), reference()}.
-doc "A port the host listens on.".
-opaque listener() :: {uk_vsock_listener, pid(), non_neg_integer()}.
-type opts() :: #{timeout => timeout(), active => boolean()}.

-define(HOST_CID, 2).
-define(HDR, 44).
-define(STREAM, 1).

-define(OP_REQUEST, 1).
-define(OP_RESPONSE, 2).
-define(OP_RST, 3).
-define(OP_SHUTDOWN, 4).
-define(OP_RW, 5).
-define(OP_CREDIT_UPDATE, 6).
-define(OP_CREDIT_REQUEST, 7).

%% SHUTDOWN flags: this side will receive nothing more, send nothing more.
-define(SHUT_RCV, 1).
-define(SHUT_SEND, 2).

-define(FIRST_PORT, 49152).
-define(LAST_PORT, 16#FFFFFFFE).
-define(BUF, 262144).
-define(CLOSE_TIMEOUT, 8000).
-define(CREDIT_RETRY, 500).
-define(CONNECT_TIMEOUT, 10000).
-define(M32, 16#FFFFFFFF).

-record(c, {ref, key, state, owner, mon, active = true,
            connect_from, connect_timer,
            rx = queue:new(), rx_bytes = 0, recv_from, recv_timer,
            read_done = false,
            rx_cnt = 0, fwd_cnt = 0, sent_fwd = 0,
            peer_buf = 0, peer_fwd = 0, tx_cnt = 0, tx = queue:new(),
            peer_shut_send = false, peer_shut_rcv = false,
            shut_sent = 0, shut_wanted = 0,
            credit_asked = false, credit_timer, close_timer}).

-record(st, {deliver, guest_cid = 3, max_payload = 16384,
             conns = #{}, ports = #{}, listeners = #{},
             next_port = ?FIRST_PORT}).

%%% ------------------------------------------------------------------ api ---

-doc """
Start the host's end. `Deliver` is called with each packet for the guest, in
order; the machine queues it on the device and raises the vsock interrupt.
""".
start_link(Deliver) -> gen_server:start_link(?MODULE, Deliver, []).

-doc #{equiv => connect(Vsock, Port, #{})}.
-spec connect(pid(), non_neg_integer()) -> {ok, conn()} | {error, term()}.
connect(Vsock, Port) -> connect(Vsock, Port, #{}).

-doc """
Connect to a guest program listening on vsock port `Port`. `Opts`:
`timeout`, in milliseconds, 10000 unless set; `active`, `true` (the
default) to get data as messages, `false` to read it with `recv/2`.
Answers `{error, econnrefused}` when nothing listens there.
""".
-spec connect(pid(), non_neg_integer(), opts()) -> {ok, conn()} | {error, term()}.
connect(Vsock, Port, Opts) when is_integer(Port), Port >= 0, Port =< ?LAST_PORT ->
    Timeout = maps:get(timeout, Opts, ?CONNECT_TIMEOUT),
    Active = maps:get(active, Opts, true),
    call(Vsock, {connect, Port, Timeout, Active}).

-doc #{equiv => listen(Vsock, Port, #{})}.
-spec listen(pid(), non_neg_integer()) -> {ok, listener()} | {error, eaddrinuse}.
listen(Vsock, Port) -> listen(Vsock, Port, #{}).

-doc """
Listen on vsock port `Port`, where guest programs connect to CID 2. The
caller gets `{vsock_connection, Listener, Conn}` for each, and owns `Conn`.
`Opts`: `active`, as `connect/3` takes it, for the accepted connections;
`false` when you hand them to another process before reading.
""".
-spec listen(pid(), non_neg_integer(), #{active => boolean()}) ->
          {ok, listener()} | {error, eaddrinuse}.
listen(Vsock, Port, Opts) when is_integer(Port), Port >= 0, Port =< ?LAST_PORT ->
    call(Vsock, {listen, Port, maps:get(active, Opts, true)}).

-doc "Stop listening; guest programs that connect now are refused.".
-spec unlisten(listener()) -> ok.
unlisten({uk_vsock_listener, Pid, Port}) -> call(Pid, {unlisten, Port}).

-doc """
Send `Data`. It returns once the guest has room for all of it, or
`{error, closed}` when the connection is closed or the guest has shut down
its receiving side.
""".
-spec send(conn(), iodata()) -> ok | {error, closed}.
send({uk_vsock, Pid, Ref}, Data) ->
    call(Pid, {send, Ref, iolist_to_binary(Data)}).

-doc """
For a connection with `active => false`: what has arrived, waiting up to
`Timeout` for something, or `{error, closed}` once the guest sends nothing
more and everything has been read.
""".
-spec recv(conn(), timeout()) -> {ok, binary()} | {error, closed | timeout | einval}.
recv({uk_vsock, Pid, Ref}, Timeout) -> call(Pid, {recv, Ref, Timeout}).

-doc "Send nothing more (a half-close); the guest reads end of file.".
-spec shutdown(conn()) -> ok | {error, closed}.
shutdown({uk_vsock, Pid, Ref}) -> call(Pid, {shutdown, Ref}).

-doc """
Close: what is still being sent is sent, what arrives is dropped, and the
connection ends when the guest has closed its side too.
""".
-spec close(conn() | listener()) -> ok | {error, closed}.
close({uk_vsock, Pid, Ref}) -> call(Pid, {close, Ref});
close({uk_vsock_listener, _, _} = L) -> unlisten(L).

-doc "`[{active, true | false}]`.".
-spec setopts(conn(), [{active, boolean()}]) -> ok | {error, closed}.
setopts({uk_vsock, Pid, Ref}, Opts) -> call(Pid, {setopts, Ref, Opts}).

-doc """
Put `Bytes` back in front of what is still to be read, as if they had just
arrived.
""".
-spec unrecv(conn(), iodata()) -> ok | {error, closed}.
unrecv({uk_vsock, Pid, Ref}, Bytes) -> call(Pid, {unrecv, Ref, iolist_to_binary(Bytes)}).

-doc "Give the connection, and its messages, to `NewOwner`. Only the owner can.".
-spec controlling_process(conn(), pid()) -> ok | {error, closed | not_owner}.
controlling_process({uk_vsock, Pid, Ref}, NewOwner) ->
    call(Pid, {controlling_process, Ref, NewOwner}).

%% From the machine.

-doc "A packet the guest sent: its header and payload.".
from_guest(Vsock, Packet) -> gen_server:cast(Vsock, {from_guest, Packet}).

-doc "The guest's driver is up: its CID and the largest packet it receives.".
device_ready(Vsock, Cid, RxMax) -> gen_server:cast(Vsock, {ready, Cid, RxMax}).

-doc """
What a host restored from a snapshot needs to go on with this connection:
its ports and the counters each side keeps of what it sent and read. Only
for a connection with nothing in flight, established, nothing queued
either way and no shutdown begun; `{error, busy}` otherwise.
""".
-spec snapshot_state(conn()) -> {ok, map()} | {error, busy | closed}.
snapshot_state({uk_vsock, Pid, Ref}) -> call(Pid, {snapshot_state, Ref}).

-doc """
Go on with a connection a snapshot saved (`snapshot_state/1`), owned by
`Owner` and active. The restored guest kept it, so nothing is sent: both
sides take up where they were.
""".
-spec adopt(pid(), map(), pid()) -> {ok, conn()} | {error, eaddrinuse | closed}.
adopt(Vsock, State, Owner) -> call(Vsock, {adopt, State, Owner}).

call(Pid, Msg) ->
    try gen_server:call(Pid, Msg, infinity)
    catch exit:{Why, _} when Why =:= noproc; Why =:= normal; Why =:= shutdown;
                             Why =:= killed ->
        {error, closed}
    end.

%%% ------------------------------------------------------------- callbacks ---

init(Deliver) -> {ok, #st{deliver = Deliver}}.

handle_call({connect, Port, Timeout, Active}, {Owner, _} = From, St0) ->
    {Local, St1} = free_port(Port, St0),
    Ref = make_ref(),
    C0 = #c{ref = Ref, key = {Local, Port}, state = connecting, owner = Owner,
            mon = monitor(process, Owner), active = Active,
            connect_from = From,
            connect_timer = erlang:start_timer(Timeout, self(), {connect, Ref})},
    C = out(C0, ?OP_REQUEST, 0, <<>>, St1),
    {noreply, put_conn(C, St1)};
handle_call({listen, Port, Active}, {Owner, _}, #st{listeners = Ls} = St) ->
    case maps:is_key(Port, Ls) of
        true -> {reply, {error, eaddrinuse}, St};
        false ->
            L = {Owner, monitor(process, Owner), Active},
            {reply, {ok, {uk_vsock_listener, self(), Port}},
             St#st{listeners = Ls#{Port => L}}}
    end;
handle_call({unlisten, Port}, _From, #st{listeners = Ls} = St) ->
    case maps:take(Port, Ls) of
        {{_, Mon, _}, Ls1} -> demonitor(Mon, [flush]), {reply, ok, St#st{listeners = Ls1}};
        error -> {reply, ok, St}
    end;
handle_call({Op, Ref, _} = Req, From, St) when Op =:= send; Op =:= recv;
                                               Op =:= setopts; Op =:= unrecv;
                                               Op =:= controlling_process ->
    with_conn(Ref, St, fun(C) -> conn_call(Req, From, C, St) end);
handle_call({snapshot_state, Ref}, _From, St) ->
    with_conn(Ref, St, fun(C) -> {reply, quiet_state(C), St} end);
handle_call({adopt, #{local_port := L, peer_port := R} = S, Owner}, _From,
            #st{ports = Ps} = St) ->
    case maps:is_key({L, R}, Ps) of
        true ->
            {reply, {error, eaddrinuse}, St};
        false ->
            C = #c{ref = make_ref(), key = {L, R}, state = established, owner = Owner,
                   mon = monitor(process, Owner), active = true,
                   rx_cnt = maps:get(rx_cnt, S), fwd_cnt = maps:get(fwd_cnt, S),
                   sent_fwd = maps:get(sent_fwd, S), peer_buf = maps:get(peer_buf, S),
                   peer_fwd = maps:get(peer_fwd, S), tx_cnt = maps:get(tx_cnt, S)},
            {reply, {ok, handle(C)}, put_conn(C, St)}
    end;
handle_call({Op, Ref}, _From, St) when Op =:= shutdown; Op =:= close ->
    with_conn(Ref, St, fun(C) ->
        C1 = case Op of
                 shutdown -> shutdown_conn(C, St);
                 close -> close_conn(C, St)
             end,
        {reply, ok, put_conn(C1, St)}
    end).

handle_cast({from_guest, Pkt}, St) ->
    {noreply, from_guest_pkt(Pkt, St)};
handle_cast({ready, Cid, RxMax}, St) ->
    Max = case RxMax > ?HDR of
              true -> min(RxMax - ?HDR, 65536);
              false -> St#st.max_payload
          end,
    {noreply, St#st{guest_cid = Cid, max_payload = Max}}.

handle_info({timeout, T, {connect, Ref}}, St) ->
    case maps:find(Ref, St#st.conns) of
        {ok, #c{state = connecting, connect_timer = T, connect_from = From} = C} ->
            gen_server:reply(From, {error, etimedout}),
            {noreply, put_conn(reset(C#c{connect_from = undefined,
                                         connect_timer = undefined}, St), St)};
        _ -> {noreply, St}
    end;
handle_info({timeout, T, {recv, Ref}}, St) ->
    case maps:find(Ref, St#st.conns) of
        {ok, #c{recv_timer = T, recv_from = From} = C} ->
            gen_server:reply(From, {error, timeout}),
            {noreply, put_conn(C#c{recv_from = undefined, recv_timer = undefined}, St)};
        _ -> {noreply, St}
    end;
handle_info({timeout, T, {credit, Ref}}, St) ->
    case maps:find(Ref, St#st.conns) of
        {ok, #c{credit_timer = T} = C} ->
            C1 = flush(C#c{credit_asked = false, credit_timer = undefined}, St),
            {noreply, put_conn(C1, St)};
        _ -> {noreply, St}
    end;
handle_info({timeout, T, {close, Ref}}, St) ->
    case maps:find(Ref, St#st.conns) of
        {ok, #c{state = closing, close_timer = T} = C} ->
            {noreply, put_conn(reset(C, St), St)};
        _ -> {noreply, St}
    end;
handle_info({'DOWN', Mon, process, _, _}, St) ->
    {noreply, owner_down(Mon, St)};
handle_info(_, St) ->
    {noreply, St}.

%%% ------------------------------------------------------- guest packets ---

from_guest_pkt(<<_:64, Dst:64/little, SrcPort:32/little, DstPort:32/little,
                 Len:32/little, Type:16/little, Op:16/little, Flags:32/little,
                 BufAlloc:32/little, FwdCnt:32/little, Payload/binary>> = Pkt,
               St) when Dst =:= ?HOST_CID, Len =:= byte_size(Pkt) - ?HDR ->
    H = #{src_port => SrcPort, dst_port => DstPort, type => Type, op => Op,
          flags => Flags, buf_alloc => BufAlloc, fwd_cnt => FwdCnt},
    case Type of
        ?STREAM -> stream_pkt(H, Payload, St);
        _ -> refuse(H, St)
    end;
from_guest_pkt(_Malformed, St) ->
    St.

stream_pkt(#{src_port := Src, dst_port := Dst, op := Op} = H, Payload, St) ->
    case maps:find({Dst, Src}, St#st.ports) of
        {ok, Ref} ->
            C = maps:get(Ref, St#st.conns),
            C1 = case Op of
                     ?OP_REQUEST -> reset(C, St);
                     _ -> receive_pkt(H, Payload, C, St)
                 end,
            put_conn(C1, St);
        error when Op =/= ?OP_REQUEST ->
            refuse(H, St);
        error ->
            accept(H, St)
    end.

accept(#{src_port := Src, dst_port := Dst} = H, #st{listeners = Ls} = St) ->
    case maps:find(Dst, Ls) of
        {ok, {Owner, _, Active}} ->
            Ref = make_ref(),
            C0 = #c{ref = Ref, key = {Dst, Src}, state = established, owner = Owner,
                    mon = monitor(process, Owner), active = Active,
                    peer_buf = maps:get(buf_alloc, H), peer_fwd = maps:get(fwd_cnt, H)},
            C = out(C0, ?OP_RESPONSE, 0, <<>>, St),
            Owner ! {vsock_connection, {uk_vsock_listener, self(), Dst}, handle(C)},
            put_conn(C, St);
        error ->
            refuse(H, St)
    end.

%% A RST for a packet that belongs to no connection, as the SDK sends.
refuse(#{op := ?OP_RST}, St) ->
    St;
refuse(#{src_port := Src, dst_port := Dst, type := Type}, St) ->
    deliver(header(St#st.guest_cid, Dst, Src, 0, Type, ?OP_RST, 0, 0, 0), St),
    St.

receive_pkt(#{op := Op, flags := Flags, buf_alloc := BA, fwd_cnt := FC}, Payload,
            C0, St) ->
    Before = credit(C0),
    C1 = C0#c{peer_buf = BA, peer_fwd = FC},
    case Op of
        ?OP_RESPONSE when C1#c.state =:= connecting ->
            #c{connect_from = From, connect_timer = T} = C1,
            _ = erlang:cancel_timer(T),
            gen_server:reply(From, {ok, handle(C1)}),
            after_pkt(Before, C1#c{state = established, connect_from = undefined,
                                   connect_timer = undefined}, St);
        ?OP_RESPONSE ->
            reset(C1, St);
        ?OP_RW ->
            after_pkt(Before, data(Payload, C1, St), St);
        ?OP_SHUTDOWN ->
            C2 = case Flags band ?SHUT_SEND of
                     0 -> C1;
                     _ -> pump(C1#c{peer_shut_send = true}, St)
                 end,
            C3 = case Flags band ?SHUT_RCV of
                     0 -> C2;
                     _ -> fail_writes(C2#c{peer_shut_rcv = true})
                 end,
            case C3 of
                #c{peer_shut_send = true, peer_shut_rcv = true} ->
                    C4 = out(C3, ?OP_RST, 0, <<>>, St),
                    finish(C4, St);
                _ ->
                    after_pkt(Before, C3, St)
            end;
        ?OP_RST when C1#c.state =:= connecting ->
            #c{connect_from = From, connect_timer = T} = C1,
            _ = erlang:cancel_timer(T),
            gen_server:reply(From, {error, econnrefused}),
            finish(C1#c{connect_from = undefined, read_done = true}, St);
        ?OP_RST ->
            finish(C1, St);
        ?OP_CREDIT_REQUEST ->
            after_pkt(Before, out(C1, ?OP_CREDIT_UPDATE, 0, <<>>, St), St);
        ?OP_CREDIT_UPDATE ->
            after_pkt(Before, C1, St);
        _ ->
            reset(C1, St)
    end.

after_pkt(Before, #c{state = State} = C, St) when State =/= closed ->
    C1 = case credit(C) > Before of
             true -> stall_done(C);
             false -> C
         end,
    flush(C1, St);
after_pkt(_, C, _) ->
    C.

data(_, #c{state = State} = C, _St) when State =/= established, State =/= closing ->
    C;
data(<<>>, C, _St) ->
    C;
data(Bytes, #c{rx_bytes = B} = C, St) when B + byte_size(Bytes) > ?BUF ->
    %% More than the credit this host gave.
    reset(C, St);
data(Bytes, #c{read_done = true, rx_cnt = R} = C, St) ->
    N = byte_size(Bytes),
    consume(N, C#c{rx_cnt = (R + N) band ?M32}, St);
data(Bytes, #c{rx = Rx, rx_bytes = B, rx_cnt = R} = C, St) ->
    N = byte_size(Bytes),
    pump(C#c{rx = queue:in(Bytes, Rx), rx_bytes = B + N,
             rx_cnt = (R + N) band ?M32}, St).

%%% ------------------------------------------------------------- reading ---

%% Hand what has arrived to the owner, as messages or to a waiting recv, and
%% end of file once nothing more will come.
pump(#c{read_done = true} = C, _St) ->
    C;
pump(#c{active = true, owner = Owner} = C, St) ->
    {Bytes, C1} = take_rx(C),
    C2 = case Bytes of
             <<>> -> C1;
             _ -> Owner ! {vsock, handle(C1), Bytes}, consume(byte_size(Bytes), C1, St)
         end,
    eof(C2, St);
pump(#c{recv_from = undefined} = C, _St) ->
    C;
pump(#c{recv_from = From, recv_timer = T} = C, St) ->
    case take_rx(C) of
        {<<>>, C1} when C1#c.peer_shut_send; C1#c.state =:= closed ->
            _ = cancel(T),
            gen_server:reply(From, {error, closed}),
            done_reading(C1#c{recv_from = undefined, recv_timer = undefined}, St);
        {<<>>, C1} ->
            C1;
        {Bytes, C1} ->
            _ = cancel(T),
            gen_server:reply(From, {ok, Bytes}),
            consume(byte_size(Bytes), C1#c{recv_from = undefined,
                                           recv_timer = undefined}, St)
    end.

eof(#c{peer_shut_send = Shut, state = State, owner = Owner} = C, St)
  when Shut; State =:= closed ->
    Owner ! {vsock_closed, handle(C)},
    done_reading(C, St);
eof(C, _St) ->
    C.

done_reading(C, St) -> maybe_finish(C#c{read_done = true}, St).

take_rx(#c{rx = Rx} = C) ->
    Bytes = iolist_to_binary(queue:to_list(Rx)),
    {Bytes, C#c{rx = queue:new(), rx_bytes = 0}}.

%% Credit back to the guest for what was read: an update once it has used
%% half of what it was last told it may send.
consume(N, #c{fwd_cnt = F} = C0, St) ->
    C = C0#c{fwd_cnt = (F + N) band ?M32},
    case C of
        #c{state = established, peer_buf = PB, rx_cnt = R, sent_fwd = SF, fwd_cnt = F1} ->
            Buf = min(?BUF, case PB of 0 -> ?BUF; _ -> PB end),
            Used = (R - SF) band ?M32,
            case Buf - Used < Buf div 2 andalso F1 =/= SF of
                true -> out(C, ?OP_CREDIT_UPDATE, 0, <<>>, St);
                false -> C
            end;
        _ ->
            C
    end.

%%% ------------------------------------------------------------- writing ---

conn_call({send, _, _}, _From, #c{state = State} = C, St)
  when State =/= established; C#c.peer_shut_rcv;
       (C#c.shut_wanted bor C#c.shut_sent) band ?SHUT_SEND =/= 0 ->
    {reply, {error, closed}, put_conn(C, St)};
conn_call({send, _, <<>>}, _From, C, St) ->
    {reply, ok, put_conn(C, St)};
conn_call({send, _, Bin}, From, #c{tx = Tx} = C, St) ->
    C1 = flush(C#c{tx = queue:in({Bin, From}, Tx)}, St),
    {noreply, put_conn(C1, St)};
conn_call({recv, _, _}, _From, #c{active = true} = C, St) ->
    {reply, {error, einval}, put_conn(C, St)};
conn_call({recv, _, _}, _From, #c{recv_from = F} = C, St) when F =/= undefined ->
    {reply, {error, ealready}, put_conn(C, St)};
conn_call({recv, Ref, Timeout}, From, C, St) ->
    T = case Timeout of
            infinity -> undefined;
            _ -> erlang:start_timer(Timeout, self(), {recv, Ref})
        end,
    C1 = pump(C#c{recv_from = From, recv_timer = T}, St),
    {noreply, put_conn(C1, St)};
conn_call({setopts, _, Opts}, _From, C, St) ->
    Active = proplists:get_value(active, Opts, C#c.active),
    C1 = pump(C#c{active = Active}, St),
    {reply, ok, put_conn(C1, St)};
conn_call({unrecv, _, <<>>}, _From, C, St) ->
    {reply, ok, put_conn(C, St)};
conn_call({unrecv, _, Bin}, _From, #c{rx = Rx, rx_bytes = B} = C, St) ->
    C1 = pump(C#c{rx = queue:in_r(Bin, Rx), rx_bytes = B + byte_size(Bin)}, St),
    {reply, ok, put_conn(C1, St)};
conn_call({controlling_process, _, New}, {Caller, _}, #c{owner = Caller, mon = M} = C, St) ->
    demonitor(M, [flush]),
    {reply, ok, put_conn(C#c{owner = New, mon = monitor(process, New)}, St)};
conn_call({controlling_process, _, _}, _From, C, St) ->
    {reply, {error, not_owner}, put_conn(C, St)}.

credit(#c{peer_buf = PB, tx_cnt = T, peer_fwd = PF}) ->
    PB - ((T - PF) band ?M32).

stall_done(#c{credit_timer = T} = C) ->
    _ = cancel(T),
    C#c{credit_asked = false, credit_timer = undefined}.

%% Send what is queued, as far as the guest's credit goes, and ask for more
%% when it runs out.
flush(#c{state = established, tx = Tx} = C, St) ->
    case queue:out(Tx) of
        {empty, _} when C#c.shut_wanted band bnot C#c.shut_sent =/= 0 ->
            shut_now(C#c.shut_wanted, C, St);
        {empty, _} -> C;
        {{value, {Bin, From}}, Tx1} ->
            case credit(C) of
                Credit when Credit =< 0, C#c.credit_asked -> C;
                Credit when Credit =< 0 ->
                    C1 = out(C, ?OP_CREDIT_REQUEST, 0, <<>>, St),
                    T = erlang:start_timer(?CREDIT_RETRY, self(), {credit, C#c.ref}),
                    C1#c{credit_asked = true, credit_timer = T};
                Credit ->
                    N = min(min(Credit, St#st.max_payload), byte_size(Bin)),
                    <<Chunk:N/binary, Rest/binary>> = Bin,
                    C1 = out(C, ?OP_RW, 0, Chunk, St),
                    C2 = C1#c{tx_cnt = (C1#c.tx_cnt + N) band ?M32},
                    case Rest of
                        <<>> ->
                            gen_server:reply(From, ok),
                            flush(C2#c{tx = Tx1}, St);
                        _ ->
                            flush(C2#c{tx = queue:in_r({Rest, From}, Tx1)}, St)
                    end
            end
    end;
flush(C, _St) ->
    C.

fail_writes(#c{tx = Tx} = C) ->
    _ = [gen_server:reply(From, {error, closed}) || {_, From} <- queue:to_list(Tx)],
    C#c{tx = queue:new()}.

%%% ------------------------------------------------------------- closing ---

shutdown_conn(#c{state = connecting} = C, St) -> reset(C, St);
shutdown_conn(C, St) -> want_shut(?SHUT_SEND, C, St).

%% Shut down once what is queued has been sent.
want_shut(Flags, #c{shut_wanted = W} = C, St) ->
    flush(C#c{shut_wanted = W bor Flags}, St).

shut_now(Flags, #c{shut_sent = S} = C, St) ->
    case Flags band bnot S of
        0 -> C;
        _ ->
            C1 = C#c{shut_sent = S bor Flags},
            maybe_finish(out(C1, ?OP_SHUTDOWN, C1#c.shut_sent, <<>>, St), St)
    end.

%% Both directions done: wait for the guest's RST, and reset if it does not
%% come.
maybe_finish(#c{state = established, read_done = true, shut_sent = S,
                peer_shut_rcv = PR} = C, St)
  when S band ?SHUT_SEND =/= 0; PR ->
    C1 = case S of
             3 -> C;
             _ -> out(C#c{shut_sent = 3}, ?OP_SHUTDOWN, 3, <<>>, St)
         end,
    T = erlang:start_timer(?CLOSE_TIMEOUT, self(), {close, C#c.ref}),
    C1#c{state = closing, close_timer = T};
maybe_finish(C, _St) ->
    C.

close_conn(C0, St) ->
    C = drop_reading(C0, St),
    case C#c.state of
        closed -> C;
        connecting -> reset(C, St);
        _ -> want_shut(?SHUT_RCV bor ?SHUT_SEND, C, St)
    end.

%% Nobody reads any more: a waiting recv is told, and what is buffered is
%% dropped and credited back.
drop_reading(#c{read_done = true} = C, _St) ->
    C;
drop_reading(#c{rx_bytes = B, recv_from = From, recv_timer = T} = C, St) ->
    _ = cancel(T),
    _ = [gen_server:reply(From, {error, closed}) || From =/= undefined],
    consume(B, C#c{read_done = true, rx = queue:new(), rx_bytes = 0,
                   recv_from = undefined, recv_timer = undefined}, St).

reset(#c{state = closed} = C, _St) ->
    C;
reset(C0, St) ->
    C = out(C0, ?OP_RST, 0, <<>>, St),
    case C of
        #c{state = connecting, connect_from = From, connect_timer = T} ->
            %% The caller never got the connection: it gets the error, and
            %% no messages.
            _ = cancel(T),
            _ = [gen_server:reply(From, {error, econnaborted}) || From =/= undefined],
            finish(C#c{connect_from = undefined, connect_timer = undefined,
                       read_done = true}, St);
        _ ->
            finish(C#c{rx = queue:new(), rx_bytes = 0}, St)
    end.

%% The connection is over: nothing is sent or accepted for it any more. Its
%% record stays until the owner has read what arrived before the end.
finish(#c{close_timer = CT, credit_timer = KT} = C0, St) ->
    _ = cancel(CT),
    _ = cancel(KT),
    C1 = fail_writes(C0#c{state = closed, close_timer = undefined,
                          credit_timer = undefined, credit_asked = false}),
    pump(C1, St).

owner_down(Mon, #st{conns = Cs, listeners = Ls} = St) ->
    case [C || #c{mon = M} = C <- maps:values(Cs), M =:= Mon] of
        [C] ->
            put_conn(close_conn(C#c{mon = undefined}, St), St);
        [] ->
            St#st{listeners = maps:filter(fun(_, {_, M, _}) -> M =/= Mon end, Ls)}
    end.

%%% ------------------------------------------------------------- helpers ---

quiet_state(#c{state = established, rx_bytes = 0, recv_from = undefined,
               shut_wanted = 0, shut_sent = 0, peer_shut_send = false,
               peer_shut_rcv = false, credit_asked = false, tx = Tx,
               key = {Local, Remote}} = C) ->
    case queue:is_empty(Tx) of
        true ->
            {ok, #{local_port => Local, peer_port => Remote,
                   rx_cnt => C#c.rx_cnt, fwd_cnt => C#c.fwd_cnt, sent_fwd => C#c.sent_fwd,
                   peer_buf => C#c.peer_buf, peer_fwd => C#c.peer_fwd,
                   tx_cnt => C#c.tx_cnt}};
        false ->
            {error, busy}
    end;
quiet_state(_) ->
    {error, busy}.

with_conn(Ref, #st{conns = Cs} = St, Fun) ->
    case maps:find(Ref, Cs) of
        {ok, C} -> Fun(C);
        error -> {reply, {error, closed}, St}
    end.

%% Store the connection, or forget it once it is closed and read to the end.
put_conn(#c{state = closed, read_done = true, ref = Ref, key = K, mon = M},
         #st{conns = Cs, ports = Ps} = St) ->
    _ = M =/= undefined andalso demonitor(M, [flush]),
    St#st{conns = maps:remove(Ref, Cs), ports = forget_port(K, Ref, Ps)};
put_conn(#c{state = closed, ref = Ref, key = K} = C, #st{conns = Cs, ports = Ps} = St) ->
    St#st{conns = Cs#{Ref => C}, ports = forget_port(K, Ref, Ps)};
put_conn(#c{ref = Ref, key = K} = C, #st{conns = Cs, ports = Ps} = St) ->
    St#st{conns = Cs#{Ref => C}, ports = Ps#{K => Ref}}.

forget_port(K, Ref, Ps) ->
    case maps:find(K, Ps) of
        {ok, Ref} -> maps:remove(K, Ps);
        _ -> Ps
    end.

free_port(Remote, #st{next_port = P, ports = Ps, listeners = Ls} = St) ->
    case maps:is_key({P, Remote}, Ps) orelse maps:is_key(P, Ls) of
        true -> free_port(Remote, St#st{next_port = next(P)});
        false -> {P, St#st{next_port = next(P)}}
    end.

next(?LAST_PORT) -> ?FIRST_PORT;
next(P) -> P + 1.

handle(#c{ref = Ref}) -> {uk_vsock, self(), Ref}.

%% A packet of this connection: it also tells the guest how much more it may
%% send, which is what `sent_fwd' remembers.
out(#c{key = {Local, Remote}, fwd_cnt = F} = C, Op, Flags, Payload, St) ->
    deliver([header(St#st.guest_cid, Local, Remote, byte_size(Payload), ?STREAM,
                    Op, Flags, ?BUF, F), Payload], St),
    C#c{sent_fwd = F}.

header(GuestCid, Local, Remote, Len, Type, Op, Flags, BufAlloc, FwdCnt) ->
    <<?HOST_CID:64/little, GuestCid:64/little, Local:32/little, Remote:32/little,
      Len:32/little, Type:16/little, Op:16/little, Flags:32/little,
      BufAlloc:32/little, FwdCnt:32/little>>.

deliver(Pkt, #st{deliver = D}) -> D(iolist_to_binary(Pkt)).

cancel(undefined) -> ok;
cancel(T) -> erlang:cancel_timer(T), ok.
