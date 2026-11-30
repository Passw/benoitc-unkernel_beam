-module(uk_net_tcp).
-moduledoc """
One TCP connection of the guest, carried over a host socket.

The guest runs Linux's own TCP. This process is the other end of its
connection, as the SDK's stack is: the guest's SYN becomes a host connect,
and the SYN-ACK goes out only once that connect succeeds, so a refused or
unreachable host shows in the guest as a refused connect. From then on the
bytes the guest sends are written to the socket and the bytes the socket
reads are sent to the guest as segments, each way with its own end of
file, so either side may half-close.

The link to the guest loses nothing but the frames the guest drops when it
has no memory for them, so the host keeps no estimate of round trips: one
timer resends from the first byte the guest has not acknowledged.

Backpressure both ways: the window the host advertises is what the socket
has not yet taken of 256 KiB, and the socket stops being read when 512 KiB
wait for the guest, until fewer than 256 KiB do.
""".
-behaviour(gen_server).

-export([start_link/1]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2]).

-define(FIN, 1).
-define(SYN, 2).
-define(RST, 4).
-define(PSH, 8).
-define(ACK, 16).

-define(RCV_BUF, (256 * 1024)).
-define(SEND_HIGH, (512 * 1024)).
-define(SEND_LOW, (256 * 1024)).
-define(WINDOW_UPDATE, (128 * 1024)).
-define(MSS, 1460).
-define(CONNECT_TIMEOUT, 20000).
%% The SDK starts at 1 s; a guest on the interpreter can take longer than
%% that to take a window in, and each early expiry resends all of it.
-define(RTO, 2000).
-define(RTO_MAX, 16000).
-define(MAX_RETRIES, 8).

-record(c, {deliver, mac, gw_mac, ips, ports, host,
            sock, writer,
            state = connecting,
            irs, rcv_nxt, iss, snd_una, snd_nxt,
            mss = 536, snd_wscale = 0, rcv_wscale = 0, snd_wl,
            sendq = [], sendq_size = 0,
            remote_eof = false, fin_sent = false, guest_fin = false, paused = false,
            rto = ?RTO, retries = 0, timer,
            last_wnd = 0, unwritten = 0}).

-doc """
A connection for the guest's SYN `Seg`. `Opts`: `deliver`, the fun that
hands a frame to the guest; `mac`, the atomics holding the guest's MAC;
`gw_mac`; `ips`, `{Remote, Guest}` as the guest sees them; `ports`,
`{Remote, Guest}`; `host`, the address to connect to, or `none` to refuse.
""".
start_link(Opts) -> gen_server:start_link(?MODULE, Opts, []).

%%% ----------------------------------------------------------- callbacks ---

