-module(uk_net).
-moduledoc """
The guest's network, as the SDK's stack gives it in Node: the guest runs
Linux's TCP/IP over an Ethernet device, and this process is everything at
the other end of the wire.

The guest is `10.0.2.15/24`, the gateway `10.0.2.2` and the DNS server
`10.0.2.3`, all answered here. ARP for any address of the subnet answers
with the gateway's MAC. DHCP hands out the guest's address, the route and
the DNS server. DNS asks the host's resolver for IPv4 addresses. A ping to
the gateway or the DNS server is answered; any other is administratively
prohibited. Each TCP connection of the guest is a `uk_net_tcp` process
with a host socket, and each UDP flow a connected host socket, so the
guest reaches what the node can reach, as the node. With `host_loopback`,
the gateway's address stands for the host's `127.0.0.1`.

Nothing comes in that the guest did not start: no inbound connections or
datagrams. To reach a server in the guest, use vsock.
""".
-behaviour(gen_server).

-export([start_link/2, frame/2, guest_mac/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(GUEST, <<10, 0, 2, 15>>).
-define(GW, <<10, 0, 2, 2>>).
-define(DNS, <<10, 0, 2, 3>>).
-define(MASK, <<255, 255, 255, 0>>).
-define(BCAST, <<10, 0, 2, 255>>).
-define(GW_MAC, <<16#52, 16#55, 16#0a, 0, 2, 2>>).
-define(ALL, <<16#FF, 16#FF, 16#FF, 16#FF, 16#FF, 16#FF>>).

-define(LEASE, 86400).
-define(DNS_TTL, 60).
%% Answers kept under the 512 bytes of a plain DNS datagram.
-define(DNS_MAX_ANSWERS, 8).
-define(UDP_FLOWS, 256).
-define(UDP_IDLE, 60000).

-define(SYN, 2).
-define(RST, 4).
-define(ACK, 16).
-define(FIN, 1).

-record(s, {deliver, mac, loopback = false, tcp = #{}, pids = #{}, udp = #{}, socks = #{},
            sweep}).

-doc """
Start the stack. `Deliver` hands a frame to the guest. `Opts`: `mac`, the
guest's MAC, a 6-byte binary; `host_loopback`, `true` for the gateway's
address to reach the host's `127.0.0.1`.
""".
-spec start_link(fun((binary()) -> any()), map()) -> {ok, pid()}.
start_link(Deliver, Opts) -> gen_server:start_link(?MODULE, {Deliver, Opts}, []).

-doc "A frame the guest sent.".
-spec frame(pid(), binary()) -> ok.
frame(Net, Frame) -> gen_server:cast(Net, {frame, Frame}).

-doc "The guest's MAC as last seen, from the atomics the stack shares.".
-spec guest_mac(atomics:atomics_ref()) -> binary().
guest_mac(Ref) -> <<(atomics:get(Ref, 1)):48>>.

%%% ----------------------------------------------------------- callbacks ---

init({Deliver, Opts}) ->
    process_flag(trap_exit, true),
    <<Mac:48>> = maps:get(mac, Opts),
    Ref = atomics:new(1, [{signed, false}]),
    ok = atomics:put(Ref, 1, Mac),
    {ok, #s{deliver = Deliver, mac = Ref, loopback = maps:get(host_loopback, Opts, false)}}.

handle_call(_Msg, _From, S) ->
    {reply, ok, S}.

handle_cast({frame, Frame}, S) ->
    try uk_net_pkt:parse(Frame) of
        ignore -> {noreply, S};
        Parsed -> {noreply, input(Parsed, Frame, S)}
    catch
        _:_ -> {noreply, S}
    end.

handle_info({dns, Query, Result}, S) ->
    dns_answer(Query, Result, S),
    {noreply, S};
handle_info({udp, Sock, _Ip, _Port, Data}, #s{socks = Ss, udp = Fs} = S) ->
    case maps:find(Sock, Ss) of
        {ok, {GPort, Dst, DPort} = Key} ->
            ok = inet:setopts(Sock, [{active, once}]),
            deliver(S, 17, {Dst, ?GUEST}, uk_net_pkt:udp(Dst, ?GUEST, DPort, GPort, Data)),
            Flow = maps:get(Key, Fs),
            {noreply, S#s{udp = Fs#{Key := Flow#{last := now_ms()}}}};
        error ->
            {noreply, S}
    end;
%% A connected socket learns of an ICMP port unreachable as a refused read.
handle_info({udp_error, Sock, econnrefused}, #s{socks = Ss} = S) ->
    case maps:find(Sock, Ss) of
        {ok, {_, Dst, _} = Key} ->
            #{quote := Quote} = maps:get(Key, S#s.udp),
            unreachable(S, Dst, 3, Quote),
            {noreply, close_flow(Key, S)};
        error ->
            {noreply, S}
    end;
handle_info({udp_error, Sock, _}, #s{socks = Ss} = S) ->
    case maps:find(Sock, Ss) of
        {ok, Key} -> {noreply, close_flow(Key, S)};
        error -> {noreply, S}
    end;
handle_info(sweep, #s{udp = Fs} = S) ->
    Now = now_ms(),
    S1 = maps:fold(fun(Key, #{last := Last}, Acc) when Now - Last > ?UDP_IDLE ->
                           close_flow(Key, Acc);
                      (_, _, Acc) ->
                           Acc
                   end, S#s{sweep = undefined}, Fs),
    {noreply, sweep(S1)};
handle_info({'EXIT', Pid, _}, #s{pids = Ps, tcp = Ts} = S) ->
    case maps:take(Pid, Ps) of
        {Key, Ps1} ->
            Ts1 = case Ts of
                      #{Key := {Pid, _}} -> maps:remove(Key, Ts);
                      _ -> Ts
                  end,
            {noreply, S#s{pids = Ps1, tcp = Ts1}};
        error ->
            {noreply, S}
    end;
handle_info(_Msg, S) ->
    {noreply, S}.

terminate(_Why, #s{pids = Ps, socks = Ss}) ->
    _ = [exit(P, kill) || P <- maps:keys(Ps)],
    _ = [gen_udp:close(Sock) || Sock <- maps:keys(Ss)],
    ok.

%%% --------------------------------------------------------------- input ---

input({arp_request, Mac, Ip, Target}, _Frame, S) ->
    learn(Mac, S),
    case Target =/= Ip andalso Target =/= ?GUEST andalso in_subnet(Target) of
        true -> (S#s.deliver)(uk_net_pkt:arp_reply(?GW_MAC, Target, Mac, Ip));
        false -> ok
    end,
    S;
input({udp, Mac, _Src, Dst, {SPort, DPort, Data}}, Frame, S) ->
    learn(Mac, S),
    if
        DPort =:= 67 -> dhcp(Data, S), S;
        DPort =:= 53, Dst =:= ?DNS orelse Dst =:= ?GW -> dns(Dst, SPort, Data), S;
        true -> udp(Dst, SPort, DPort, Data, Frame, S)
    end;
input({tcp, Mac, _Src, Dst, Seg}, _Frame, S) ->
    learn(Mac, S),
    tcp(Dst, Seg, S);
input({icmp, Mac, _Src, Dst, <<8, _/binary>> = Echo}, Frame, S) ->
    learn(Mac, S),
    ping(Dst, Echo, Frame, S),
    S;
input({icmp, Mac, _, _, _}, _Frame, S) ->
    learn(Mac, S),
    S.

%% The guest's MAC is whatever it last sent from.
learn(Mac, #s{mac = Ref}) ->
    <<M:48>> = Mac,
    ok = atomics:put(Ref, 1, M).

%%% ---------------------------------------------------------------- dhcp ---

%% DISCOVER gets an OFFER, REQUEST and INFORM an ACK, of the one address
%% there is; anything else is ignored.
dhcp(<<1, _Htype, _Hlen, _Hops, Xid:4/binary, _Secs:16, Flags:16, Ciaddr:4/binary,
       _Yiaddr:4/binary, _Siaddr:4/binary, _Giaddr:4/binary, Chaddr:16/binary,
       _Sname:64/binary, _File:128/binary, 16#63825363:32, Opts/binary>>, S) ->
    case {dhcp_type(Opts), Chaddr} of
        {undefined, _} -> ok;
        {Type, <<Mac:6/binary, _/binary>>} when Type =:= 1; Type =:= 3; Type =:= 8 ->
            Reply = case Type of 1 -> 2; _ -> 5 end,
            Yiaddr = case Type of 8 -> <<0:32>>; _ -> ?GUEST end,
            Options = [<<53, 1, Reply>>, <<54, 4, ?GW/binary>>,
                       [<<51, 4, ?LEASE:32>> || Type =/= 8],
                       <<1, 4, ?MASK/binary>>, <<3, 4, ?GW/binary>>, <<6, 4, ?DNS/binary>>,
                       <<28, 4, ?BCAST/binary>>, <<255>>],
            Bootp = [<<2, 1, 6, 0, Xid/binary, 0:16, Flags:16, Ciaddr/binary, Yiaddr/binary,
                       ?GW/binary, 0:32, Chaddr/binary, 0:(192 * 8), 16#63825363:32>>, Options],
            _ = Reply =:= 5 andalso learn(Mac, S),
            Udp = uk_net_pkt:udp(?GW, <<255, 255, 255, 255>>, 67, 68, Bootp),
            (S#s.deliver)(uk_net_pkt:ipv4(?ALL, ?GW_MAC, 17,
                                          {?GW, <<255, 255, 255, 255>>}, Udp));
        _ ->
            ok
    end;
dhcp(_, _) ->
    ok.

dhcp_type(<<53, 1, T, _/binary>>) -> T;
dhcp_type(<<0, Rest/binary>>) -> dhcp_type(Rest);
dhcp_type(<<255, _/binary>>) -> undefined;
dhcp_type(<<_, Len, Rest/binary>>) when byte_size(Rest) >= Len ->
    <<_:Len/binary, More/binary>> = Rest,
    dhcp_type(More);
dhcp_type(_) -> undefined.

%%% ----------------------------------------------------------------- dns ---

%% One question, IPv4 addresses asked of the host's resolver in a process of
%% their own; any other type gets no answers.
dns(Server, Port, <<Id:16, Flags:16, 1:16, _:48, Rest/binary>>) when Flags bsr 15 =:= 0 ->
    case dns_name(Rest, []) of
        {Name, <<QType:16, QClass:16, _/binary>> = After} ->
            Query = #{server => Server, port => Port, id => Id, flags => Flags,
                      question => binary:part(Rest, 0, byte_size(Rest) - byte_size(After) + 4)},
            Net = self(),
            case {QType, QClass} of
                {1, 1} ->
                    _ = spawn(fun() -> Net ! {dns, Query, inet:getaddrs(Name, inet)} end),
                    ok;
                _ ->
                    Net ! {dns, Query, {ok, []}}, ok
            end;
        error ->
            ok
    end;
dns(_, _, _) ->
    ok.

dns_name(<<0, Rest/binary>>, Labels) ->
    {lists:flatten(lists:join($., lists:reverse(Labels))), Rest};
dns_name(<<Len, Label:Len/binary, Rest/binary>>, Labels) when Len < 64 ->
    dns_name(Rest, [binary_to_list(Label) | Labels]);
dns_name(_, _) ->
    error.

dns_answer(#{server := Server, port := Port, id := Id, flags := Flags, question := Q},
           Result, S) ->
    {Rcode, Addrs} = case Result of
                         {ok, []} -> {0, []};
                         {ok, As} -> {0, lists:sublist(As, ?DNS_MAX_ANSWERS)};
                         {error, nxdomain} -> {3, []};
                         {error, _} -> {2, []}
                     end,
    Answers = [<<16#C00C:16, 1:16, 1:16, ?DNS_TTL:32, 4:16, A, B, C, D>>
               || {A, B, C, D} <- Addrs],
    RFlags = 16#8000 bor (Flags band 16#0100) bor 16#0080 bor Rcode,
    Msg = [<<Id:16, RFlags:16, 1:16, (length(Answers)):16, 0:32>>, Q, Answers],
    deliver(S, 17, {Server, ?GUEST}, uk_net_pkt:udp(Server, ?GUEST, 53, Port, Msg)).

%%% ---------------------------------------------------------------- icmp ---

ping(Dst, <<8, Code, _Sum:16, Rest/binary>>, Frame, S) ->
    if
        Dst =:= ?GW; Dst =:= ?DNS ->
            <<Word:4/binary, Data/binary>> = Rest,
            deliver(S, 1, {Dst, ?GUEST}, uk_net_pkt:icmp(0, Code, Word, Data));
        true ->
            case host_for(Dst, S) of
                none -> ok;
                _ -> unreachable(S, ?GW, 13, quote(Frame))
            end
    end.

%% Destination unreachable from `From', quoting the guest's packet.
unreachable(S, From, Code, Quote) ->
    deliver(S, 1, {From, ?GUEST}, uk_net_pkt:icmp(3, Code, <<0:32>>, Quote)).

%% The IP header of a guest frame and the first 8 bytes after it.
quote(<<_:14/binary, _:4, Ihl:4, _/binary>> = Frame) ->
    binary:part(Frame, 14, min(Ihl * 4 + 8, byte_size(Frame) - 14)).

%%% ----------------------------------------------------------------- udp ---

udp(Dst, _SPort, _DPort, _Data, _Frame, S) when Dst =:= <<255, 255, 255, 255>> ->
    S;
udp(<<A, _/binary>>, _, _, _, _, S) when A >= 224, A =< 239 ->
    S;
udp(Dst, SPort, DPort, Data, Frame, S) ->
    case host_for(Dst, S) of
        none ->
            unreachable(S, Dst, 3, quote(Frame)),
            S;
        Host ->
            Key = {SPort, Dst, DPort},
            case open_flow(Key, Host, S) of
                {ok, Sock, S1} ->
                    _ = gen_udp:send(Sock, Data),
                    Flow = maps:get(Key, S1#s.udp),
                    S1#s{udp = (S1#s.udp)#{Key := Flow#{last := now_ms(),
                                                         quote := quote(Frame)}}};
                {error, _} ->
                    S
            end
    end.

%% One connected socket per flow, so only the remote's datagrams come back;
%% the least recently used flow makes room past 256.
open_flow(Key, Host, #s{udp = Fs} = S) ->
    case Fs of
        #{Key := #{sock := Sock}} ->
            {ok, Sock, S};
        _ ->
            S1 = case map_size(Fs) >= ?UDP_FLOWS of
                     true -> close_flow(oldest(Fs), S);
                     false -> S
                 end,
            {_, _, DPort} = Key,
            case gen_udp:open(0, [binary, {active, once}]) of
                {ok, Sock} ->
                    case gen_udp:connect(Sock, Host, DPort) of
                        ok ->
                            Flow = #{sock => Sock, last => now_ms(), quote => <<>>},
                            S2 = S1#s{udp = (S1#s.udp)#{Key => Flow},
                                      socks = (S1#s.socks)#{Sock => Key}},
                            {ok, Sock, sweep(S2)};
                        {error, _} = E ->
                            gen_udp:close(Sock),
                            E
                    end;
                {error, _} = E ->
                    E
            end
    end.

oldest(Fs) ->
    {Key, _} = maps:fold(fun(K, #{last := L}, {_, Min} = Acc) ->
                                 case Min =:= none orelse L < Min of
                                     true -> {K, L};
                                     false -> Acc
                                 end
                         end, {none, none}, Fs),
    Key.

close_flow(Key, #s{udp = Fs, socks = Ss} = S) ->
    case maps:take(Key, Fs) of
        {#{sock := Sock}, Fs1} ->
            gen_udp:close(Sock),
            S#s{udp = Fs1, socks = maps:remove(Sock, Ss)};
        error ->
            S
    end.

%% Flows idle for a minute are closed, looked at every 15 s while any are
%% open.
sweep(#s{sweep = undefined, udp = Fs} = S) when map_size(Fs) > 0 ->
    S#s{sweep = erlang:send_after(?UDP_IDLE div 4, self(), sweep)};
sweep(S) ->
    S.

%%% ----------------------------------------------------------------- tcp ---

%% A connection is the guest's port and the address and port it connects
%% to. A SYN with a new initial sequence number starts it over.
tcp(Dst, #{sport := SPort, dport := DPort, flags := F, seq := Seq} = Seg, #s{tcp = Ts} = S) ->
    Key = {SPort, Dst, DPort},
    Syn = F band ?SYN =/= 0 andalso F band ?ACK =:= 0,
    case Ts of
        #{Key := {Pid, Seq}} when Syn ->
            gen_server:cast(Pid, {segment, Seg}),
            S;
        #{Key := {Pid, _}} when Syn ->
            gen_server:cast(Pid, close),
            connect(Key, Seg, S);
        _ when Syn ->
            connect(Key, Seg, S);
        #{Key := {Pid, _}} ->
            gen_server:cast(Pid, {segment, Seg}),
            S;
        _ ->
            no_connection(Dst, Seg, S),
            S
    end.

connect({SPort, Dst, DPort} = Key, #{seq := Seq} = Seg, S) ->
    {ok, Pid} = uk_net_tcp:start_link(#{syn => Seg, deliver => S#s.deliver, mac => S#s.mac,
                                        gw_mac => ?GW_MAC, ips => {Dst, ?GUEST},
                                        ports => {DPort, SPort},
                                        host => host_for(Dst, S)}),
    S#s{tcp = (S#s.tcp)#{Key => {Pid, Seq}}, pids = (S#s.pids)#{Pid => Key}}.

%% A segment for no connection: a reset, as TCP answers one.
no_connection(_Dst, #{flags := F}, _S) when F band ?RST =/= 0 ->
    ok;
no_connection(Dst, #{sport := SPort, dport := DPort, flags := F, ack := Ack}, S)
  when F band ?ACK =/= 0 ->
    deliver(S, 6, {Dst, ?GUEST},
            uk_net_pkt:tcp({Dst, ?GUEST}, {DPort, SPort}, Ack, 0, ?RST, 0, <<>>, <<>>));
no_connection(Dst, #{sport := SPort, dport := DPort, flags := F, seq := Seq, data := D}, S) ->
    Ack = (Seq + byte_size(D) + (F band ?FIN) + (F band ?SYN) div ?SYN) band 16#FFFFFFFF,
    deliver(S, 6, {Dst, ?GUEST},
            uk_net_pkt:tcp({Dst, ?GUEST}, {DPort, SPort}, 0, Ack, ?RST bor ?ACK, 0, <<>>, <<>>)).

%%% ------------------------------------------------------------- helpers ---

%% Where a guest destination is reached on the host, or `none': the
%% subnet, broadcast, multicast, `0/8' and `127/8' are not, except the
%% gateway's address standing for the host's loopback.
host_for(?GW, #s{loopback = true}) -> {127, 0, 0, 1};
host_for(<<10, 0, 2, _>>, _) -> none;
host_for(<<A, _, _, _>>, _) when A =:= 0; A =:= 127; A >= 224 -> none;
host_for(<<A, B, C, D>>, _) -> {A, B, C, D}.

in_subnet(<<10, 0, 2, _>>) -> true;
in_subnet(_) -> false.

deliver(#s{deliver = Deliver, mac = Ref}, Proto, Ips, L4) ->
    Deliver(uk_net_pkt:ipv4(guest_mac(Ref), ?GW_MAC, Proto, Ips, L4)).

now_ms() -> erlang:monotonic_time(millisecond).
