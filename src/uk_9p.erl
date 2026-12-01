-module(uk_9p).
-moduledoc """
Host directories shared with the guest over 9p.

You normally reach this through `unkernel_beam:mount/4`. The host serves
9P2000.L, the Linux dialect of Plan 9's file protocol, on vsock port 564,
as the JavaScript SDK does. Each directory you share is an export with a
name, `fs1`, `fs2` and so on. The guest mounts one with
`kwbox 9p NAME PATH`, which connects to port 564, attaches to `NAME` and
hands the connection to the kernel's 9p file system. From then on every
file operation in the guest under `PATH` is a request here, served from the
host directory.

One process serves each mounted export; this one only listens and keeps
the exports.

A snapshot of the machine keeps the mounts (`snapshot/1`, `restore/2`):
each session's export, message size and fids, and the vsock connection
it runs on, which the restored guest keeps too. A file a fid had open is
opened again by its path; when it is gone, or another file now has the
name, the fid answers `ESTALE`.

## What the guest can reach

Only what is under the shared directory. Paths are walked one name at a
time and none is followed through a symbolic link on the host: a link in
the shared directory reaches the guest as a link, and the guest resolves it
in its own namespace. Every request checks again that no directory on its
path has become a link, so a guest that swaps a directory for a link to `/`
cannot reach the host's `/` either. Files are read and written with the
rights of the Erlang node; ownership changes are ignored. With `read_only`
every request that would change something answers `EROFS`.
""".
-behaviour(gen_server).

