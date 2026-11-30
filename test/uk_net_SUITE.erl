-module(uk_net_SUITE).
-moduledoc """
The network stack against a guest played by the test: each case sends the
frames the guest's Linux would and checks what comes back, every checksum
included. TCP and UDP go through `host_loopback` to sockets the test
opens on `127.0.0.1`, so no network is needed.
""".

-include_lib("common_test/include/ct.hrl").

-export([all/0, init_per_testcase/2, end_per_testcase/2]).
-export([arp_answers_for_the_subnet/1, dhcp_hands_out_the_address/1,
         dns_answers_from_the_host/1, ping_the_gateway/1,
         tcp_both_ways_and_both_ends/1, tcp_refused/1, tcp_unknown_segment_is_reset/1,
         udp_both_ways/1, udp_to_the_subnet_is_unreachable/1]).

-define(GUEST_MAC, <<16#52, 16#54, 0, 16#12, 16#34, 16#56>>).
-define(GW_MAC, <<16#52, 16#55, 16#0a, 0, 2, 2>>).
-define(ALL, <<16#FF, 16#FF, 16#FF, 16#FF, 16#FF, 16#FF>>).
-define(GUEST, <<10, 0, 2, 15>>).
-define(GW, <<10, 0, 2, 2>>).
-define(DNS, <<10, 0, 2, 3>>).

-define(FIN, 1).
-define(SYN, 2).
-define(RST, 4).
-define(PSH, 8).
-define(ACK, 16).

all() ->
    [arp_answers_for_the_subnet, dhcp_hands_out_the_address, dns_answers_from_the_host,
     ping_the_gateway, tcp_both_ways_and_both_ends, tcp_refused,
     tcp_unknown_segment_is_reset, udp_both_ways, udp_to_the_subnet_is_unreachable].

init_per_testcase(_, Config) ->
    Self = self(),
    {ok, Net} = uk_net:start_link(fun(F) -> Self ! {to_guest, F} end,
                                  #{mac => ?GUEST_MAC, host_loopback => true}),
    [{net, Net} | Config].

end_per_testcase(_, Config) ->
    unlink(?config(net, Config)),
    exit(?config(net, Config), kill),
    ok.

%%% --------------------------------------------------------------- cases ---

arp_answers_for_the_subnet(Config) ->
    {GwMac, Gw, GuestMac, Guest} = {?GW_MAC, ?GW, ?GUEST_MAC, ?GUEST},
    arp(Config, ?GW),
    {arp, ?GUEST_MAC, ?GW_MAC, <<1:16, 16#0800:16, 6, 4, 2:16, GwMac:6/binary, Gw:4/binary,
                                 GuestMac:6/binary, Guest:4/binary, _/binary>>} = from_net(),
    %% Its own address and addresses past the subnet go unanswered.
    arp(Config, ?GUEST),
    arp(Config, <<192, 0, 2, 1>>),
    nothing().

dhcp_hands_out_the_address(Config) ->
    {Gw, GuestMac, Guest} = {?GW, ?GUEST_MAC, ?GUEST},
    [begin
         Bootp = <<1, 1, 6, 0, 16#1234:32, 0:16, 0:16, 0:32, 0:32, 0:32, 0:32,
                   ?GUEST_MAC/binary, 0:80, 0:(192 * 8), 16#63825363:32, 53, 1, Type, 255>>,
         uk_net:frame(net(Config),
                      uk_net_pkt:ipv4(?ALL, ?GUEST_MAC, 17, {<<0:32>>, <<255, 255, 255, 255>>},
                                      uk_net_pkt:udp(<<0:32>>, <<255, 255, 255, 255>>, 68, 67, Bootp))),
         {ip, ?ALL, ?GW_MAC, 17, ?GW, <<255, 255, 255, 255>>,
          #{sport := 67, dport := 68, data := Reply}} = from_net(),
         <<2, 1, 6, 0, 16#1234:32, _:32, _:32, Guest:4/binary, Gw:4/binary, _:32,
           GuestMac:6/binary, _:80, _:(192 * 8), 16#63825363:32, Opts/binary>> = Reply,
         Want = [{53, <<Answer>>}, {1, <<255, 255, 255, 0>>}, {3, ?GW}, {6, ?DNS}],
         [V = proplists:get_value(K, options(Opts)) || {K, V} <- Want]
     end || {Type, Answer} <- [{1, 2}, {3, 5}]].

dns_answers_from_the_host(Config) ->
    {0, Localhost} = dns(Config, <<"localhost">>, 1),
    true = lists:member(<<127, 0, 0, 1>>, Localhost),
    %% Another type has no answers; a name that cannot exist is NXDOMAIN.
    {0, []} = dns(Config, <<"localhost">>, 28),
    {3, []} = dns(Config, <<"nothing.invalid">>, 1).

ping_the_gateway(Config) ->
    ip(Config, 1, ?GW, uk_net_pkt:icmp(8, 0, <<7:16, 1:16>>, <<"ping">>)),
    {ip, ?GUEST_MAC, ?GW_MAC, 1, ?GW, ?GUEST,
     #{type := 0, code := 0, rest := <<7:16, 1:16, "ping">>}} = from_net(),
    %% Beyond the gateway: administratively prohibited, from the gateway.
    ip(Config, 1, <<192, 0, 2, 1>>, uk_net_pkt:icmp(8, 0, <<7:16, 2:16>>, <<"ping">>)),
    {ip, _, _, 1, ?GW, ?GUEST, #{type := 3, code := 13}} = from_net().

%% The guest connects to a host socket, both send, the guest ends its side,
%% then the host ends its own, and the connection is gone.
tcp_both_ways_and_both_ends(Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}]),
    {ok, Port} = inet:port(L),
    Ports = {40000, Port},
    tcp(Config, Ports, 1000, 0, ?SYN, 65535, <<2, 4, 1460:16, 1, 3, 3, 7>>, <<>>),
    {ok, A} = gen_tcp:accept(L, 5000),
    #{seq := Iss, ack := 1001, flags := F0} = segment(Port),
    F0 = ?SYN bor ?ACK,
    tcp(Config, Ports, 1001, Iss + 1, ?ACK, 1024, <<>>, <<>>),
    tcp(Config, Ports, 1001, Iss + 1, ?ACK bor ?PSH, 1024, <<>>, <<"hello">>),
    {ok, <<"hello">>} = gen_tcp:recv(A, 5, 5000),
    #{ack := 1006} = segment(Port),
    ok = gen_tcp:send(A, <<"world">>),
    #{seq := S1, data := <<"world">>} = segment(Port, fun(#{data := D}) -> D =/= <<>> end),
    S1 = Iss + 1,
    tcp(Config, Ports, 1006, Iss + 6, ?ACK, 1024, <<>>, <<>>),
    tcp(Config, Ports, 1006, Iss + 6, ?FIN bor ?ACK, 1024, <<>>, <<>>),
    {error, closed} = gen_tcp:recv(A, 0, 5000),
    #{ack := 1007} = segment(Port),
    ok = gen_tcp:close(A),
    #{seq := S2} = segment(Port, fun(#{flags := F}) -> F band ?FIN =/= 0 end),
    S2 = Iss + 6,
    tcp(Config, Ports, 1007, Iss + 7, ?ACK, 1024, <<>>, <<>>),
    ok = wait_for(fun() -> no_connections(Config) end).

tcp_refused(Config) ->
    {ok, L} = gen_tcp:listen(0, [{ip, loopback}]),
    {ok, Port} = inet:port(L),
    ok = gen_tcp:close(L),
    tcp(Config, {40001, Port}, 5000, 0, ?SYN, 65535, <<>>, <<>>),
    #{flags := F, ack := 5001} = segment(Port),
    F = ?RST bor ?ACK.

tcp_unknown_segment_is_reset(Config) ->
    tcp(Config, {40002, 9}, 1, 777, ?ACK, 1024, <<>>, <<"stray">>),
    #{flags := ?RST, seq := 777} = segment(9).

udp_both_ways(Config) ->
    {ok, U} = gen_udp:open(0, [binary, {active, false}, {ip, loopback}]),
    {ok, Port} = inet:port(U),
    ip(Config, 17, ?GW, uk_net_pkt:udp(?GUEST, ?GW, 5000, Port, <<"ping">>)),
    {ok, {Ip, From, <<"ping">>}} = gen_udp:recv(U, 0, 5000),
    ok = gen_udp:send(U, Ip, From, <<"pong">>),
    {ip, _, _, 17, ?GW, ?GUEST, #{sport := Port, dport := 5000, data := <<"pong">>}} =
        from_net().

udp_to_the_subnet_is_unreachable(Config) ->
    ip(Config, 17, <<10, 0, 2, 7>>, uk_net_pkt:udp(?GUEST, <<10, 0, 2, 7>>, 5000, 7, <<"x">>)),
    {ip, _, _, 1, <<10, 0, 2, 7>>, ?GUEST, #{type := 3, code := 3}} = from_net().

%%% ------------------------------------------------------------- helpers ---

net(Config) -> ?config(net, Config).

arp(Config, Target) ->
    uk_net:frame(net(Config), <<?ALL/binary, ?GUEST_MAC/binary, 16#0806:16, 1:16, 16#0800:16,
                                6, 4, 1:16, ?GUEST_MAC/binary, ?GUEST/binary, 0:48,
                                Target/binary>>).

ip(Config, Proto, Dst, L4) ->
    uk_net:frame(net(Config), uk_net_pkt:ipv4(?GW_MAC, ?GUEST_MAC, Proto, {?GUEST, Dst}, L4)).

tcp(Config, {SPort, DPort}, Seq, Ack, Flags, Wnd, Opts, Data) ->
    ip(Config, 6, ?GW, uk_net_pkt:tcp({?GUEST, ?GW}, {SPort, DPort}, Seq band 16#FFFFFFFF,
                                      Ack band 16#FFFFFFFF, Flags, Wnd, Opts, Data)).

dns(Config, Name, Type) ->
    Labels = [<<(byte_size(L)), L/binary>> || L <- binary:split(Name, <<".">>, [global])],
    Query = [<<16#abcd:16, 16#0100:16, 1:16, 0:48>>, Labels, <<0, Type:16, 1:16>>],
    ip(Config, 17, ?DNS, uk_net_pkt:udp(?GUEST, ?DNS, 5353, 53, Query)),
    {ip, _, _, 17, ?DNS, ?GUEST, #{sport := 53, dport := 5353, data := Reply}} =
        from_net(10000),
    <<16#abcd:16, 1:1, _:11, Rcode:4, 1:16, N:16, 0:32, Rest/binary>> = Reply,
    QLen = iolist_size([Labels, <<0, Type:16, 1:16>>]),
    <<_:QLen/binary, Answers/binary>> = Rest,
    As = [A || <<16#C00C:16, 1:16, 1:16, _Ttl:32, 4:16, A:4/binary>> <= Answers],
    N = length(As),
    {Rcode, As}.

%% The next TCP segment from the gateway's port `Port' for which `Want'
%% holds; the others are skipped.
segment(Port) -> segment(Port, fun(_) -> true end).

segment(Port, Want) ->
    case from_net() of
        {ip, ?GUEST_MAC, ?GW_MAC, 6, ?GW, ?GUEST, #{sport := Port} = Seg} ->
            case Want(Seg) of
                true -> Seg;
                false -> segment(Port, Want)
            end;
        _ ->
            segment(Port, Want)
    end.

from_net() -> from_net(5000).

from_net(Timeout) ->
    receive
        {to_guest, F} -> decode(F)
    after Timeout ->
        ct:fail(nothing_from_the_stack)
    end.

nothing() ->
    receive {to_guest, F} -> ct:fail({unexpected, F}) after 300 -> ok end.

%% A frame for the guest, its checksums checked.
decode(<<Dst:6/binary, Src:6/binary, 16#0806:16, Arp/binary>>) ->
    {arp, Dst, Src, Arp};
decode(<<Dst:6/binary, Src:6/binary, 16#0800:16, Ip/binary>>) ->
    <<4:4, Ihl:4, _, Total:16, _:32, _, Proto, _:16, S:4/binary, D:4/binary, _/binary>> = Ip,
    0 = uk_net_pkt:checksum(binary:part(Ip, 0, Ihl * 4)),
    L4 = binary:part(Ip, Ihl * 4, Total - Ihl * 4),
    0 = case Proto of
            1 -> uk_net_pkt:checksum(L4);
            _ -> uk_net_pkt:checksum([S, D, <<0, Proto, (byte_size(L4)):16>>, L4])
        end,
    {ip, Dst, Src, Proto, S, D, l4(Proto, L4)}.

l4(6, <<SPort:16, DPort:16, Seq:32, Ack:32, Off:4, _:4, Flags, Wnd:16, _:32, Rest/binary>>) ->
    OptLen = (Off - 5) * 4,
    <<_:OptLen/binary, Data/binary>> = Rest,
    #{sport => SPort, dport => DPort, seq => Seq, ack => Ack, flags => Flags, wnd => Wnd,
      data => Data};
l4(17, <<SPort:16, DPort:16, _:32, Data/binary>>) ->
    #{sport => SPort, dport => DPort, data => Data};
l4(1, <<Type, Code, _:16, Rest/binary>>) ->
    #{type => Type, code => Code, rest => Rest}.

options(<<255, _/binary>>) -> [];
options(<<K, L, V:L/binary, Rest/binary>>) -> [{K, V} | options(Rest)].

no_connections(Config) ->
    {links, Links} = process_info(net(Config), links),
    [P || P <- Links, is_pid(P), P =/= self()] =:= [].

wait_for(Fun) -> wait_for(Fun, 50).
wait_for(Fun, 0) -> Fun() orelse ct:fail(timeout), ok;
wait_for(Fun, N) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(100), wait_for(Fun, N - 1)
    end.
