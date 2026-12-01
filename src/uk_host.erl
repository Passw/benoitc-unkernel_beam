-module(uk_host).
-moduledoc """
The kernel's imports: the WASI calls it makes and the `unkernel` host
interface, as the JavaScript SDK implements them, for a machine with a
console and a vsock device.

Every function here runs in the task process that is executing wasm, inside
the host call. It reaches guest memory through the call's context and the
machine's shared state through `uk_vm`.

The vsock device moves whole packets: the guest's sends go to the host's
end (`uk_vsock`), and the packets that end queues on `uk_vm` are read back
here, one per `recv`. Other devices answer as the SDK does when they are
absent: `-19` (`ENODEV`) from their init calls, nothing queued afterwards. The result
arity of each stub is read from the module's own import types, so a stub can
not answer the wrong number of values.
""".

-export([imports/2]).

-include_lib("wasm/include/wasm.hrl").

%% WASI errno values.
-define(SUCCESS, 0).
-define(AGAIN, 6).
-define(BADF, 8).
-define(INVAL, 28).
-define(NOENT, 44).
-define(NOTDIR, 54).
-define(ROFS, 69).

%% Linux errno values the block driver hands back, negated.
-define(EIO, 5).
-define(EBUSY, 16).
-define(ENODEV, 19).
-define(EROFS, 30).
-define(EOPNOTSUPP, 95).

%% The block driver's operations, and the most segments one request has.
-define(BLOCK_READ, 0).
-define(BLOCK_WRITE, 1).
-define(BLOCK_FLUSH, 2).
-define(BLOCK_MAX_SEGS, 128).

%% The page the kernel's free map counts in.
-define(PAGE, 4096).

-define(EVENTTYPE_CLOCK, 0).
-define(EVENTTYPE_FD_READ, 1).
-define(EVENTTYPE_FD_WRITE, 2).