init(#{syn := #{seq := Irs, wnd := Wnd} = Syn} = O) ->
    Iss = rand:uniform(16#FFFFFFFF),
    C = #c{deliver = maps:get(deliver, O), mac = maps:get(mac, O),
           gw_mac = maps:get(gw_mac, O), ips = maps:get(ips, O),
           ports = maps:get(ports, O), host = maps:get(host, O),
           irs = Irs, rcv_nxt = seq(Irs + 1), iss = Iss, snd_una = Iss, snd_nxt = Iss,
           mss = maps:get(mss, Syn, 536), snd_wscale = maps:get(wscale, Syn, 0),
           rcv_wscale = case maps:is_key(wscale, Syn) of true -> 4; false -> 0 end,
           snd_wl = seq(Iss + 1 + Wnd)},
    {ok, C, {continue, connect}}.

%% The guest's connect waits for the host's.
handle_continue(connect, #c{host = none} = C) ->
    refuse(C);
handle_continue(connect, #c{host = Host, ports = {Port, _}} = C) ->
    Opts = [binary, {active, false}, {nodelay, true}, {exit_on_close, false}, {packet, raw}],
    case gen_tcp:connect(Host, Port, Opts, ?CONNECT_TIMEOUT) of
        {ok, Sock} ->
            ok = inet:setopts(Sock, [{active, once}]),
            Self = self(),
            Writer = spawn_link(fun() -> writer(Sock, Self) end),
            C1 = C#c{sock = Sock, writer = Writer, state = syn_rcvd,
                     snd_nxt = seq(C#c.iss + 1)},
            {noreply, arm(syn_ack(C1))};
        {error, _} ->
            refuse(C)
    end.

handle_call(_Msg, _From, C) ->
    {reply, ok, C}.

handle_cast({segment, Seg}, C) ->
    input(Seg, C);
handle_cast(close, C) ->
    {stop, normal, C}.

handle_info({tcp, S, Data}, #c{sock = S} = C) ->
    Size = C#c.sendq_size + byte_size(Data),
    C1 = C#c{sendq = C#c.sendq ++ [Data], sendq_size = Size},
    C2 = case Size >= ?SEND_HIGH of
             true -> C1#c{paused = true};
             false -> ok = inet:setopts(S, [{active, once}]), C1
         end,
    {noreply, flush(C2)};
handle_info({tcp_closed, S}, #c{sock = S} = C) ->
    done_or_go_on(flush(C#c{remote_eof = true}));
handle_info({tcp_error, S, _}, #c{sock = S} = C) ->
    reset(C);
handle_info({written, N}, #c{unwritten = U} = C) ->
    C1 = C#c{unwritten = U - N},
    case C1#c.state =:= established andalso C1#c.last_wnd < ?WINDOW_UPDATE of
        true -> done_or_go_on(send(C1, C1#c.snd_nxt, ?ACK, <<>>));
        false -> done_or_go_on(C1)
    end;
handle_info({write_error, _}, C) ->
    reset(C);
handle_info({timeout, T, rto}, #c{timer = T} = C) ->
    expire(C#c{timer = undefined});
handle_info(_Msg, C) ->
    {noreply, C}.

terminate(_Why, #c{sock = Sock, writer = W}) ->
    _ = is_pid(W) andalso unlink(W) andalso exit(W, kill),
    _ = Sock =/= undefined andalso gen_tcp:close(Sock),
    ok.

%%% ----------------------------------------------------- from the guest ---

input(#{flags := F}, C) when F band ?RST =/= 0 ->
    {stop, normal, C};
input(#{flags := F, seq := Seq}, #c{state = syn_rcvd, irs = Seq} = C)
  when F band ?SYN =/= 0, F band ?ACK =:= 0 ->
    {noreply, arm(syn_ack(C))};
input(#{flags := F}, C) when F band ?SYN =/= 0; F band ?ACK =:= 0 ->
    {noreply, C};
input(_Seg, #c{state = connecting} = C) ->
    {noreply, C};
input(#{ack := Ack, wnd := Wnd, seq := Seq, flags := F, data := Data}, C0) ->
    C1 = acked(Ack, C0),
    case C1#c.state of
        syn_rcvd ->
            {noreply, C1};
        established ->
            C2 = case uk_net_pkt:seq_le(C1#c.snd_una, Ack) of
                     true -> C1#c{snd_wl = seq(Ack + (Wnd bsl C1#c.snd_wscale))};
                     false -> C1
                 end,
            SegLen = byte_size(Data) + (F band ?FIN),
            {C3, Answer} = case SegLen of
                               0 -> {C2, false};
                               _ -> {receive_data(Seq, Data, F band ?FIN =/= 0, C2), true}
                           end,
            Before = C3#c.snd_nxt,
            C4 = flush(C3),
            C5 = case Answer andalso C4#c.snd_nxt =:= Before of
                     true -> send(C4, C4#c.snd_nxt, ?ACK, <<>>);
                     false -> C4
                 end,
            done_or_go_on(C5)
    end.

%% What the guest acknowledges leaves the queue. The SYN and the FIN each
%% take a sequence number but no byte.
acked(Ack, #c{snd_una = Una, snd_nxt = Nxt} = C) ->
    case uk_net_pkt:seq_lt(Una, Ack) andalso uk_net_pkt:seq_le(Ack, Nxt) of
        false ->
            C;
        true ->
            N0 = uk_net_pkt:seq_sub(Ack, Una),
            {N1, State} = case C#c.state of
                              syn_rcvd -> {N0 - 1, established};
                              S -> {N0, S}
                          end,
            N = case C#c.fin_sent andalso Ack =:= Nxt of
                    true -> N1 - 1;
                    false -> N1
                end,
            C1 = C#c{state = State, snd_una = Ack, retries = 0, rto = ?RTO,
                     sendq = drop(C#c.sendq, N), sendq_size = C#c.sendq_size - N},
            case Ack =:= Nxt of
                true -> disarm(C1);
                false -> arm(disarm(C1))
            end
    end.

%% In order only: an old segment is acknowledged again, a segment past a
%% gap is answered with the same acknowledgement and dropped.
receive_data(Seq, Data, Fin, #c{rcv_nxt = Nxt} = C) ->
    Old = uk_net_pkt:seq_sub(Nxt, Seq),
    Len = byte_size(Data) + case Fin of true -> 1; false -> 0 end,
    if
        Old >= Len; Old < 0 ->
            C;
        true ->
            New = binary:part(Data, min(Old, byte_size(Data)), byte_size(Data) - min(Old, byte_size(Data))),
            C1 = case New =:= <<>> orelse C#c.guest_fin of
                     true -> C;
                     false ->
                         C#c.writer ! {write, New},
                         C#c{unwritten = C#c.unwritten + byte_size(New)}
                 end,
            C2 = C1#c{rcv_nxt = seq(Nxt + byte_size(New))},
            case Fin andalso not C#c.guest_fin of
                true ->
                    C2#c.writer ! shutdown,
                    C2#c{guest_fin = true, rcv_nxt = seq(C2#c.rcv_nxt + 1)};
                false ->
                    C2
            end
    end.

%% Both ends have ended, the guest has everything, and the socket has taken
%% everything the guest sent.
done_or_go_on(#c{guest_fin = true, fin_sent = true, snd_una = A, snd_nxt = A,
                 unwritten = 0} = C) ->
    {stop, normal, C};
done_or_go_on(C) ->
    {noreply, C}.

%%% ------------------------------------------------------- to the guest ---

%% Send what the guest's window has room for, a segment at most each, then
%% the FIN once the host's side has ended and everything before it is out.
flush(#c{state = established} = C) ->
    C1 = flush_data(C),
    C2 = case C1#c.remote_eof andalso not C1#c.fin_sent andalso unsent(C1) =:= 0 of
             true ->
                 C3 = send(C1, C1#c.snd_nxt, ?FIN bor ?ACK, <<>>),
                 C3#c{snd_nxt = seq(C3#c.snd_nxt + 1), fin_sent = true};
             false ->
                 C1
         end,
    C4 = case C2#c.snd_nxt =/= C2#c.snd_una orelse unsent(C2) > 0 of
             true -> arm(C2);
             false -> C2
         end,
    case C4#c.paused andalso C4#c.sendq_size < ?SEND_LOW of
        true ->
            ok = inet:setopts(C4#c.sock, [{active, once}]),
            C4#c{paused = false};
        false ->
            C4
    end;
flush(C) ->
    C.

flush_data(C) ->
    Unsent = unsent(C),
    Room = uk_net_pkt:seq_sub(C#c.snd_wl, C#c.snd_nxt),
    case Unsent > 0 andalso Room > 0 of
        true ->
            N = lists:min([Unsent, Room, C#c.mss]),
            Data = slice(C#c.sendq, in_flight(C), N),
            C1 = send(C, C#c.snd_nxt, ?ACK bor ?PSH, Data),
            flush_data(C1#c{snd_nxt = seq(C1#c.snd_nxt + N)});
        false ->
            C
    end.

%% Bytes sent and not acknowledged. A FIN sent takes the last sequence
%% number of those, until it is acknowledged with them.
in_flight(#c{snd_nxt = Nxt, snd_una = Una, fin_sent = Fin}) ->
    case uk_net_pkt:seq_sub(Nxt, Una) of
        0 -> 0;
        N when Fin -> N - 1;
        N -> N
    end.

unsent(C) -> C#c.sendq_size - in_flight(C).

syn_ack(#c{rcv_wscale = Ws} = C) ->
    Opts = case Ws of
               0 -> <<2, 4, ?MSS:16>>;
               _ -> <<2, 4, ?MSS:16, 1, 3, 3, Ws>>
           end,
    frame(C, C#c.iss, ?SYN bor ?ACK, min(?RCV_BUF, 65535), Opts, <<>>),
    C.

send(C, Seq, Flags, Data) ->
    Wnd = rcv_wnd(C),
    frame(C, Seq, Flags, Wnd, <<>>, Data),
    C#c{last_wnd = Wnd bsl C#c.rcv_wscale}.

rcv_wnd(#c{unwritten = U, rcv_wscale = Ws}) ->
    min(max(0, ?RCV_BUF - U) bsr Ws, 65535).

%% Every segment of a connection acknowledges what the guest sent.
frame(#c{deliver = Deliver, mac = Mac, gw_mac = Gw, ips = {Remote, Guest},
         ports = Ports, rcv_nxt = RcvNxt}, Seq, Flags, Wnd, Opts, Data) ->
    Deliver(uk_net_pkt:ipv4(uk_net:guest_mac(Mac), Gw, 6, {Remote, Guest},
                            uk_net_pkt:tcp({Remote, Guest}, Ports, Seq, RcvNxt, Flags, Wnd,
                                           Opts, Data))).

refuse(C) ->
    frame(C, 0, ?RST bor ?ACK, 0, <<>>, <<>>),
    {stop, normal, C}.

reset(C) ->
    frame(C, C#c.snd_nxt, ?RST bor ?ACK, 0, <<>>, <<>>),
    {stop, normal, C}.

%%% -------------------------------------------------------------- timer ---

arm(#c{timer = undefined, rto = Rto} = C) -> C#c{timer = erlang:start_timer(Rto, self(), rto)};
arm(C) -> C.

disarm(#c{timer = undefined} = C) -> C;
disarm(#c{timer = T} = C) -> _ = erlang:cancel_timer(T), C#c{timer = undefined}.

%% Resend from the first byte the guest has not acknowledged, or the
%% SYN-ACK, or probe a closed window; give up after 8 tries.
expire(#c{retries = R} = C) when R >= ?MAX_RETRIES ->
    reset(C);
expire(C0) ->
    C = C0#c{retries = C0#c.retries + 1, rto = min(C0#c.rto * 2, ?RTO_MAX)},
    case C of
        #c{state = syn_rcvd} ->
            {noreply, arm(syn_ack(C))};
        #c{snd_nxt = Nxt, snd_una = Una} when Nxt =/= Una ->
            {noreply, flush(C#c{snd_nxt = Una, fin_sent = false})};
        _ ->
            case unsent(C) > 0 of
                true -> {noreply, arm(send(C, seq(C#c.snd_una - 1), ?ACK, <<>>))};
                false -> {noreply, C}
            end
    end.

%%% ------------------------------------------------------------- helpers ---

seq(N) -> N band 16#FFFFFFFF.

%% The send queue: the bytes from the first unacknowledged one on, in the
%% binaries the socket read them in.
drop(Q, 0) -> Q;
drop([B | Q], N) when byte_size(B) =< N -> drop(Q, N - byte_size(B));
drop([B | Q], N) -> [binary:part(B, N, byte_size(B) - N) | Q].

slice(Q, Off, Len) -> slice(Q, Off, Len, []).

slice(_, _, 0, Acc) -> lists:reverse(Acc);
slice([B | Q], Off, Len, Acc) when Off >= byte_size(B) -> slice(Q, Off - byte_size(B), Len, Acc);
slice([B | Q], Off, Len, Acc) ->
    N = min(Len, byte_size(B) - Off),
    slice(Q, 0, Len - N, [binary:part(B, Off, N) | Acc]).

%% Writes go through a process of their own, so a host socket that does
%% not take them blocks only that process; each write it finishes is told
%% back, which is what the window counts.
writer(Sock, Owner) ->
    receive
        {write, Data} ->
            case gen_tcp:send(Sock, Data) of
                ok -> Owner ! {written, iolist_size(Data)}, writer(Sock, Owner);
                {error, Why} -> Owner ! {write_error, Why}
            end;
        shutdown ->
            _ = gen_tcp:shutdown(Sock, write),
            writer(Sock, Owner)
    end.
