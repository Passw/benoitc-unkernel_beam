-module(uk_9p_SUITE).
-moduledoc """
The 9p server against a guest played by the test: each case connects to
vsock port 564 as the guest's `kwbox 9p` would, sends 9P2000.L requests
and reads the replies, on a scratch directory.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("kernel/include/file.hrl").

-export([all/0, init_per_testcase/2, end_per_testcase/2]).
-export([attach_walk_getattr/1, create_write_read/1, readdir_lists_names/1,
         guest_link_is_not_followed/1, swapped_directory_is_not_followed/1,
         read_only_refuses_changes/1, attach_rules/1, rename_and_unlink/1,
         setattr_does_not_follow_a_link/1, truncate_uses_the_open_file/1,
         swapped_directory_is_not_listed/1, session_survives_a_restore/1,
         busy_session_is_not_saved/1]).

-define(Rlerror, 7).
-define(Tlopen, 12).
-define(Tlcreate, 14).
-define(Tsymlink, 16).
-define(Tsetattr, 26).
-define(Tgetattr, 24).
-define(Treaddir, 40).
-define(Tmkdir, 72).
-define(Trenameat, 74).
-define(Tunlinkat, 76).
-define(Tversion, 100).
-define(Tattach, 104).
-define(Twalk, 110).
-define(Tread, 116).
-define(Twrite, 118).
-define(Tclunk, 120).

-define(ENOENT, 2).
-define(EBUSY, 16).
-define(ENOTDIR, 20).
-define(EINVAL, 22).
-define(EROFS, 30).
-define(EOPNOTSUPP, 95).
-define(ESTALE, 116).

all() ->
    [attach_walk_getattr, create_write_read, readdir_lists_names,
     guest_link_is_not_followed, swapped_directory_is_not_followed,
     read_only_refuses_changes, attach_rules, rename_and_unlink,
     setattr_does_not_follow_a_link, truncate_uses_the_open_file,
     swapped_directory_is_not_listed, session_survives_a_restore,
     busy_session_is_not_saved].

init_per_testcase(_, Config) ->
    Root = filename:join(?config(priv_dir, Config), integer_to_list(erlang:unique_integer([positive]))),
    Share = filename:join(Root, "share"),
    ok = filelib:ensure_dir(filename:join(Share, "x")),
    Self = self(),
    {ok, V} = uk_vsock:start_link(fun(P) -> Self ! {to_guest, P} end),
    {ok, P9} = uk_9p:start_link(V),
    [{root, Root}, {share, Share}, {vsock, V}, {p9, P9}, {port, 1000} | Config].

end_per_testcase(_, _Config) ->
    ok.

%%% --------------------------------------------------------------- cases ---

attach_walk_getattr(Config) ->
    ok = file:write_file(filename:join(share(Config), "hello.txt"), <<"hi">>),
    C = mount(Config, false),
    {ok, <<1:16/little, _Qid:13/binary>>} = walk(C, 0, 1, [<<"hello.txt">>]),
    {ok, Attr} = rpc(C, ?Tgetattr, <<1:32/little, 16#7FF:64/little>>),
    <<_Valid:64, _Q:13/binary, Mode:32/little, _Uid:32, _Gid:32, _Nlink:64,
      _Rdev:64, Size:64/little, _/binary>> = Attr,
    8#100000 = Mode band 8#170000,
    2 = Size,
    {error, ?ENOENT} = walk(C, 0, 2, [<<"missing">>]).

create_write_read(Config) ->
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, []),
    {ok, _} = rpc(C, ?Tlcreate, [<<1:32/little>>, str(<<"new.txt">>),
                                 <<2:32/little, 8#644:32/little, 0:32>>]),
    {ok, <<5:32/little>>} = rpc(C, ?Twrite, [<<1:32/little, 0:64, 5:32/little>>, <<"hello">>]),
    {ok, <<>>} = rpc(C, ?Tclunk, <<1:32/little>>),
    {ok, <<"hello">>} = file:read_file(filename:join(share(Config), "new.txt")),
    {ok, _} = walk(C, 0, 2, [<<"new.txt">>]),
    {ok, _} = rpc(C, ?Tlopen, <<2:32/little, 0:32>>),
    {ok, <<4:32/little, "ello">>} = rpc(C, ?Tread, <<2:32/little, 1:64/little, 100:32/little>>).

readdir_lists_names(Config) ->
    [ok = file:write_file(filename:join(share(Config), N), <<>>) || N <- ["a", "b"]],
    ok = file:make_dir(filename:join(share(Config), "d")),
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, []),
    {ok, _} = rpc(C, ?Tlopen, <<1:32/little, 0:32>>),
    {ok, <<_N:32/little, Entries/binary>>} = rpc(C, ?Treaddir, <<1:32/little, 0:64, 8192:32/little>>),
    [{<<".">>, 4}, {<<"..">>, 4}, {<<"a">>, 8}, {<<"b">>, 8}, {<<"d">>, 4}] = dirents(Entries).

%% A link the guest makes reaches it as a link: walking through it on the
%% host would read the host's root.
guest_link_is_not_followed(Config) ->
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, []),
    {ok, _} = rpc(C, ?Tsymlink, [<<1:32/little>>, str(<<"esc">>), str(<<"/">>), <<0:32>>]),
    %% One qid for the link itself, and the walk stops there.
    {ok, <<1:16/little, 2, _/binary>>} = walk(C, 0, 2, [<<"esc">>, <<"etc">>]).

%% A directory walked while it was one, then replaced by a link to a place
%% outside the share: the fid's next request must not reach that place.
swapped_directory_is_not_followed(Config) ->
    Outside = filename:join(?config(root, Config), "outside"),
    ok = filelib:ensure_dir(filename:join(Outside, "x")),
    ok = file:write_file(filename:join(Outside, "secret"), <<"host only">>),
    D = filename:join(share(Config), "d"),
    ok = file:make_dir(D),
    ok = file:write_file(filename:join(D, "secret"), <<"shared">>),
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, [<<"d">>, <<"secret">>]),
    ok = file:delete(filename:join(D, "secret")),
    ok = file:del_dir(D),
    ok = file:make_symlink(Outside, D),
    {error, ?ENOTDIR} = rpc(C, ?Tlopen, <<1:32/little, 0:32>>),
    {error, ?ENOTDIR} = rpc(C, ?Tgetattr, <<1:32/little, 16#7FF:64/little>>).

read_only_refuses_changes(Config) ->
    ok = file:write_file(filename:join(share(Config), "f"), <<"ro">>),
    C = mount(Config, true),
    {ok, _} = walk(C, 0, 1, []),
    {error, ?EROFS} = rpc(C, ?Tlcreate, [<<1:32/little>>, str(<<"n">>),
                                         <<2:32/little, 8#644:32/little, 0:32>>]),
    {error, ?EROFS} = rpc(C, ?Tmkdir, [<<1:32/little>>, str(<<"d">>), <<8#755:32/little, 0:32>>]),
    {ok, _} = walk(C, 0, 2, [<<"f">>]),
    {error, ?EROFS} = rpc(C, ?Tlopen, <<2:32/little, 2:32/little>>),
    {ok, _} = rpc(C, ?Tlopen, <<2:32/little, 0:32>>),
    {ok, <<2:32/little, "ro">>} = rpc(C, ?Tread, <<2:32/little, 0:64, 10:32/little>>),
    {ok, ["f"]} = file:list_dir(share(Config)).

attach_rules(Config) ->
    {ok, Name} = uk_9p:add(?config(p9, Config), share(Config), false, <<"/mnt/a">>),
    {error, ebusy} = uk_9p:add(?config(p9, Config), share(Config), false, <<"/mnt/a">>),
    C1 = connect(Config, 1001),
    {error, ?ENOENT} = attach(C1, <<"nope">>),
    {ok, _} = attach(C1, Name),
    C2 = connect(Config, 1002),
    {error, ?EBUSY} = attach(C2, Name),
    %% The guest attaches again on the same connection, once per user, as
    %% Linux does with access=client; never to another export.
    {ok, _} = rpc(C1, ?Tattach, [<<5:32/little, 16#FFFFFFFF:32/little>>, str(<<>>),
                                 str(Name), <<0:32>>]),
    {ok, _} = walk(C1, 5, 6, []),
    {error, ?ENOENT} = rpc(C1, ?Tattach, [<<7:32/little, 16#FFFFFFFF:32/little>>,
                                          str(<<>>), str(<<"fs999">>), <<0:32>>]).

rename_and_unlink(Config) ->
    ok = file:write_file(filename:join(share(Config), "a"), <<"x">>),
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, []),
    {ok, _} = walk(C, 0, 2, [<<"a">>]),
    {ok, <<>>} = rpc(C, ?Trenameat, [<<1:32/little>>, str(<<"a">>), <<1:32/little>>, str(<<"b">>)]),
    {ok, ["b"]} = file:list_dir(share(Config)),
    %% The fid walked to the old name follows it.
    {ok, _} = rpc(C, ?Tlopen, <<2:32/little, 0:32>>),
    {ok, <<>>} = rpc(C, ?Tunlinkat, [<<1:32/little>>, str(<<"b">>), <<0:32>>]),
    {ok, []} = file:list_dir(share(Config)).

%% A link the guest makes to a host file outside the share: a mode, a size
%% or times given to the link must not reach that file.
setattr_does_not_follow_a_link(Config) ->
    Outside = outside_file(Config),
    {ok, #file_info{mtime = MTime}} = file:read_file_info(Outside, [{time, posix}]),
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, []),
    {ok, _} = rpc(C, ?Tsymlink, [<<1:32/little>>, str(<<"esc">>),
                                 str(list_to_binary(Outside)), <<0:32>>]),
    {ok, _} = walk(C, 0, 2, [<<"esc">>]),
    {error, ?EOPNOTSUPP} = setattr(C, 2, 1, 8#666, 0, 0),
    {error, ?EINVAL} = setattr(C, 2, 8, 0, 0, 0),
    {ok, <<>>} = setattr(C, 2, 32 bor 256, 0, 0, 1000000000),
    {ok, <<"host only">>} = file:read_file(Outside),
    {ok, #file_info{mode = Mode, mtime = MTime}} = file:read_file_info(Outside, [{time, posix}]),
    8#600 = Mode band 8#777.

%% A file the guest has open, whose name is then given to a link to a host
%% file outside the share: a new size goes to the open file, not there.
truncate_uses_the_open_file(Config) ->
    Outside = outside_file(Config),
    F = filename:join(share(Config), "f"),
    ok = file:write_file(F, <<"shared">>),
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, [<<"f">>]),
    {ok, _} = rpc(C, ?Tlopen, <<1:32/little, 2:32/little>>),
    ok = file:delete(F),
    ok = file:make_symlink(Outside, F),
    {ok, <<>>} = setattr(C, 1, 8, 0, 2, 0),
    {ok, <<"host only">>} = file:read_file(Outside),
    {ok, <<2:32/little, "sh">>} = rpc(C, ?Tread, <<1:32/little, 0:64, 10:32/little>>).

%% A directory the guest has open, then replaced by a link to a host
%% directory outside the share: reading the open directory must not list
%% that one.
swapped_directory_is_not_listed(Config) ->
    Outside = filename:join(?config(root, Config), "outside"),
    ok = filelib:ensure_dir(filename:join(Outside, "x")),
    ok = file:write_file(filename:join(Outside, "secret"), <<>>),
    D = filename:join(share(Config), "d"),
    ok = file:make_dir(D),
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, [<<"d">>]),
    {ok, _} = rpc(C, ?Tlopen, <<1:32/little, 0:32>>),
    ok = file:del_dir(D),
    ok = file:make_symlink(Outside, D),
    {error, ?ENOTDIR} = rpc(C, ?Treaddir, <<1:32/little, 0:64, 4096:32/little>>).

%% A snapshot keeps a mounted share. A new host serves it again on the
%% connection the guest kept: a fid open before reads on, and one whose file
%% was replaced meanwhile answers ESTALE. A share whose directory is gone
%% is not served.
session_survives_a_restore(Config) ->
    Share = share(Config),
    ok = file:write_file(filename:join(Share, "kept.txt"), <<"kept">>),
    ok = file:write_file(filename:join(Share, "swapped.txt"), <<"old">>),
    C = mount(Config, false),
    {ok, _} = walk(C, 0, 1, [<<"kept.txt">>]),
    {ok, _} = rpc(C, ?Tlopen, <<1:32/little, 0:32>>),
    {ok, _} = walk(C, 0, 2, [<<"swapped.txt">>]),
    {ok, _} = rpc(C, ?Tlopen, <<2:32/little, 0:32>>),
    {ok, Saved} = uk_9p:snapshot(?config(p9, Config)),
    #{sessions := [#{fids := Fids, conn := #{local_port := 564, peer_port := 1000}}]} = Saved,
    3 = length(Fids),
    %% The old host is gone, and the guest's file was replaced.
    [begin unlink(P), exit(P, kill) end || P <- [?config(p9, Config), ?config(vsock, Config)]],
    ok = file:delete(filename:join(Share, "swapped.txt")),
    ok = file:write_file(filename:join(Share, "swapped.txt"), <<"new">>),
    Self = self(),
    {ok, V2} = uk_vsock:start_link(fun(P) -> Self ! {to_guest, P} end),
    {ok, P2} = uk_9p:start_link(V2),
    {ok, [{564, 1000}]} = uk_9p:restore(P2, Saved),
    C2 = {V2, 1000},
    {ok, <<4:32/little, "kept">>} = rpc(C2, ?Tread, <<1:32/little, 0:64, 64:32/little>>),
    {error, ?ESTALE} = rpc(C2, ?Tread, <<2:32/little, 0:64, 64:32/little>>),
    {ok, <<>>} = rpc(C2, ?Tclunk, <<2:32/little>>),
    {ok, <<1:16/little, _:13/binary>>} = walk(C2, 0, 3, [<<"swapped.txt">>]),
    [<<"/mnt/t">>] = uk_9p:exports(P2),
    {ok, V3} = uk_vsock:start_link(fun(_) -> ok end),
    {ok, P3} = uk_9p:start_link(V3),
    ok = file:rename(Share, Share ++ ".away"),
    Missing = iolist_to_binary(filename:absname(Share)),
    {error, {share_missing, Missing}} = uk_9p:restore(P3, Saved).

%% Half a request in hand is not a state to save.
busy_session_is_not_saved(Config) ->
    {V, Port} = mount(Config, false),
    guest(V, Port, 5, <<64:32/little, ?Twalk>>),
    timer:sleep(100),
    {error, busy} = uk_9p:snapshot(?config(p9, Config)).

%%% ------------------------------------------------------------- helpers ---

share(Config) -> ?config(share, Config).

%% A host file beside the share, not in it, that only its owner can read.
outside_file(Config) ->
    Outside = filename:join(?config(root, Config), "outside"),
    ok = file:write_file(Outside, <<"host only">>),
    ok = file:change_mode(Outside, 8#600),
    Outside.

setattr(C, Fid, Valid, Mode, Size, MSec) ->
    rpc(C, ?Tsetattr, <<Fid:32/little, Valid:32/little, Mode:32/little, 0:32, 0:32,
                        Size:64/little, 0:64, 0:64, MSec:64/little, 0:64>>).

%% Connect, negotiate the version and attach to a new export of the share.
mount(Config, ReadOnly) ->
    {ok, Name} = uk_9p:add(?config(p9, Config), share(Config), ReadOnly, <<"/mnt/t">>),
    C = connect(Config, ?config(port, Config)),
    {ok, _} = attach(C, Name),
    C.

connect(Config, Port) ->
    V = ?config(vsock, Config),
    guest(V, Port, 1, <<>>),
    #{op := 2} = next(),
    {ok, <<_:32, 8:16/little, "9P2000.L">>} =
        rpc({V, Port}, ?Tversion, [<<131072:32/little>>, str(<<"9P2000.L">>)]),
    {V, Port}.

attach(C, Name) ->
    rpc(C, ?Tattach, [<<0:32/little, 16#FFFFFFFF:32/little>>, str(<<"root">>), str(Name),
                      <<0:32>>]).

walk(C, Fid, NewFid, Names) ->
    rpc(C, ?Twalk, [<<Fid:32/little, NewFid:32/little, (length(Names)):16/little>>,
                    [str(N) || N <- Names]]).

rpc({V, Port}, Type, Body) ->
    B = iolist_to_binary(Body),
    guest(V, Port, 5, <<(byte_size(B) + 7):32/little, Type, 1:16/little, B/binary>>),
    case reply(<<>>) of
        <<_:32, ?Rlerror, 1:16/little, Errno:32/little>> -> {error, Errno};
        <<_:32, R, 1:16/little, Rest/binary>> when R =:= Type + 1 -> {ok, Rest}
    end.

reply(Acc) ->
    case Acc of
        <<Size:32/little, _/binary>> when byte_size(Acc) >= Size -> Acc;
        _ ->
            case next() of
                #{op := 5, payload := P} -> reply(<<Acc/binary, P/binary>>);
                _ -> reply(Acc)
            end
    end.

next() ->
    receive
        {to_guest, <<_:64, _:64, Src:32/little, Dst:32/little, _:32, _:16, Op:16/little,
                     _:32, _:32, _:32, P/binary>>} ->
            #{src => Src, dst => Dst, op => Op, payload => P}
    after 2000 -> error(no_packet)
    end.

guest(V, Port, Op, Payload) ->
    uk_vsock:from_guest(V, <<3:64/little, 2:64/little, Port:32/little, 564:32/little,
                             (byte_size(Payload)):32/little, 1:16/little, Op:16/little,
                             0:32, (1 bsl 20):32/little, 0:32, Payload/binary>>).

str(B) -> <<(byte_size(B)):16/little, B/binary>>.

dirents(<<>>) -> [];
dirents(<<_Qid:13/binary, _Off:64, Type, Len:16/little, Name:Len/binary, Rest/binary>>) ->
    [{Name, Type} | dirents(Rest)].