-doc "Every function import of `Mod`, keyed as `wasm:instantiate/3` takes them.".
imports(#module{imports = Imports} = Mod, Opts) ->
    Args = [<<A/binary, 0>> || A <- maps:get(args, Opts)],
    maps:from_list(
      [{{M, N}, host(M, N, results(Mod, T), Args)}
       || #import{module = M, name = N, desc = {func, T}} <- Imports]).

%%% ---------------------------------------------------------------- wasi ---

host(<<"wasi_snapshot_preview1">>, Name, _Results, Args) ->
    wasi(Name, Args);
host(<<"unkernel">>, <<"wasm_snapshot_point">>, _, _) ->
    fun snapshot_point/2;
host(<<"unkernel">>, <<"wasm_switch_to">>, _, _) ->
    fun switch_to/2;
host(<<"unkernel">>, <<"wasm_driver_console_size">>, _, _) ->
    fun(_Ctx, []) ->
        #{cols := C, rows := R} = uk_vm:info(),
        {ok, [(min(R, 65535) bsl 16) bor min(C, 65535)]}
    end;
host(<<"unkernel">>, <<"wasm_driver_vsock_init">>, _, _) ->
    fun(_Ctx, [Cid, RxMax]) -> {ok, [uk_vm:vsock_init(u32(Cid), u32(RxMax))]} end;
host(<<"unkernel">>, <<"wasm_driver_vsock_send">>, _, _) ->
    fun(Ctx, [HdrP, DataP, Len]) ->
        {ok, Hdr} = wasm:read_memory(Ctx, HdrP, 44),
        Data = case u32(Len) of
                   0 -> <<>>;
                   N -> {ok, D} = wasm:read_memory(Ctx, DataP, N), D
               end,
        uk_vsock:from_guest(maps:get(vsock, context()), <<Hdr/binary, Data/binary>>),
        {ok, [0]}
    end;
host(<<"unkernel">>, <<"wasm_driver_vsock_keep">>, _, _) ->
    %% After a restore the kernel resets every vsock connection the host does
    %% not keep: it keeps the shares' 9p sessions, which `uk_9p:restore/2'
    %% serves again.
    fun(_Ctx, [GuestPort, HostPort]) ->
        Keep = maps:get(vsock_keep, context(), []),
        {ok, [case lists:member({u32(HostPort), u32(GuestPort)}, Keep) of
                  true -> 1;
                  false -> 0
              end]}
    end;
host(<<"unkernel">>, <<"wasm_driver_vsock_rx_len">>, _, _) ->
    fun(_Ctx, []) -> {ok, [uk_vm:vsock_rx_len()]} end;
host(<<"unkernel">>, <<"wasm_driver_vsock_recv">>, _, _) ->
    %% The whole packet's length, also when only `Max' bytes of it fit.
    fun(Ctx, [BufP, Max]) ->
        case uk_vm:vsock_recv() of
            none ->
                {ok, [0]};
            Pkt ->
                N = min(u32(Max), byte_size(Pkt)),
                _ = BufP =/= 0 andalso N > 0 andalso
                    wasm:write_memory(Ctx, BufP, binary:part(Pkt, 0, N)),
                {ok, [byte_size(Pkt)]}
        end
    end;
host(<<"unkernel">>, <<"wasm_driver_net_init">>, _, _) ->
    %% The MAC the guest's device takes, or no device.
    fun(Ctx, [MacP]) ->
        case maps:get(net, context(), undefined) of
            undefined ->
                {ok, [-1]};
            _ ->
                ok = wasm:write_memory(Ctx, MacP, maps:get(mac, context())),
                {ok, [0]}
        end
    end;
host(<<"unkernel">>, <<"wasm_driver_net_send">>, _, _) ->
    %% One Ethernet frame. The stack takes it without an answer: this runs
    %% inside the kernel with its bottom halves off.
    fun(Ctx, [BufP, Len]) ->
        {ok, Frame} = wasm:read_memory(Ctx, BufP, Len),
        uk_net:frame(maps:get(net, context()), Frame),
        {ok, [Len]}
    end;
host(<<"unkernel">>, <<"wasm_driver_net_rx_len">>, _, _) ->
    fun(_Ctx, []) -> {ok, [uk_vm:net_rx_len()]} end;
host(<<"unkernel">>, <<"wasm_driver_net_recv">>, _, _) ->
    %% The whole frame's length, also when only `Max' bytes of it fit.
    fun(Ctx, [BufP, Max]) ->
        case uk_vm:net_recv() of
            none ->
                {ok, [0]};
            Frame ->
                N = min(Max, byte_size(Frame)),
                _ = BufP =/= 0 andalso N > 0 andalso
                    wasm:write_memory(Ctx, BufP, binary:part(Frame, 0, N)),
                {ok, [byte_size(Frame)]}
        end
    end;
host(<<"unkernel">>, <<"wasm_driver_block_info">>, _, _) ->
    fun(Ctx, [Dev, InfoP]) -> {ok, [block_info(Ctx, u32(Dev), InfoP)]} end;
host(<<"unkernel">>, <<"wasm_driver_block_submit">>, _, _) ->
    fun(Ctx, [ReqP]) -> {ok, [block_submit(Ctx, ReqP)]} end;
host(<<"unkernel">>, <<"wasm_driver_block_reap">>, _, _) ->
    %% Every request completes inside its submit: none is ever pending.
    fun(_Ctx, []) -> {ok, [0]} end;
host(<<"unkernel">>, Name, Results, _) ->
    Value = absent(Name),
    fun(_Ctx, _Args) -> {ok, [Value || _ <- Results]} end.

%%% ----------------------------------------------------------- snapshots ---

%% `wasm_snapshot_point(result, blocker, free_map, free_bits)', at the end of
%% a park cycle that a snapshot asked for. With result 0 every task is
%% parked and nothing else runs: this task copies the memory, but for the
%% pages the kernel marks free in its map (one bit a page, the lowest bit
%% first). With `stop', it never returns, so no task runs past the copy.
%% Otherwise the cycle failed, `blocker' naming the task that did not park.
snapshot_point(Ctx, [Result, Blocker, FreeMap, FreeBits]) ->
    case s32(Result) of
        0 ->
            case uk_vm:snapshot_point() of
                busy ->
                    {ok, [-?EBUSY]};
                {ok, _Stop} ->
                    {Bytes, Pages} = snapshot_pages(Ctx, FreeMap, FreeBits),
                    case uk_vm:snapshot_taken(Bytes, Pages, clock_ns(1)) of
                        stop -> receive after infinity -> ok end;
                        continue -> {ok, [0]}
                    end
            end;
        Err ->
            uk_vm:snapshot_failed(-Err, cstr(Ctx, Blocker, 64)),
            {ok, [0]}
    end.

snapshot_pages(Ctx, FreeMap, FreeBits) ->
    {ok, WasmPages} = wasm:memory_size(Ctx),
    Bytes = WasmPages * 65536,
    Pages = Bytes div ?PAGE,
    Bits = min(FreeBits, Pages),
    Map = case Bits of
              0 -> <<>>;
              _ -> read(Ctx, FreeMap, (Bits + 7) div 8)
          end,
    {Bytes, [{P * ?PAGE, read(Ctx, P * ?PAGE, (Q - P) * ?PAGE)}
             || {P, Q} <- used_runs(Map, Bits, Pages)]}.

%% The runs `{First, End}' of pages not marked free; past the map's `Bits'
%% pages, every page counts as used.
used_runs(Map, Bits, Pages) ->
    Free = [B band (1 bsl I) =/= 0 || <<B>> <= Map, I <- lists:seq(0, 7)],
    runs(lists:sublist(Free, Bits) ++ lists:duplicate(Pages - Bits, false), 0, none, []).

runs([], _P, none, Acc) -> lists:reverse(Acc);
runs([], P, Start, Acc) -> lists:reverse([{Start, P} | Acc]);
runs([true | T], P, none, Acc) -> runs(T, P + 1, none, Acc);
runs([true | T], P, Start, Acc) -> runs(T, P + 1, none, [{Start, P} | Acc]);
runs([false | T], P, none, Acc) -> runs(T, P + 1, P, Acc);
runs([false | T], P, Start, Acc) -> runs(T, P + 1, Start, Acc).

read(Ctx, Addr, Len) ->
    {ok, Bin} = wasm:read_memory(Ctx, Addr, Len),
    Bin.

%% A C string of at most `Max' bytes, or nothing.
cstr(_Ctx, 0, _Max) ->
    <<>>;
cstr(Ctx, Addr, Max) ->
    case wasm:read_memory(Ctx, Addr, Max) of
        {ok, B} -> hd(binary:split(B, <<0>>));
        _ -> <<>>
    end.

s32(V) ->
    <<S:32/signed>> = <<V:32>>,
    S.

%%% -------------------------------------------------------------- block ---

%% The kernel asks for disk 0, 1, ... until an answer is negative.
block_info(Ctx, Dev, InfoP) ->
    case maps:get(disks, context(), none) of
        {_, Table} when Dev < tuple_size(Table) ->
            {Size, Flags} = element(Dev + 1, Table),
            ok = wasm:write_memory(Ctx, InfoP, <<Size:64/little, Flags:32/little,
                                                 512:32/little>>),
            0;
        _ ->
            -?ENODEV
    end.

%% A request: the disk, the operation, where and how much, and for a read or
%% a write the pieces of guest memory it goes to or comes from. The answer
%% is 0 or a negative errno, which the guest's file systems see as EIO.
block_submit(Ctx, ReqP) ->
    try
        {ok, <<Dev:32/little, Op:32/little, Sector:64/little, Bytes:64/little,
               NSegs:32/little, _Status:32>>} = wasm:read_memory(Ctx, ReqP, 32),
        NSegs =< ?BLOCK_MAX_SEGS orelse throw(?EIO),
        {Server, Table} = maps:get(disks, context(), none),
        Dev < tuple_size(Table) orelse throw(?ENODEV),
        {Size, _} = element(Dev + 1, Table),
        Offset = Sector * 512,
        Op =:= ?BLOCK_FLUSH orelse Offset + Bytes =< Size orelse throw(?EIO),
        Segs = case NSegs of
                   0 -> [];
                   _ ->
                       {ok, S} = wasm:read_memory(Ctx, ReqP + 32, 16 * NSegs),
                       [{A, L} || <<A:64/little, L:64/little>> <= S]
               end,
        block_op(Op, Ctx, Server, Dev, Offset, Bytes, Segs)
    catch
        throw:Errno -> -Errno;
        _:_ -> -?EIO
    end.

block_op(?BLOCK_READ, Ctx, Server, Dev, Offset, Bytes, Segs) ->
    {ok, Data} = block_result(uk_block:read(Server, Dev, Offset, Bytes)),
    _ = lists:foldl(fun({A, L}, Pos) ->
                            ok = wasm:write_memory(Ctx, A, binary:part(Data, Pos, L)),
                            Pos + L
                    end, 0, Segs),
    0;
block_op(?BLOCK_WRITE, Ctx, Server, Dev, Offset, _Bytes, Segs) ->
    Data = [begin {ok, D} = wasm:read_memory(Ctx, A, L), D end || {A, L} <- Segs],
    ok = block_result(uk_block:write(Server, Dev, Offset, Data)),
    0;
block_op(?BLOCK_FLUSH, _Ctx, Server, Dev, _Offset, _Bytes, _Segs) ->
    ok = block_result(uk_block:flush(Server, Dev)),
    0;
%% Discard, write-zeroes and anything else: the disks offer none of them.
block_op(_Op, _Ctx, _Server, _Dev, _Offset, _Bytes, _Segs) ->
    -?EOPNOTSUPP.

block_result({error, erofs}) -> throw(?EROFS);
block_result({error, enodev}) -> throw(?ENODEV);
block_result({error, _}) -> throw(?EIO);
block_result(R) -> R.

wasi(<<"args_sizes_get">>, Args) ->
    fun(Ctx, [ArgcP, SizeP]) ->
        put32(Ctx, ArgcP, length(Args)),
        put32(Ctx, SizeP, iolist_size(Args)),
        {ok, [?SUCCESS]}
    end;
wasi(<<"args_get">>, Args) ->
    fun(Ctx, [ArgvP, BufP]) ->
        lists:foldl(fun(A, {I, B}) ->
                            put32(Ctx, ArgvP + 4 * I, B),
                            ok = wasm:write_memory(Ctx, B, A),
                            {I + 1, B + byte_size(A)}
                    end, {0, BufP}, Args),
        {ok, [?SUCCESS]}
    end;
wasi(<<"clock_time_get">>, _) ->
    fun(Ctx, [Id, _Precision, TimeP]) ->
        irqs(Ctx),
        put64(Ctx, TimeP, clock_ns(Id)),
        {ok, [?SUCCESS]}
    end;
wasi(<<"random_get">>, _) ->
    fun(Ctx, [BufP, Len]) ->
        ok = wasm:write_memory(Ctx, BufP, crypto:strong_rand_bytes(Len)),
        {ok, [?SUCCESS]}
    end;
wasi(<<"proc_exit">>, _) ->
    fun(_Ctx, [Code]) ->
        uk_vm:halt(Code),
        receive after infinity -> ok end
    end;
wasi(<<"sched_yield">>, _) ->
    fun(Ctx, []) ->
        irqs(Ctx),
        erlang:yield(),
        {ok, [?SUCCESS]}
    end;
wasi(<<"fd_write">>, _) ->
    fun(Ctx, [Fd, IovsP, N, NWrittenP]) ->
        Data = gather(Ctx, IovsP, N),
        case Fd of
            1 -> uk_console:write(console(), Data);
            2 -> uk_vm:stderr(Data);
            _ -> ok
        end,
        put32(Ctx, NWrittenP, byte_size(Data)),
        {ok, [?SUCCESS]}
    end;
wasi(<<"fd_read">>, _) ->
    fun(Ctx, [Fd, IovsP, N, NReadP]) -> fd_read(Ctx, Fd, IovsP, N, NReadP) end;
wasi(<<"poll_oneoff">>, _) ->
    fun(Ctx, [InP, OutP, N, NEventsP]) -> poll(Ctx, InP, OutP, N, NEventsP) end;
wasi(<<"fd_prestat_get">>, _) ->
    fun(Ctx, [3, BufP]) ->
            ok = wasm:write_memory(Ctx, BufP, <<0:32/little, 1:32/little>>),
            {ok, [?SUCCESS]};
       (_Ctx, [_, _]) ->
            {ok, [?BADF]}
    end;
wasi(<<"path_open">>, _) ->
    fun(Ctx, [DirFd, _DirFlags, PathP, PathLen, OFlags, _RB, _RI, _FdFlags, OpenedP]) ->
        path_open(Ctx, DirFd, PathP, PathLen, OFlags, OpenedP)
    end;
wasi(<<"fd_close">>, _) ->
    fun(_Ctx, [Fd]) ->
        case uk_vm:close(Fd) of
            ok -> {ok, [?SUCCESS]};
            {error, badf} -> {ok, [?BADF]}
        end
    end;
wasi(<<"fd_filestat_get">>, _) ->
    fun(Ctx, [Fd, BufP]) -> filestat(Ctx, Fd, BufP) end;
wasi(Name, _) ->
    fun(_Ctx, _Args) -> erlang:error({unimplemented_wasi, Name}) end.

fd_read(Ctx, 0, IovsP, N, NReadP) ->
    Iovs = iovecs(Ctx, IovsP, N),
    Want = lists:sum([L || {_, L} <- Iovs]),
    case uk_vm:read_stdin(Want) of
        <<>> when N > 0 -> {ok, [?AGAIN]};
        Got -> scatter(Ctx, Iovs, Got), put32(Ctx, NReadP, byte_size(Got)),
               {ok, [?SUCCESS]}
    end;
fd_read(Ctx, Fd, IovsP, N, NReadP) ->
    Iovs = iovecs(Ctx, IovsP, N),
    Want = lists:sum([L || {_, L} <- Iovs]),
    case uk_vm:read_file(Fd, Want) of
        {ok, Got} -> scatter(Ctx, Iovs, Got), put32(Ctx, NReadP, byte_size(Got)),
                     {ok, [?SUCCESS]};
        {error, badf} -> {ok, [?BADF]}
    end.

path_open(_Ctx, DirFd, _PathP, _PathLen, _OFlags, _OpenedP) when DirFd =/= 3 ->
    {ok, [?BADF]};
path_open(_Ctx, _DirFd, _PathP, _PathLen, OFlags, _OpenedP) when OFlags band 9 =/= 0 ->
    {ok, [?ROFS]};
path_open(Ctx, _DirFd, PathP, PathLen, OFlags, OpenedP) ->
    {ok, Path} = wasm:read_memory(Ctx, PathP, PathLen),
    case uk_vm:open(strip_dots(Path)) of
        {ok, _} when OFlags band 2 =/= 0 -> {ok, [?NOTDIR]};
        {ok, Fd} -> put32(Ctx, OpenedP, Fd), {ok, [?SUCCESS]};
        {error, noent} -> {ok, [?NOENT]}
    end.

strip_dots(<<"./", R/binary>>) -> strip_dots(R);
strip_dots(<<"/", R/binary>>) -> strip_dots(R);
strip_dots(P) -> P.

%% Filetypes: 2 character device, 3 directory, 4 regular file.
filestat(Ctx, Fd, BufP) ->
    {Type, Size} = case Fd of
                       F when F =< 2 -> {2, 0};
                       3 -> {3, 0};
                       _ -> case uk_vm:file_size(Fd) of
                                {ok, S} -> {4, S};
                                {error, badf} -> {badf, 0}
                            end
                   end,
    case Type of
        badf -> {ok, [?BADF]};
        _ ->
            ok = wasm:write_memory(Ctx, BufP, <<0:128, Type, 0:56, 1:64/little,
                                                Size:64/little, 0:192>>),
            {ok, [?SUCCESS]}
    end.

%%% ---------------------------------------------------------------- poll ---

%% The kernel's idle wait. Ready now, or blocked until the earliest clock
%% deadline or until console input wakes it, as the SDK's promise is.
poll(_Ctx, _InP, _OutP, 0, _NEventsP) ->
    {ok, [?INVAL]};
poll(Ctx, InP, OutP, N, NEventsP) ->
    irqs(Ctx),
    {ok, Raw} = wasm:read_memory(Ctx, InP, 48 * N),
    Subs = subscriptions(Raw),
    Events = case ready(Subs) of
                 [] -> wait(Subs), irqs(Ctx), ready(Subs);
                 Now -> Now
             end,
    ok = wasm:write_memory(Ctx, OutP, << <<(event(E))/binary>> || E <- Events >>),
    put32(Ctx, NEventsP, length(Events)),
    {ok, [?SUCCESS]}.

subscriptions(<<User:64/little, Tag, _:7/binary, Rest0:32/binary, More/binary>>) ->
    Sub = case Tag of
              ?EVENTTYPE_CLOCK ->
                  <<Clock:32/little, _:32, Timeout:64/little, _:64, Flags:16/little, _/binary>> = Rest0,
                  Deadline = case Flags band 1 of
                                 1 -> Timeout;
                                 0 -> clock_ns(Clock) + Timeout
                             end,
                  {clock, User, Clock, Deadline};
              _ ->
                  <<Fd:32/little, _/binary>> = Rest0,
                  {fd, User, Tag, Fd}
          end,
    [Sub | subscriptions(More)];
subscriptions(<<>>) ->
    [].

ready(Subs) ->
    lists:filtermap(fun ready_one/1, Subs).

ready_one({clock, User, Clock, Deadline}) ->
    case clock_ns(Clock) >= Deadline of
        true -> {true, {User, ?EVENTTYPE_CLOCK, ?SUCCESS, 0}};
        false -> false
    end;
ready_one({fd, User, ?EVENTTYPE_FD_READ, 0}) ->
    case uk_vm:stdin_queued() of
        0 -> false;
        Q -> {true, {User, ?EVENTTYPE_FD_READ, ?SUCCESS, Q}}
    end;
ready_one({fd, User, ?EVENTTYPE_FD_WRITE, Fd}) when Fd =:= 1; Fd =:= 2 ->
    {true, {User, ?EVENTTYPE_FD_WRITE, ?SUCCESS, 0}};
ready_one({fd, User, Type, _Fd}) ->
    {true, {User, Type, ?BADF, 0}}.

event({User, Type, Error, NBytes}) ->
    <<User:64/little, Error:16/little, Type, 0:40, NBytes:64/little, 0:64>>.

wait(Subs) ->
    %% Each deadline is in its own clock, so what is left is measured there.
    Left = [D - clock_ns(C) || {clock, _, C, D} <- Subs],
    Timeout = case Left of
                  [] -> 60000;
                  _ -> max(0, lists:min(Left)) div 1000000
              end,
    case uk_vm:idle(self()) of
        ready -> ok;
        wait ->
            receive
                uk_wake -> ok
            after Timeout ->
                ok = uk_vm:unidle(self()),
                receive uk_wake -> ok after 0 -> ok end
            end
    end.

%%% ------------------------------------------------------------ switching ---

%% `wasm_switch_to(prev, next, is_new, prev_dead)'. This task parks and the
%% next one runs; when something switches back to this task, the call returns
%% the task that did, as Linux's `switch_to' does.
switch_to(_Ctx, [Prev, Next, IsNew, PrevDead]) ->
    ok = wasm_instance:commit_inflight(),
    ok = uk_vm:switch(Prev, Next, IsNew =/= 0, PrevDead =/= 0, self()),
    case PrevDead of
        0 ->
            receive
                {uk_resume, From} ->
                    ok = wasm_instance:refresh_inflight(),
                    {ok, [From]}
            end;
        _ ->
            receive after infinity -> ok end
    end.

%%% -------------------------------------------------------------- helpers ---

%% Pending interrupt bits go into the kernel's IRQ word from inside a host
%% call of the running task: no other task runs wasm then.
irqs(Ctx) ->
    case uk_vm:take_irqs() of
        0 -> ok;
        Bits ->
            Addr = maps:get(irq_addr, context()),
            {ok, <<Old:32/little>>} = wasm:read_memory(Ctx, Addr, 4),
            ok = wasm:write_memory(Ctx, Addr, <<(Old bor Bits):32/little>>)
    end.

clock_ns(0) -> os:system_time(nanosecond);
clock_ns(_) -> erlang:monotonic_time(nanosecond) - maps:get(t0, context()).

iovecs(Ctx, IovsP, N) ->
    {ok, Raw} = wasm:read_memory(Ctx, IovsP, 8 * N),
    [{P, L} || <<P:32/little, L:32/little>> <= Raw].

gather(Ctx, IovsP, N) ->
    iolist_to_binary([B || {P, L} <- iovecs(Ctx, IovsP, N), L > 0,
                           {ok, B} <- [wasm:read_memory(Ctx, P, L)]]).

scatter(_Ctx, [], _) -> ok;
scatter(_Ctx, _, <<>>) -> ok;
scatter(Ctx, [{P, L} | Iovs], Data) ->
    N = min(L, byte_size(Data)),
    <<Chunk:N/binary, Rest/binary>> = Data,
    ok = wasm:write_memory(Ctx, P, Chunk),
    scatter(Ctx, Iovs, Rest).

put32(Ctx, P, V) -> ok = wasm:write_memory(Ctx, P, <<V:32/little>>).

u32(V) -> V band 16#FFFFFFFF.
put64(Ctx, P, V) -> ok = wasm:write_memory(Ctx, P, <<V:64/little>>).

console() -> maps:get(console, context()).
context() -> persistent_term:get({uk_vm, context}).

results(#module{types = Types}, T) ->
    #subtype{body = #functype{results = Rs}} = lists:nth(T + 1, Types),
    Rs.

%% What each device answers when it is not there, as the SDK's host does.
absent(<<"wasm_driver_virtio_init">>) -> 0;
absent(<<"kw_host_jit_caps">>) -> 0;
absent(<<"kw_host_jit_compile">>) -> -1;
absent(Name) ->
    case binary:match(Name, <<"_init">>) of
        nomatch -> 0;
        _ -> -?ENODEV
    end.