-export([start_link/1, add/4, remove/2, export_at/2, exports/1]).
-export([snapshot/1, restore/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%% The session, in a process of its own.
-export([serve/3, serve_restored/4]).

-include_lib("kernel/include/file.hrl").

-define(PORT, 564).
-define(MSIZE, 131072).
-define(VERSION, <<"9P2000.L">>).
-define(HDR, 7).

-define(Rlerror, 7).
-define(Tstatfs, 8).
-define(Tlopen, 12).
-define(Tlcreate, 14).
-define(Tsymlink, 16).
-define(Tmknod, 18).
-define(Trename, 20).
-define(Treadlink, 22).
-define(Tgetattr, 24).
-define(Tsetattr, 26).
-define(Txattrwalk, 30).
-define(Txattrcreate, 32).
-define(Treaddir, 40).
-define(Tfsync, 50).
-define(Tlock, 52).
-define(Tgetlock, 54).
-define(Tlink, 70).
-define(Tmkdir, 72).
-define(Trenameat, 74).
-define(Tunlinkat, 76).
-define(Tversion, 100).
-define(Tauth, 102).
-define(Tattach, 104).
-define(Tflush, 108).
-define(Twalk, 110).
-define(Tread, 116).
-define(Twrite, 118).
-define(Tclunk, 120).
-define(Tremove, 122).

-define(MUTATING, [?Tlcreate, ?Tsymlink, ?Tmknod, ?Trename, ?Tsetattr,
                   ?Txattrcreate, ?Tlink, ?Tmkdir, ?Trenameat, ?Tunlinkat,
                   ?Twrite, ?Tremove]).

-define(QTDIR, 16#80).
-define(QTSYMLINK, 16#02).
-define(QTFILE, 0).
-define(S_IFDIR, 8#040000).
-define(S_IFREG, 8#100000).
-define(S_IFLNK, 8#120000).
-define(DT_DIR, 4).
-define(DT_REG, 8).
-define(DT_LNK, 10).

-define(O_ACCMODE, 3).
-define(O_WRONLY, 1).
-define(O_CREAT, 8#100).
-define(O_EXCL, 8#200).
-define(O_TRUNC, 8#1000).
-define(O_APPEND, 8#2000).
-define(AT_REMOVEDIR, 16#200).
-define(STATS_BASIC, 16#7FF).
-define(V9FS_MAGIC, 16#01021997).
%% Files belong to the distro images' `user', as in the SDK; root, the base
%% shell's user, can do anything with them anyway.
-define(OWNER, 1000).

-record(st, {vsock, listener, exports = #{}, next = 1}).

-record(export, {name, root, read_only = false, path, conn}).

%%% ------------------------------------------------------------------ api ---

-doc "Listen on vsock port 564 of `Vsock`.".
start_link(Vsock) -> gen_server:start_link(?MODULE, Vsock, []).

-doc """
Share host directory `Dir` as a new export, to be mounted at guest path
`Path`, and answer its name, for the guest's `kwbox 9p NAME PATH`.
""".
add(Server, Dir, ReadOnly, Path) -> gen_server:call(Server, {add, Dir, ReadOnly, Path}).

-doc "Stop serving an export; a guest that still has it mounted gets errors.".
remove(Server, Name) -> gen_server:call(Server, {remove, Name}).

-doc "The export mounted at guest path `Path`.".
export_at(Server, Path) -> gen_server:call(Server, {export_at, Path}).

-doc "The guest paths of every export, sorted.".
exports(Server) -> gen_server:call(Server, exports).

-doc """
The exports and each session's state, at a snapshot point. Every guest
task is parked there and a 9p request holds its task until answered, so
the sessions are quiet; one that is not, still reading a request or
sending a reply, answers `{error, busy}`.
""".
-spec snapshot(pid()) -> {ok, map()} | {error, busy}.
snapshot(Server) -> gen_server:call(Server, snapshot, infinity).

-doc """
Serve what `snapshot/1` saved, before the restored kernel runs: the
exports under their names, and each session on the connection it had.
Answers the connections the guest keeps, `{HostPort, GuestPort}`, or
`{error, {share_missing, Dir}}` when a shared directory is no longer one.
""".
-spec restore(pid(), map()) -> {ok, [{non_neg_integer(), non_neg_integer()}]} | {error, term()}.
restore(Server, Saved) -> gen_server:call(Server, {restore, Saved}, infinity).

%%% ------------------------------------------------------------- callbacks ---

init(Vsock) ->
    process_flag(trap_exit, true),
    %% Passive until a session process owns the connection, so the guest's
    %% first request waits for it.
    {ok, L} = uk_vsock:listen(Vsock, ?PORT, #{active => false}),
    {ok, #st{vsock = Vsock, listener = L}}.

handle_call({add, Dir, ReadOnly, Path}, _From, #st{exports = Es, next = N} = St) ->
    Name = <<"fs", (integer_to_binary(N))/binary>>,
    Root = iolist_to_binary(filename:absname(Dir)),
    Busy = [E || #export{path = P} = E <- maps:values(Es), P =:= Path],
    case file:read_file_info(Root) of
        _ when Busy =/= [] ->
            {reply, {error, ebusy}, St};
        {ok, #file_info{type = directory}} ->
            E = #export{name = Name, root = Root, read_only = ReadOnly, path = Path},
            {reply, {ok, Name}, St#st{exports = Es#{Name => E}, next = N + 1}};
        {ok, _} ->
            {reply, {error, enotdir}, St};
        {error, _} = Err ->
            {reply, Err, St}
    end;
handle_call({remove, Name}, _From, #st{exports = Es} = St) ->
    case maps:take(Name, Es) of
        {#export{conn = Pid}, Es1} when is_pid(Pid) ->
            exit(Pid, kill),
            {reply, ok, St#st{exports = Es1}};
        {_, Es1} ->
            {reply, ok, St#st{exports = Es1}};
        error ->
            {reply, ok, St}
    end;
handle_call({export_at, Path}, _From, #st{exports = Es} = St) ->
    case [N || #export{path = P, name = N} <- maps:values(Es), P =:= Path] of
        [Name] -> {reply, {ok, Name}, St};
        [] -> {reply, {error, enoent}, St}
    end;
handle_call(exports, _From, #st{exports = Es} = St) ->
    {reply, lists:sort([P || #export{path = P} <- maps:values(Es)]), St};
handle_call(snapshot, _From, #st{exports = Es, next = N} = St) ->
    Exports = lists:keysort(1, [{Nm, E} || Nm := E <- Es]),
    Sessions = [session_snapshot(Pid) || {_, #export{conn = Pid}} <- Exports, is_pid(Pid)],
    case [busy || {error, _} <- Sessions] of
        [] ->
            {reply, {ok, #{next => N,
                           exports => [#{name => Nm, root => R, read_only => RO, path => P}
                                       || {_, #export{name = Nm, root = R, read_only = RO,
                                                      path = P}} <- Exports],
                           sessions => [S || {ok, S} <- Sessions]}}, St};
        _ ->
            {reply, {error, busy}, St}
    end;
handle_call({restore, #{next := N, exports := Xs, sessions := Ss}}, _From,
            #st{vsock = V} = St) ->
    case [R || #{root := R} <- Xs, not filelib:is_dir(R)] of
        [Missing | _] ->
            {reply, {error, {share_missing, Missing}}, St};
        [] ->
            Es0 = maps:from_list([{Nm, #export{name = Nm, root = R, read_only = RO, path = P}}
                                  || #{name := Nm, root := R, read_only := RO, path := P} <- Xs]),
            case restore_sessions(Ss, V, Es0, []) of
                {ok, Es, Keep} -> {reply, {ok, Keep}, St#st{exports = Es, next = N}};
                {error, _} = E -> {reply, E, St}
            end
    end;
handle_call({attach, Name, Pid}, _From, #st{exports = Es} = St) ->
    case maps:find(Name, Es) of
        {ok, #export{conn = undefined} = E} ->
            {reply, {ok, E}, St#st{exports = Es#{Name := E#export{conn = Pid}}}};
        {ok, _} ->
            {reply, {error, ebusy}, St};
        error ->
            {reply, {error, enoent}, St}
    end.

handle_cast(_, St) ->
    {noreply, St}.

handle_info({vsock_connection, L, Conn}, #st{listener = L} = St) ->
    Self = self(),
    Pid = proc_lib:spawn_link(?MODULE, serve, [Self, Conn, ?MSIZE]),
    _ = uk_vsock:controlling_process(Conn, Pid),
    Pid ! go,
    {noreply, St};
handle_info({'EXIT', Pid, _}, #st{exports = Es} = St) ->
    Es1 = maps:map(fun(_, #export{conn = P} = E) when P =:= Pid -> E#export{conn = undefined};
                      (_, E) -> E
                   end, Es),
    {noreply, St#st{exports = Es1}};
handle_info(_, St) ->
    {noreply, St}.

%% Ask a session for its state, which it gives only when it has nothing in
%% hand; one that does not answer in time is busy too.
session_snapshot(Pid) ->
    Ref = monitor(process, Pid),
    Pid ! {snapshot, self(), Ref},
    receive
        {Ref, R} -> demonitor(Ref, [flush]), R;
        {'DOWN', Ref, process, Pid, _} -> {error, busy}
    after 5000 ->
        demonitor(Ref, [flush]),
        {error, busy}
    end.

%% Each session takes its connection over and opens its files again in a
%% process of its own: a raw file belongs to the process that opened it.
restore_sessions([], _V, Es, Keep) ->
    {ok, Es, lists:reverse(Keep)};
restore_sessions([#{name := Nm} = S | Rest], V, Es, Keep) ->
    case maps:find(Nm, Es) of
        {ok, E} ->
            Pid = proc_lib:spawn_link(?MODULE, serve_restored, [self(), V, E, S]),
            receive
                {Pid, restored, {ok, Key}} ->
                    restore_sessions(Rest, V, Es#{Nm := E#export{conn = Pid}}, [Key | Keep]);
                {Pid, restored, {error, _} = Err} ->
                    Err
            end;
        error ->
            {error, {unknown_export, Nm}}
    end.

%%% ------------------------------------------------------------- session ---

-record(s, {server, conn, msize, export, fids = #{}, buf = <<>>}).

%% `flags' and `ino': how a file fid was opened, and which file it was, so
%% that a restore can open it again and tell whether it is still the same.
%% A fid whose file could not be opened again is `stale'.
-record(fid, {path = [], type = dir, fd, dir, flags, ino, stale = false}).

-doc false.
serve(Server, Conn, MSize) ->
    receive go -> ok end,
    ok = uk_vsock:setopts(Conn, [{active, true}]),
    loop(#s{server = Server, conn = Conn, msize = MSize}).

loop(#s{conn = Conn, buf = Buf} = S) ->
    receive
        {vsock, Conn, Bytes} ->
            loop(frames(S#s{buf = <<Buf/binary, Bytes/binary>>}));
        {vsock_closed, Conn} ->
            close_all(S),
            _ = uk_vsock:close(Conn),
            ok;
        {snapshot, From, Ref} ->
            From ! {Ref, session_state(S)},
            loop(S)
    end.

%% A session a snapshot restored: its connection, adopted from the saved
%% state, and its fids, the open files opened again.
-doc false.
serve_restored(Server, Vsock, Export, #{msize := M, conn := CS, fids := Fids}) ->
    case uk_vsock:adopt(Vsock, CS, self()) of
        {ok, Conn} ->
            S0 = #s{server = Server, conn = Conn, msize = M, export = Export},
            S = lists:foldl(fun reopen/2, S0, Fids),
            Server ! {self(), restored, {ok, {maps:get(local_port, CS), maps:get(peer_port, CS)}}},
            loop(S);
        {error, _} = E ->
            Server ! {self(), restored, E}
    end.

session_state(#s{buf = <<>>, export = #export{name = Name}, msize = M, fids = Fs,
                 conn = Conn}) ->
    case {process_info(self(), message_queue_len), uk_vsock:snapshot_state(Conn)} of
        {{message_queue_len, 0}, {ok, CS}} ->
            {ok, #{name => Name, msize => M, conn => CS,
                   fids => [saved_fid(N, F) || {N, F} <- lists:keysort(1, maps:to_list(Fs))]}};
        _ ->
            {error, busy}
    end;
session_state(_) ->
    {error, busy}.

saved_fid(N, #fid{path = P, type = T, stale = true}) -> {N, P, T, stale, none};
saved_fid(N, #fid{path = P, type = T, fd = undefined}) -> {N, P, T, none, none};
saved_fid(N, #fid{path = P, type = T, flags = Fl, ino = I}) -> {N, P, T, Fl, I}.

%% Opened as it was, but for creating or emptying it again; another file
%% under the name, or none, leaves the fid stale.
reopen({N, Path, Type, Open, Ino}, S) ->
    F0 = #fid{path = Path, type = Type},
    F = case Open of
            none ->
                F0;
            stale ->
                F0#fid{stale = true};
            Flags ->
                try
                    I = info(S, Path),
                    (I#file_info.type =:= regular andalso inode(Path, I) =:= Ino)
                        orelse throw(stale),
                    Fd = open_file(S, Path, Flags band bnot (?O_TRUNC bor ?O_EXCL bor ?O_CREAT)),
                    F0#fid{fd = Fd, flags = Flags, ino = Ino}
                catch
                    throw:_ -> F0#fid{stale = true}
                end
        end,
    put_fid(N, F, S).

frames(#s{buf = <<Size:32/little, _/binary>>, conn = Conn})
  when Size < ?HDR; Size > ?MSIZE ->
    %% Not 9p, or bigger than this server ever allows.
    _ = uk_vsock:close(Conn),
    exit(normal);
frames(#s{buf = <<Size:32/little, Rest0/binary>>} = S0) when byte_size(Rest0) >= Size - 4 ->
    Len = Size - 4,
    <<Type, Tag:16/little, Body:(Len - 3)/binary, Rest/binary>> = Rest0,
    {Reply, S} = request(Type, Body, S0#s{buf = Rest}),
    ok = send(S, Type, Tag, Reply),
    frames(S);
frames(S) ->
    S.

send(#s{conn = Conn}, Type, Tag, Reply) ->
    {RType, Body} = case Reply of
                        {error, Errno} -> {?Rlerror, <<Errno:32/little>>};
                        {ok, B} -> {Type + 1, B}
                    end,
    Msg = iolist_to_binary(Body),
    case uk_vsock:send(Conn, <<(byte_size(Msg) + ?HDR):32/little, RType, Tag:16/little,
                               Msg/binary>>) of
        ok -> ok;
        {error, closed} -> ok
    end.

%% Every failure is an errno for the guest; nothing it sends stops the
%% session.
request(Type, Body, S) ->
    try handle(Type, Body, S)
    catch
        throw:{errno, E} -> {{error, E}, S};
        error:{badmatch, _} -> {{error, errno(eproto)}, S};
        error:function_clause -> {{error, errno(eproto)}, S}
    end.

handle(?Tversion, <<MSize:32/little, VLen:16/little, Version:VLen/binary>>, S) ->
    M = max(4096, min(MSize, ?MSIZE)),
    V = case Version of
            <<"9P2000.L", _/binary>> -> ?VERSION;
            _ -> <<"unknown">>
        end,
    S1 = close_all(S),
    {{ok, [<<M:32/little>>, str(V)]}, S1#s{msize = M, fids = #{}}};
handle(?Tflush, _, S) ->
    %% Requests are answered in order, so there is never one to cancel.
    {{ok, <<>>}, S};
handle(?Tauth, _, S) ->
    throw_errno(eopnotsupp, S);
handle(?Tattach, <<Fid:32/little, _Afid:32/little, Rest/binary>>,
       #s{export = undefined, server = Server} = S) ->
    {_Uname, Rest1} = take_str(Rest),
    {Aname, _} = take_str(Rest1),
    case gen_server:call(Server, {attach, Aname, self()}) of
        {ok, E} ->
            S1 = S#s{export = E},
            {{ok, qid(S1, [])}, put_fid(Fid, #fid{}, S1)};
        {error, Why} ->
            throw_errno(Why, S)
    end;
handle(_Type, _Body, #s{export = undefined}) ->
    throw({errno, errno(ebadf)});
handle(?Tattach, <<Fid:32/little, _Afid:32/little, Rest/binary>>,
       #s{export = #export{name = Name}} = S) ->
    %% The guest attaches again for each user that touches the mount
    %% (`access=client'), to the same export.
    {_Uname, Rest1} = take_str(Rest),
    case take_str(Rest1) of
        {Name, _} -> {{ok, qid(S, [])}, put_fid(Fid, #fid{}, close_fid(Fid, S))};
        _ -> throw({errno, errno(enoent)})
    end;
handle(Type, Body, #s{export = #export{read_only = true}} = S) ->
    case read_only_refuses(Type, Body) of
        true when Type =:= ?Tremove ->
            %% A remove clunks the fid even when it fails.
            <<Fid:32/little>> = Body,
            {{error, errno(erofs)}, drop_fid(Fid, S)};
        true ->
            throw({errno, errno(erofs)});
        false ->
            op(Type, Body, S)
    end;
handle(Type, Body, S) ->
    op(Type, Body, S).

read_only_refuses(?Tlopen, <<_Fid:32/little, Flags:32/little>>) ->
    Flags band ?O_ACCMODE =/= 0 orelse Flags band ?O_TRUNC =/= 0;
read_only_refuses(Type, _) ->
    lists:member(Type, ?MUTATING).

op(?Twalk, <<Fid:32/little, NewFid:32/little, N:16/little, Names/binary>>, S) ->
    F = fid(Fid, S),
    {Qids, Path, Type} = walk(S, F#fid.path, F#fid.type, names(N, Names), []),
    S1 = case length(Qids) of
             N -> put_fid(NewFid, #fid{path = Path, type = Type}, close_fid(NewFid, S));
             _ -> S
         end,
    {{ok, [<<(length(Qids)):16/little>> | Qids]}, S1};
op(Type, <<Fid:32/little>>, S) when Type =:= ?Tclunk; Type =:= ?Tremove ->
    F = any_fid(Fid, S),
    S1 = drop_fid(Fid, S),
    case Type of
        ?Tclunk ->
            {{ok, <<>>}, S1};
        ?Tremove when F#fid.stale ->
            {{error, errno(estale)}, S1};
        ?Tremove when F#fid.path =:= [] ->
            {{error, errno(ebusy)}, S1};
        ?Tremove ->
            R = try remove_path(S, F#fid.path, F#fid.type =:= dir) of
                    ok -> {ok, <<>>}
                catch
                    throw:{errno, E} -> {error, E}
                end,
            {R, S1}
    end;
op(?Tstatfs, <<Fid:32/little>>, S) ->
    _ = fid(Fid, S),
    {{ok, <<?V9FS_MAGIC:32/little, 4096:32/little, 0:64, 0:64, 0:64, 0:64, 0:64,
            0:64, 255:32/little>>}, S};
op(?Tlopen, <<Fid:32/little, Flags:32/little>>, S) ->
    F = fid(Fid, S),
    Info = info(S, F#fid.path),
    case Info#file_info.type of
        regular ->
            Fd = open_file(S, F#fid.path, Flags),
            S1 = put_fid(Fid, F#fid{type = file, fd = Fd, dir = undefined, flags = Flags,
                                    ino = inode(F#fid.path, Info)}, close_fd(F, S)),
            {{ok, [qid(S1, F#fid.path), <<0:32>>]}, S1};
        directory ->
            S1 = put_fid(Fid, F#fid{type = dir, dir = undefined}, S),
            {{ok, [qid(S1, F#fid.path), <<0:32>>]}, S1};
        _ ->
            throw({errno, errno(einval)})
    end;
op(?Tlcreate, <<Fid:32/little, Rest/binary>>, S) ->
    F = dir_fid(Fid, S),
    {Name, <<Flags:32/little, Mode:32/little, _Gid:32/little>>} = take_name(Rest),
    Path = F#fid.path ++ [Name],
    Host = host(S, Path),
    Fd = case file:open(Host, [read, write, exclusive, raw, binary]) of
             {ok, D} ->
                 _ = file:change_mode(Host, Mode band 8#7777),
                 D;
             {error, eexist} when Flags band ?O_EXCL =:= 0 ->
                 regular_or_throw(info(S, Path)),
                 open_file(S, Path, (Flags band bnot ?O_ACCMODE) bor 2);
             {error, Why} ->
                 throw({errno, errno(Why)})
         end,
    I = info(S, Path),
    S1 = put_fid(Fid, F#fid{path = Path, type = file, fd = Fd, flags = Flags,
                            ino = inode(Path, I)}, close_fd(F, S)),
    {{ok, [qid(S1, Path, I), <<0:32>>]}, S1};
op(?Tmkdir, <<Fid:32/little, Rest/binary>>, S) ->
    F = dir_fid(Fid, S),
    {Name, <<Mode:32/little, _Gid:32/little>>} = take_name(Rest),
    Path = F#fid.path ++ [Name],
    Host = host(S, Path),
    ok = posix(file:make_dir(Host)),
    _ = file:change_mode(Host, Mode band 8#7777),
    {{ok, qid(S, Path)}, S};
op(?Tsymlink, <<Fid:32/little, Rest/binary>>, S) ->
    F = dir_fid(Fid, S),
    {Name, Rest1} = take_name(Rest),
    {Target, <<_Gid:32/little>>} = take_str(Rest1),
    Path = F#fid.path ++ [Name],
    ok = posix(file:make_symlink(Target, host(S, Path))),
    {{ok, qid(S, Path)}, S};
op(?Tlink, _, _S) ->
    throw({errno, errno(eperm)});
op(?Tmknod, _, _S) ->
    throw({errno, errno(eopnotsupp)});
op(?Tunlinkat, <<Fid:32/little, Rest/binary>>, S) ->
    F = dir_fid(Fid, S),
    {Name, <<Flags:32/little>>} = take_name(Rest),
    ok = remove_path(S, F#fid.path ++ [Name], Flags band ?AT_REMOVEDIR =/= 0),
    {{ok, <<>>}, S};
op(?Trenameat, <<OldFid:32/little, Rest/binary>>, S) ->
    OD = dir_fid(OldFid, S),
    {OldName, <<NewFid:32/little, Rest1/binary>>} = take_name(Rest),
    ND = dir_fid(NewFid, S),
    {NewName, _} = take_name(Rest1),
    rename(S, OD#fid.path ++ [OldName], ND#fid.path ++ [NewName]);
op(?Trename, <<Fid:32/little, DFid:32/little, Rest/binary>>, S) ->
    F = fid(Fid, S),
    D = dir_fid(DFid, S),
    {Name, _} = take_name(Rest),
    rename(S, F#fid.path, D#fid.path ++ [Name]);
op(?Treadlink, <<Fid:32/little>>, S) ->
    F = fid(Fid, S),
    case file:read_link_all(host(S, F#fid.path)) of
        {ok, Target} -> {{ok, str(name_bin(Target))}, S};
        {error, Why} -> throw({errno, errno(Why)})
    end;
op(?Tgetattr, <<Fid:32/little, _Mask:64/little>>, S) ->
    F = fid(Fid, S),
    I = info(S, F#fid.path),
    {{ok, getattr(S, F#fid.path, I)}, S};
op(?Tsetattr, <<Fid:32/little, Valid:32/little, Mode:32/little, _Uid:32/little,
                _Gid:32/little, Size:64/little, ASec:64/little, _ANsec:64/little,
                MSec:64/little, _MNsec:64/little>>, S) ->
    F = fid(Fid, S),
    setattr(S, F, Valid, Mode, Size, ASec, MSec),
    {{ok, <<>>}, S};
op(?Treaddir, <<Fid:32/little, Offset:64/little, Count:32/little>>, S) ->
    F = fid(Fid, S),
    F#fid.type =:= dir orelse throw({errno, errno(enotdir)}),
    Entries = case {Offset, F#fid.dir} of
                  {0, _} -> dir_entries(S, F#fid.path);
                  {_, undefined} -> dir_entries(S, F#fid.path);
                  {_, Cached} -> Cached
              end,
    Max = min(Count, S#s.msize - ?HDR - 4),
    Data = readdir(lists:nthtail(min(Offset, length(Entries)), Entries), Offset, Max, []),
    S1 = put_fid(Fid, F#fid{dir = Entries}, S),
    {{ok, [<<(iolist_size(Data)):32/little>>, Data]}, S1};
op(?Tread, <<Fid:32/little, Offset:64/little, Count0:32/little>>, S) ->
    F = fid(Fid, S),
    Fd = open_fd(F),
    Count = min(Count0, S#s.msize - ?HDR - 4),
    Data = case file:pread(Fd, Offset, Count) of
               {ok, D} -> D;
               eof -> <<>>;
               {error, Why} -> throw({errno, errno(Why)})
           end,
    {{ok, [<<(byte_size(Data)):32/little>>, Data]}, S};
op(?Twrite, <<Fid:32/little, Offset:64/little, Count:32/little, Data:Count/binary,
              _/binary>>, S) ->
    F = fid(Fid, S),
    Fd = open_fd(F),
    ok = posix(file:pwrite(Fd, Offset, Data)),
    {{ok, <<Count:32/little>>}, S};
op(?Tfsync, <<Fid:32/little, _/binary>>, S) ->
    case fid(Fid, S) of
        #fid{fd = undefined} -> ok;
        #fid{fd = Fd} -> _ = file:sync(Fd)
    end,
    {{ok, <<>>}, S};
op(?Tlock, <<Fid:32/little, _/binary>>, S) ->
    _ = fid(Fid, S),
    {{ok, <<0>>}, S};
op(?Tgetlock, <<Fid:32/little, _Type, Start:64/little, Length:64/little,
                ProcId:32/little, Rest/binary>>, S) ->
    _ = fid(Fid, S),
    {Client, _} = take_str(Rest),
    %% F_UNLCK: nothing holds a lock here.
    {{ok, [<<2, Start:64/little, Length:64/little, ProcId:32/little>>, str(Client)]}, S};
op(_Type, _Body, _S) ->
    throw({errno, errno(eopnotsupp)}).

%%% ---------------------------------------------------------- operations ---

walk(_S, Path, Type, [], Qids) ->
    {lists:reverse(Qids), Path, Type};
walk(S, Path, Type, [Name | More], Qids) ->
    try
        Type =:= dir orelse throw({errno, errno(enotdir)}),
        Next = case Name of
                   <<"..">> -> up(Path);
                   _ -> ok = check_name(Name), Path ++ [Name]
               end,
        {Next, info(S, Next)}
    of
        {Next1, I} -> walk(S, Next1, ftype(I), More, [qid_bin(Next1, I) | Qids])
    catch
        %% Only the first name failing is an error; after that the walk
        %% answers how far it got.
        throw:{errno, _} when Qids =/= [] -> {lists:reverse(Qids), Path, Type}
    end.

up([]) -> [];
up(Path) -> lists:droplast(Path).

rename(S, From, To) ->
    From =:= [] andalso throw({errno, errno(ebusy)}),
    lists:prefix(From, To) andalso From =/= To andalso throw({errno, errno(einval)}),
    case From =:= To of
        true -> ok;
        false -> ok = posix(file:rename(host(S, From), host(S, To)))
    end,
    %% Fids under the old name follow it.
    Fids = maps:map(fun(_, #fid{path = P} = F) ->
                            case lists:prefix(From, P) of
                                true -> F#fid{path = To ++ lists:nthtail(length(From), P)};
                                false -> F
                            end
                    end, S#s.fids),
    {{ok, <<>>}, S#s{fids = Fids}}.

remove_path(S, Path, Dir) ->
    Host = host(S, Path),
    posix(case Dir of
              true -> file:del_dir(Host);
              false -> file:delete(Host)
          end).

open_file(S, Path, Flags) ->
    Host = host(S, Path),
    Access = case Flags band ?O_ACCMODE of
                 0 -> [read];
                 ?O_WRONLY -> [read, write];
                 _ -> [read, write]
             end,
    Modes = case Flags band ?O_APPEND of
                0 -> Access;
                _ -> [append | Access]
            end,
    Fd = case file:open(Host, [raw, binary | Modes]) of
             {ok, D} -> D;
             %% Write-only on a file this node may not read.
             {error, eacces} when Flags band ?O_ACCMODE =:= ?O_WRONLY ->
                 {ok, D} = posix(file:open(Host, [raw, binary, write, read])), D;
             {error, Why} -> throw({errno, errno(Why)})
         end,
    case Flags band ?O_TRUNC of
        0 -> Fd;
        _ ->
            {ok, 0} = file:position(Fd, 0),
            ok = posix(file:truncate(Fd)),
            Fd
    end.

%% The host calls behind a mode, a size and times follow a link at the end
%% of the path, so each looks at what the name is first: a link the guest
%% made could otherwise lead them to a host file outside the export.
setattr(S, F, Valid, Mode, Size, ASec, MSec) ->
    Path = F#fid.path,
    _ = Valid band 1 =/= 0 andalso chmod(S, Path, Mode),
    _ = Valid band 8 =/= 0 andalso truncate(S, F, Size),
    Now = os:system_time(second),
    Times = [{#file_info.atime, case Valid band 128 of 0 -> Now; _ -> ASec end}
             || Valid band 16 =/= 0]
         ++ [{#file_info.mtime, case Valid band 256 of 0 -> Now; _ -> MSec end}
             || Valid band 32 =/= 0],
    case Times of
        [] -> ok;
        _ -> set_times(S, Path, Times)
    end.

set_times(S, Path, Times) ->
    case info(S, Path) of
        %% The file module sets the times of what a link points to, never
        %% those of the link: a link keeps its own.
        #file_info{type = symlink} ->
            ok;
        I0 ->
            I = lists:foldl(fun({K, V}, Acc) -> setelement(K, Acc, V) end,
                            I0#file_info{mode = undefined, uid = undefined,
                                         gid = undefined}, Times),
            ok = posix(file:write_file_info(host(S, Path), I, [{time, posix}]))
    end.

%% Linux gives a link no mode of its own.
chmod(S, Path, Mode) ->
    case info(S, Path) of
        #file_info{type = symlink} -> throw({errno, errno(eopnotsupp)});
        _ -> posix(file:change_mode(host(S, Path), Mode band 8#7777))
    end.

%% Through the fid's open file when it has one: the guest may have removed
%% the name since, or put a link there. A file open for reading only cannot
%% change size, and the name is used then, as for a fid that is not open.
truncate(S, #fid{fd = undefined, path = Path}, Size) ->
    truncate_path(S, Path, Size);
truncate(S, #fid{fd = Fd, path = Path}, Size) ->
    case set_size(Fd, Size) of
        ok -> ok;
        {error, _} -> truncate_path(S, Path, Size)
    end.

truncate_path(S, Path, Size) ->
    case info(S, Path) of
        #file_info{type = regular} ->
            {ok, Fd} = posix(file:open(host(S, Path), [raw, binary, read, write])),
            try posix(set_size(Fd, Size)) after file:close(Fd) end;
        #file_info{type = directory} ->
            throw({errno, errno(eisdir)});
        _ ->
            throw({errno, errno(einval)})
    end.

set_size(Fd, Size) ->
    case file:position(Fd, Size) of
        {ok, Size} -> file:truncate(Fd);
        {error, _} = E -> E
    end.

dir_entries(S, Path) ->
    %% The directory may have been swapped for a link since the fid was
    %% walked to it; listing the name would list where the link points.
    Self = info(S, Path),
    Self#file_info.type =:= directory orelse throw({errno, errno(enotdir)}),
    Names = case file:list_dir_all(host(S, Path)) of
                {ok, Ns} -> lists:sort([name_bin(N) || N <- Ns]);
                {error, Why} -> throw({errno, errno(Why)})
            end,
    Parent = info(S, up(Path)),
    [{<<".">>, Path, Self}, {<<"..">>, up(Path), Parent}
     | [{N, Path ++ [N], I} || N <- Names, is_binary(N),
                              {ok, I} <- [file:read_link_info(host(S, Path ++ [N]),
                                                              [{time, posix}])]]].

readdir([], _Off, _Max, Acc) ->
    lists:reverse(Acc);
readdir([{Name, P, I} | More], Off, Max, Acc) ->
    Entry = [qid_bin(P, I), <<(Off + 1):64/little, (dtype(I))>>, str(Name)],
    case iolist_size(Acc) + iolist_size(Entry) > Max of
        true -> lists:reverse(Acc);
        false -> readdir(More, Off + 1, Max, [Entry | Acc])
    end.

getattr(S, Path, #file_info{} = I) ->
    Perm = case I#file_info.mode of
               undefined -> 8#644;
               M -> M band 8#7777
           end,
    Size = I#file_info.size,
    [<<?STATS_BASIC:64/little>>, qid(S, Path, I),
     <<(fmt(I) bor Perm):32/little, ?OWNER:32/little, ?OWNER:32/little,
       (max(1, I#file_info.links)):64/little, 0:64, Size:64/little, 4096:64/little,
       ((Size + 511) div 512):64/little,
       (secs(I#file_info.atime)):64/little, 0:64,
       (secs(I#file_info.mtime)):64/little, 0:64,
       (secs(I#file_info.ctime)):64/little, 0:64,
       0:64, 0:64, 0:64, 0:64>>].

%%% ------------------------------------------------------------- confine ---

%% The host path of `Path', after checking that every directory on the way
%% is a real directory and not a link: the guest only ever reaches what is
%% under the root.
host(#s{export = #export{root = Root}}, Path) ->
    _ = lists:foldl(fun check_dir/2, Root, parents(Path)),
    iolist_to_binary([Root | [[$/, N] || N <- Path]]).

check_dir(Name, Dir) ->
    Next = <<Dir/binary, "/", Name/binary>>,
    case file:read_link_info(Next) of
        {ok, #file_info{type = directory}} -> Next;
        {ok, _} -> throw({errno, errno(enotdir)});
        {error, Why} -> throw({errno, errno(Why)})
    end.

parents([]) -> [];
parents(Path) -> lists:droplast(Path).

%% The root is the directory you shared, which may itself be reached
%% through a link (`/tmp' on macOS): it alone is followed.
info(#s{export = #export{root = Root}}, []) ->
    case file:read_file_info(Root, [{time, posix}]) of
        {ok, I} -> I;
        {error, Why} -> throw({errno, errno(Why)})
    end;
info(S, Path) ->
    case file:read_link_info(host(S, Path), [{time, posix}]) of
        {ok, I} -> I;
        {error, Why} -> throw({errno, errno(Why)})
    end.

check_name(Name) ->
    Bad = Name =:= <<>> orelse Name =:= <<".">> orelse Name =:= <<"..">>
        orelse binary:match(Name, [<<"/">>, <<0>>]) =/= nomatch,
    Bad andalso throw({errno, errno(einval)}),
    byte_size(Name) > 255 andalso throw({errno, errno(enametoolong)}),
    ok.

%%% ------------------------------------------------------------- helpers ---

%% A fid that a restore could not open again answers `ESTALE' to everything
%% but a clunk or a remove, which drop it.
fid(N, S) ->
    case any_fid(N, S) of
        #fid{stale = true} -> throw({errno, errno(estale)});
        F -> F
    end.

any_fid(N, #s{fids = Fs}) ->
    case maps:find(N, Fs) of
        {ok, F} -> F;
        error -> throw({errno, errno(ebadf)})
    end.

dir_fid(N, S) ->
    case fid(N, S) of
        #fid{type = dir} = F -> F;
        _ -> throw({errno, errno(enotdir)})
    end.

open_fd(#fid{fd = undefined, type = dir}) -> throw({errno, errno(eisdir)});
open_fd(#fid{fd = undefined}) -> throw({errno, errno(ebadf)});
open_fd(#fid{fd = Fd}) -> Fd.

put_fid(N, F, #s{fids = Fs} = S) -> S#s{fids = Fs#{N => F}}.

drop_fid(N, #s{fids = Fs} = S) ->
    case maps:take(N, Fs) of
        {F, Fs1} -> _ = close_fd(F, S), S#s{fids = Fs1};
        error -> S
    end.

close_fid(N, S) -> drop_fid(N, S).

close_fd(#fid{fd = undefined}, S) -> S;
close_fd(#fid{fd = Fd}, S) -> _ = file:close(Fd), S.

close_all(#s{fids = Fs} = S) ->
    _ = [file:close(Fd) || #fid{fd = Fd} <- maps:values(Fs), Fd =/= undefined],
    S#s{fids = #{}}.

regular_or_throw(#file_info{type = regular}) -> ok;
regular_or_throw(#file_info{type = directory}) -> throw({errno, errno(eisdir)});
regular_or_throw(_) -> throw({errno, errno(eexist)}).

names(0, _) -> [];
names(N, <<Len:16/little, Name:Len/binary, Rest/binary>>) -> [Name | names(N - 1, Rest)].

take_str(<<Len:16/little, S:Len/binary, Rest/binary>>) -> {S, Rest}.

take_name(Bin) ->
    {Name, Rest} = take_str(Bin),
    ok = check_name(Name),
    {Name, Rest}.

str(B) -> <<(byte_size(B)):16/little, B/binary>>.

%% A file name as the host gave it: a list when it decodes, raw bytes when
%% it does not.
name_bin(N) when is_binary(N) -> N;
name_bin(N) -> unicode:characters_to_binary(N).

qid(S, Path) -> qid(S, Path, info(S, Path)).
qid(_S, Path, I) -> qid_bin(Path, I).

qid_bin(Path, #file_info{} = I) ->
    Version = case (secs(I#file_info.mtime) bxor (I#file_info.size * 2654435761))
                   band 16#FFFFFFFF of
                  0 -> 1;
                  V -> V
              end,
    <<(qtype(I)), Version:32/little, (inode(Path, I)):64/little>>.

inode(_Path, #file_info{inode = Ino, major_device = Dev})
  when is_integer(Ino), Ino > 0 ->
    case Dev of
        D when is_integer(D), D =/= 0 -> ((D bsl 40) bxor Ino) band 16#FFFFFFFFFFFFFFFF;
        _ -> Ino
    end;
inode(Path, _) ->
    erlang:phash2(Path, 1 bsl 32) bor (1 bsl 63).

ftype(#file_info{type = directory}) -> dir;
ftype(#file_info{type = symlink}) -> symlink;
ftype(_) -> file.

qtype(#file_info{type = directory}) -> ?QTDIR;
qtype(#file_info{type = symlink}) -> ?QTSYMLINK;
qtype(_) -> ?QTFILE.

fmt(#file_info{type = directory}) -> ?S_IFDIR;
fmt(#file_info{type = symlink}) -> ?S_IFLNK;
fmt(_) -> ?S_IFREG.

dtype(#file_info{type = directory}) -> ?DT_DIR;
dtype(#file_info{type = symlink}) -> ?DT_LNK;
dtype(_) -> ?DT_REG.

secs(T) when is_integer(T) -> max(0, T);
secs(_) -> 0.

posix(ok) -> ok;
posix({ok, _} = R) -> R;
posix({error, Why}) -> throw({errno, errno(Why)}).

throw_errno(Why, _S) -> throw({errno, errno(Why)}).

%% Linux errno values, which are what the guest reads.
errno(eperm) -> 1;
errno(enoent) -> 2;
errno(eio) -> 5;
errno(ebadf) -> 9;
errno(eagain) -> 11;
errno(enomem) -> 12;
errno(eacces) -> 13;
errno(ebusy) -> 16;
errno(eexist) -> 17;
errno(exdev) -> 18;
errno(enotdir) -> 20;
errno(eisdir) -> 21;
errno(einval) -> 22;
errno(enfile) -> 23;
errno(emfile) -> 24;
errno(etxtbsy) -> 26;
errno(efbig) -> 27;
errno(enospc) -> 28;
errno(espipe) -> 29;
errno(erofs) -> 30;
errno(emlink) -> 31;
errno(enametoolong) -> 36;
errno(enotempty) -> 39;
errno(eloop) -> 40;
errno(eproto) -> 71;
errno(eilseq) -> 84;
errno(eopnotsupp) -> 95;
errno(enotsup) -> 95;
errno(estale) -> 116;
errno(_) -> 5.
