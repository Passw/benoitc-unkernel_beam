-module(uk_net_pkt).
-moduledoc """
The frames the guest's network device carries: Ethernet II with ARP or
IPv4 in it, and in IPv4 TCP, UDP or ICMP. Parsing what the guest sends and
building what the host answers, with the Internet checksum.

The guest's own checksums are never checked: its device hands TCP and UDP
checksums to the hardware, which here is this host, so they are left
partial. Every checksum of a frame built here is complete, since some
guest programs read their packets raw and check them.
""".

-export([parse/1, ipv4/5, tcp/8, udp/5, icmp/4, arp_reply/4, checksum/1]).
-export([seq_lt/2, seq_le/2, seq_add/2, seq_sub/2]).

-define(ETH_ARP, 16#0806).
-define(ETH_IP, 16#0800).

-define(FIN, 1).
-define(SYN, 2).
-define(RST, 4).
-define(PSH, 8).
-define(ACK, 16).

-type ip() :: <<_:32>>.
-type mac() :: <<_:48>>.
-export_type([ip/0, mac/0]).

%%% --------------------------------------------------------------- input ---

-doc """
What a frame from the guest holds, or `ignore`: an ARP request, or an IPv4
packet that is not a fragment, as TCP, UDP or ICMP.
""".
-spec parse(binary()) ->
          {arp_request, mac(), SenderIp :: ip(), TargetIp :: ip()}
          | {tcp, mac(), Src :: ip(), Dst :: ip(), map()}
          | {udp, mac(), Src :: ip(), Dst :: ip(), {inet:port_number(), inet:port_number(), binary()}}
          | {icmp, mac(), Src :: ip(), Dst :: ip(), binary()}
          | ignore.
parse(<<_Dst:6/binary, _Src:6/binary, ?ETH_ARP:16,
        1:16, 16#0800:16, 6, 4, 1:16, Sha:6/binary, Spa:4/binary, _Tha:6/binary, Tpa:4/binary,
        _/binary>>) ->
    {arp_request, Sha, Spa, Tpa};
parse(<<_Dst:6/binary, Mac:6/binary, ?ETH_IP:16, Ip/binary>>) ->
    ip_in(Mac, Ip);
parse(_) ->
    ignore.

ip_in(Mac, <<4:4, Ihl:4, _Tos, Total:16, _Id:16, _:2, MF:1, Frag:13, _Ttl, Proto,
             _Sum:16, Src:4/binary, Dst:4/binary, Rest/binary>>)
  when Ihl >= 5, MF =:= 0, Frag =:= 0 ->
    OptLen = (Ihl - 5) * 4,
    case Rest of
        <<_:OptLen/binary, Body0/binary>> ->
            Body = case Total of
                       0 -> Body0;
                       _ -> binary:part(Body0, 0, max(0, min(Total - Ihl * 4, byte_size(Body0))))
                   end,
            l4_in(Proto, Mac, Src, Dst, Body);
        _ ->
            ignore
    end;
ip_in(_, _) ->
    ignore.

l4_in(6, Mac, Src, Dst, <<SPort:16, DPort:16, Seq:32, Ack:32, Off:4, _:4, Flags:8,
                          Wnd:16, _Sum:16, _Urg:16, Rest/binary>>) when Off >= 5 ->
    OptLen = (Off - 5) * 4,
    case Rest of
        <<Opts:OptLen/binary, Data/binary>> ->
            {tcp, Mac, Src, Dst,
             maps:merge(#{sport => SPort, dport => DPort, seq => Seq, ack => Ack,
                          flags => Flags, wnd => Wnd, data => Data}, tcp_options(Opts, #{}))};
        _ ->
            ignore
    end;
l4_in(17, Mac, Src, Dst, <<SPort:16, DPort:16, Len:16, _Sum:16, Rest/binary>>) when Len >= 8 ->
    {udp, Mac, Src, Dst, {SPort, DPort, binary:part(Rest, 0, min(Len - 8, byte_size(Rest)))}};
l4_in(1, Mac, Src, Dst, <<_:8/binary, _/binary>> = Icmp) ->
    {icmp, Mac, Src, Dst, Icmp};
l4_in(_, _, _, _, _) ->
    ignore.

%% The two options the host uses: the guest's segment size and its window
%% scale (at most 14). Anything else is skipped by its length.
tcp_options(<<0, _/binary>>, Acc) -> Acc;
tcp_options(<<1, Rest/binary>>, Acc) -> tcp_options(Rest, Acc);
tcp_options(<<2, 4, Mss:16, Rest/binary>>, Acc) -> tcp_options(Rest, Acc#{mss => Mss});
tcp_options(<<3, 3, Ws, Rest/binary>>, Acc) -> tcp_options(Rest, Acc#{wscale => min(Ws, 14)});
tcp_options(<<_, Len, Rest/binary>>, Acc) when Len >= 2, byte_size(Rest) >= Len - 2 ->
    <<_:(Len - 2)/binary, More/binary>> = Rest,
    tcp_options(More, Acc);
tcp_options(_, Acc) -> Acc.

%%% -------------------------------------------------------------- output ---

-doc """
An IPv4 frame to `DstMac` from `SrcMac`: `Proto` 1, 6 or 17, with `L4` as
its payload, from `Src` to `Dst`, its header checksum in place. Don't
fragment is set, which lets every ID be 0 (RFC 6864).
""".
-spec ipv4(mac(), mac(), 1 | 6 | 17, {ip(), ip()}, iodata()) -> binary().
ipv4(DstMac, SrcMac, Proto, {Src, Dst}, L4) ->
    Len = 20 + iolist_size(L4),
    Hdr = <<16#45, 0, Len:16, 0:16, 16#4000:16, 64, Proto, 0:16, Src/binary, Dst/binary>>,
    <<Before:10/binary, _:16, After/binary>> = Hdr,
    iolist_to_binary([DstMac, SrcMac, <<?ETH_IP:16>>, Before, <<(checksum(Hdr)):16>>,
                      After, L4]).

-doc """
A TCP segment from `Src` to `Dst`, ports `{SrcPort, DstPort}`: sequence and
acknowledgement numbers, flags, window, options and data, with the
checksum over the pseudo-header.
""".
-spec tcp({ip(), ip()}, {inet:port_number(), inet:port_number()}, non_neg_integer(),
          non_neg_integer(), non_neg_integer(), non_neg_integer(), binary(), iodata()) -> iodata().
tcp({Src, Dst}, {SPort, DPort}, Seq, Ack, Flags, Wnd, Opts, Data) ->
    Off = 5 + byte_size(Opts) div 4,
    Hdr = <<SPort:16, DPort:16, Seq:32, Ack:32, Off:4, 0:4, Flags:8, Wnd:16>>,
    Len = Off * 4 + iolist_size(Data),
    Sum = checksum([Src, Dst, <<0, 6, Len:16>>, Hdr, <<0:32>>, Opts, Data]),
    [Hdr, <<Sum:16, 0:16>>, Opts, Data].

-doc "A UDP datagram from `Src` to `Dst`, with its checksum.".
-spec udp(ip(), ip(), inet:port_number(), inet:port_number(), iodata()) -> iodata().
udp(Src, Dst, SPort, DPort, Data) ->
    Len = 8 + iolist_size(Data),
    Sum = case checksum([Src, Dst, <<0, 17, Len:16, SPort:16, DPort:16, Len:16, 0:16>>, Data]) of
              0 -> 16#FFFF;
              S -> S
          end,
    [<<SPort:16, DPort:16, Len:16, Sum:16>>, Data].

-doc "An ICMP message of `Type` and `Code`, `Rest` after the checksum.".
-spec icmp(byte(), byte(), <<_:32>>, iodata()) -> iodata().
icmp(Type, Code, Word, Rest) ->
    Sum = checksum([<<Type, Code, 0:16>>, Word, Rest]),
    [<<Type, Code, Sum:16>>, Word, Rest].

-doc "The answer to an ARP request: `Ip` is at `Mac`.".
-spec arp_reply(mac(), ip(), mac(), ip()) -> binary().
arp_reply(Mac, Ip, ToMac, ToIp) ->
    <<ToMac/binary, Mac/binary, ?ETH_ARP:16, 1:16, 16#0800:16, 6, 4, 2:16,
      Mac/binary, Ip/binary, ToMac/binary, ToIp/binary>>.

-doc """
The Internet checksum of `Data`: the ones' complement of the ones'
complement sum of its 16-bit words. Summed 32 bits at a time, which folds
to the same 16-bit sum since 2^16 is 1 modulo 2^16 - 1.
""".
-spec checksum(iodata()) -> 0..16#FFFF.
checksum(Data) ->
    (bnot fold(sum(iolist_to_binary(Data), 0))) band 16#FFFF.

sum(<<W:32, R/binary>>, A) -> sum(R, A + W);
sum(<<W:16, B>>, A) -> A + W + (B bsl 8);
sum(<<W:16>>, A) -> A + W;
sum(<<B>>, A) -> A + (B bsl 8);
sum(<<>>, A) -> A.

fold(S) when S > 16#FFFF -> fold((S band 16#FFFF) + (S bsr 16));
fold(S) -> S.

%%% ------------------------------------------------------------ sequence ---

-doc "`A` before `B` in sequence space, modulo 2^32.".
seq_lt(A, B) -> ((A - B) band 16#FFFFFFFF) >= 16#80000000.
seq_le(A, B) -> A =:= B orelse seq_lt(A, B).
seq_add(A, N) -> (A + N) band 16#FFFFFFFF.
-doc "How far `A` is past `B`, as a signed distance.".
seq_sub(A, B) ->
    case (A - B) band 16#FFFFFFFF of
        D when D >= 16#80000000 -> D - 16#100000000;
        D -> D
    end.
