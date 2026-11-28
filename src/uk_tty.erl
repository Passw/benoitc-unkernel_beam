-module(uk_tty).
-moduledoc """
Programs in the guest, started by the guest's terminal server.

The base system runs `kwbox tty serve` from its inittab, and it listens on
vsock port 1022. A client connects, sends one OPEN frame naming the program,
its arguments, environment, user and whether it gets a pty or pipes, and
gets an OPENED frame back once the program runs. From then on frames carry
what you type, what the program writes, window sizes, signals and, at the
end, how it exited. This is the JavaScript SDK's `kwtty` client.

A session is a process; the process that opens it owns it and gets
`{unkernel_tty, Session, Event}`:

- `{output, Bytes}`, what a program on a pty writes;
- `{stdout, Bytes}` and `{stderr, Bytes}`, from a program on pipes;
- then one of `{exit, Code}`, `{signal, Number}` or `{error, Reason}`, and
  the session ends.

`exec/4` runs a program on pipes and collects all of it. `connect/3` asks
kwtty to connect to a TCP port on the guest's loopback and hands you the
vsock connection, which then carries that TCP stream byte for byte.
""".
-behaviour(gen_server).

-export([open/5, exec/4, connect/3]).
-export([write/2, resize/3, kill/1, kill/2, eof/1, close/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-export_type([session/0]).

-doc "A program running in the guest: its session process.".
-type session() :: pid().

-define(PORT, 1022).
-define(VERSION, 1).
-define(MAX_WRITE, 4096).
-define(RETRY_MS, 1000).
%% The base shell boots in about a minute and a half on the interpreter, and
%% kwtty starts after it, so the default wait for the server is long.
-define(OPEN_TIMEOUT, 300000).
-define(MAX_BUFFER, 64 bsl 20).

%% Frame types.
-define(F_OPEN, 1).
-define(F_DATA, 2).
-define(F_RESIZE, 3).
-define(F_EXIT, 4).
-define(F_ERROR, 5).
-define(F_SIGNAL, 6).
-define(F_EOF, 7).
-define(F_STDERR, 8).
-define(CRITICAL, 1).

%% OPEN options. 128 marks one the server must understand.
-define(O_TERM, 1).
-define(O_ENV, 2).
-define(O_USER, 7).
-define(O_ARG, 131).
-define(O_CWD, 132).
-define(O_PIPES, 133).
-define(O_CONNECT, 134).
-define(CRITICAL_OPT, 128).

-define(FEATURE_CONNECT, 2).

-define(SIGNALS, [<<"HUP">>, <<"INT">>, <<"QUIT">>, <<"ILL">>, <<"TRAP">>,
                  <<"ABRT">>, <<"BUS">>, <<"FPE">>, <<"KILL">>, <<"USR1">>,
                  <<"SEGV">>, <<"USR2">>, <<"PIPE">>, <<"ALRM">>, <<"TERM">>,
                  <<"CHLD">>, <<"CONT">>, <<"STOP">>, <<"TSTP">>, <<"TTIN">>,
                  <<"TTOU">>, <<"URG">>, <<"XCPU">>, <<"XFSZ">>, <<"VTALRM">>,
                  <<"PROF">>, <<"WINCH">>, <<"IO">>, <<"PWR">>, <<"SYS">>]).

-record(st, {conn, owner, mon, kind, buf = <<>>}).

%%% ------------------------------------------------------------------ api ---

-doc """
Start `File` with `Args` in the guest, on a pty (`Kind` `pty`) or on pipes
(`pipes`). `File` `undefined` on a pty is the user's login shell. The caller
owns the session. `Opts`:

- `cols` and `rows`, the pty's size, 80 by 24 unless set;
- `term`, `TERM` on a pty, `xterm-256color` unless set;
- `env`, a map of environment variables; `cwd`; `user`, a name or uid;
- `timeout`, how long to wait for the guest's kwtty, in milliseconds.
""".
-spec open(pid(), pty | pipes, unicode:chardata() | undefined, [unicode:chardata()], map()) ->
          {ok, session()} | {error, term()}.
open(Vsock, Kind, File, Args, Opts) when Kind =:= pty; Kind =:= pipes ->
    Payload = open_payload(Kind, File, Args, Opts),
    case handshake(Vsock, Payload, Opts) of
        {ok, Conn, _Opened, Rest} ->
            Owner = self(),
            {ok, S} = gen_server:start(?MODULE, {Conn, Kind, Owner, Rest}, []),
            ok = uk_vsock:controlling_process(Conn, S),
            ok = gen_server:call(S, go),
            {ok, S};
        {error, _} = E ->
            E
    end.

-doc """
Run `File` with `Args` on pipes, feed it `input`, and wait for it to end:
`{ok, #{stdout, stderr, exit_code, signal}}`, also for a non-zero exit.
`exit_code` is `undefined` when a signal ended it, and `signal` is
`undefined` when it exited. `Opts` are `open/5`'s, plus `input` and
`max_buffer`, the most bytes kept from each output (64 MiB unless set); a
program that writes more gets `SIGKILL` and the call `{error, enobufs}`.
""".
-spec exec(pid(), unicode:chardata(), [unicode:chardata()], map()) ->
          {ok, unkernel_beam:exec_result()} | {error, term()}.
exec(Vsock, File, Args, Opts) when File =/= undefined ->
    case open(Vsock, pipes, File, Args, Opts) of
        {ok, S} ->
            _ = case iolist_to_binary(maps:get(input, Opts, <<>>)) of
                    <<>> -> ok;
                    In -> write(S, In)
                end,
            _ = eof(S),
            Mon = monitor(process, S),
            R = collect(S, Mon, maps:get(max_buffer, Opts, ?MAX_BUFFER),
                        {[], 0}, {[], 0}, ok),
            demonitor(Mon, [flush]),
            R;
        {error, _} = E ->
            E
    end.

-doc """
Connect to TCP port `Port` on the guest's loopback, through kwtty, so the
guest needs no network. Answers the vsock connection, owned by the caller:
`uk_vsock:send/2`, `{vsock, Conn, Bytes}`, `uk_vsock:shutdown/1` for a
half-close. `{error, econnrefused}` when nothing listens on `Port`.
`Opts`: `timeout`, and `active` as `uk_vsock:connect/3` takes it.
""".
-spec connect(pid(), 1..65535, map()) -> {ok, uk_vsock:conn()} | {error, term()}.
connect(Vsock, Port, Opts) when is_integer(Port), Port >= 1, Port =< 65535 ->
    Payload = iolist_to_binary([<<?VERSION:16/little>>, size_bytes(0, 0),
                                opt(?O_CONNECT, <<Port:16/little>>)]),
    case handshake(Vsock, Payload, Opts) of
        {ok, Conn, #{features := F}, Rest} when F band ?FEATURE_CONNECT =/= 0 ->
            ok = uk_vsock:unrecv(Conn, Rest),
            ok = uk_vsock:setopts(Conn, [{active, maps:get(active, Opts, true)}]),
            {ok, Conn};
        {ok, Conn, _, _} ->
            _ = uk_vsock:close(Conn),
            {error, eproto};
        {error, {remote, <<"ECONNREFUSED:", _/binary>>}} ->
            {error, econnrefused};
        {error, _} = E ->
            E
    end.

-doc "Send `Bytes` to the program: what is typed on a pty, stdin on pipes.".
-spec write(session(), iodata()) -> ok | {error, closed}.
write(S, Bytes) -> call(S, {write, iolist_to_binary(Bytes)}).

-doc "Resize the pty; the program gets `SIGWINCH`.".
-spec resize(session(), non_neg_integer(), non_neg_integer()) -> ok | {error, closed}.
resize(S, Cols, Rows) -> call(S, {resize, Cols, Rows}).

-doc "`SIGHUP` on a pty, `SIGTERM` on pipes.".
-spec kill(session()) -> ok | {error, closed}.
kill(S) -> call(S, {kill, default}).

-doc "Send a signal by name: `<<\"KILL\">>`, `\"SIGINT\"`, `'TERM'`.".
-spec kill(session(), atom() | unicode:chardata()) -> ok | {error, closed}.
kill(S, Signal) -> call(S, {kill, signal_name(Signal)}).

-doc "End of file on the program's stdin, for a program on pipes.".
-spec eof(session()) -> ok | {error, closed}.
eof(S) -> call(S, eof).

-doc "Hang up and end the session.".
-spec close(session()) -> ok | {error, closed}.
close(S) -> call(S, close).

call(S, Msg) ->
    try gen_server:call(S, Msg, infinity)
    catch exit:{Why, _} when Why =:= noproc; Why =:= normal -> {error, closed}
    end.

%%% ----------------------------------------------------------- handshake ---

handshake(Vsock, Payload, Opts) ->
    Deadline = erlang:monotonic_time(millisecond) + maps:get(timeout, Opts, ?OPEN_TIMEOUT),
    case connect_retry(Vsock, Deadline) of
        {ok, Conn} ->
            Opened = case uk_vsock:send(Conn, frame(?F_OPEN, 0, Payload)) of
                         ok -> read_opened(Conn, <<>>, Deadline);
                         {error, closed} -> {error, econnreset}
                     end,
            case Opened of
                {ok, Info, Rest} -> {ok, Conn, Info, Rest};
                {error, _} = E -> _ = uk_vsock:close(Conn), E
            end;
        {error, _} = E ->
            E
    end.

%% Until kwtty listens, the guest refuses the connection; try again until
%% the deadline.
connect_retry(Vsock, Deadline) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left =< 0 ->
            {error, etimedout};
        Left ->
            case uk_vsock:connect(Vsock, ?PORT, #{timeout => Left, active => false}) of
                {ok, Conn} ->
                    {ok, Conn};
                {error, econnrefused} ->
                    receive after min(?RETRY_MS, Left) -> ok end,
                    connect_retry(Vsock, Deadline);
                {error, _} = E ->
                    E
            end
    end.

read_opened(Conn, Buf, Deadline) ->
    case frames(Buf) of
        {[{?F_OPEN, _, <<Version:16/little, Features:32/little, Pid:32/little,
                         Pts:32/little, _/binary>>} | More], Rest} ->
            case Version of
                ?VERSION ->
                    {ok, #{features => Features, pid => Pid, pts => Pts},
                     iolist_to_binary([[frame(T, F, P) || {T, F, P} <- More], Rest])};
                _ ->
                    {error, eproto}
            end;
        {[{?F_ERROR, _, Text} | _], _} ->
            {error, {remote, Text}};
        {[{T, F, _} | _], _} when T =:= ?F_OPEN; T =:= ?F_DATA; T =:= ?F_EXIT;
                                  F band ?CRITICAL =/= 0 ->
            {error, eproto};
        {[_ | More], Rest} ->
            read_opened(Conn, iolist_to_binary([[frame(T, F, P) || {T, F, P} <- More],
                                                Rest]), Deadline);
        {[], _} ->
            Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
            case uk_vsock:recv(Conn, Left) of
                {ok, Bytes} -> read_opened(Conn, <<Buf/binary, Bytes/binary>>, Deadline);
                {error, timeout} -> {error, etimedout};
                {error, closed} -> {error, econnreset}
            end
    end.

%%% ------------------------------------------------------------- session ---

init({Conn, Kind, Owner, Rest}) ->
    {ok, #st{conn = Conn, owner = Owner, mon = monitor(process, Owner),
             kind = Kind, buf = Rest}}.

handle_call(go, _From, #st{conn = Conn} = St) ->
    ok = uk_vsock:setopts(Conn, [{active, true}]),
    handle_frames(<<>>, St, {reply, ok});
handle_call({write, Bytes}, _From, #st{conn = Conn} = St) ->
    Frames = [frame(?F_DATA, 0, C) || C <- chunks(Bytes)],
    {reply, uk_vsock:send(Conn, Frames), St};
handle_call({resize, Cols, Rows}, _From, #st{conn = Conn} = St) ->
    {reply, uk_vsock:send(Conn, frame(?F_RESIZE, 0, size_bytes(Cols, Rows))), St};
handle_call({kill, default}, From, #st{kind = pty} = St) ->
    handle_call({kill, <<"HUP">>}, From, St);
handle_call({kill, default}, From, St) ->
    handle_call({kill, <<"TERM">>}, From, St);
handle_call({kill, Name}, _From, #st{conn = Conn} = St) ->
    {reply, uk_vsock:send(Conn, frame(?F_SIGNAL, ?CRITICAL, Name)), St};
handle_call(eof, _From, #st{conn = Conn} = St) ->
    {reply, uk_vsock:send(Conn, frame(?F_EOF, 0, <<>>)), St};
handle_call(close, _From, #st{conn = Conn} = St) ->
    _ = uk_vsock:close(Conn),
    {stop, normal, ok, St}.

handle_cast(_, St) ->
    {noreply, St}.

handle_info({vsock, Conn, Bytes}, #st{conn = Conn} = St) ->
    handle_frames(Bytes, St, noreply);
handle_info({vsock_closed, Conn}, #st{conn = Conn} = St) ->
    tell(St, {error, lost}),
    {stop, normal, St};
handle_info({'DOWN', Mon, process, _, _}, #st{mon = Mon, conn = Conn} = St) ->
    _ = uk_vsock:close(Conn),
    {stop, normal, St};
handle_info(_, St) ->
    {noreply, St}.

handle_frames(Bytes, #st{buf = Buf} = St0, Reply) ->
    {Frames, Rest} = frames(<<Buf/binary, Bytes/binary>>),
    case lists:foldl(fun frame_event/2, {continue, St0}, Frames) of
        {continue, St} -> answer(Reply, St#st{buf = Rest});
        {stop, St} -> _ = uk_vsock:close(St#st.conn), stop(Reply, St)
    end.

answer({reply, R}, St) -> {reply, R, St};
answer(noreply, St) -> {noreply, St}.

stop({reply, R}, St) -> {stop, normal, R, St};
stop(noreply, St) -> {stop, normal, St}.

frame_event(_, {stop, _} = Done) ->
    Done;
frame_event({?F_DATA, _, <<>>}, Acc) ->
    Acc;
frame_event({?F_DATA, _, P}, {continue, #st{kind = pty} = St}) ->
    tell(St, {output, P}), {continue, St};
frame_event({?F_DATA, _, P}, {continue, St}) ->
    tell(St, {stdout, P}), {continue, St};
frame_event({?F_STDERR, _, <<>>}, Acc) ->
    Acc;
frame_event({?F_STDERR, _, P}, {continue, St}) ->
    tell(St, {stderr, P}), {continue, St};
frame_event({?F_EXIT, _, <<0, Code, _Core, _/binary>>}, {continue, St}) ->
    tell(St, {exit, Code}), {stop, St};
frame_event({?F_EXIT, _, <<1, Signal, _Core, _/binary>>}, {continue, St}) ->
    tell(St, {signal, Signal}), {stop, St};
frame_event({?F_ERROR, _, Text}, {continue, St}) ->
    tell(St, {error, {remote, Text}}), {stop, St};
frame_event({T, F, _}, {continue, St}) when T =:= ?F_OPEN; T =:= ?F_EXIT;
                                            F band ?CRITICAL =/= 0 ->
    tell(St, {error, eproto}), {stop, St};
frame_event(_Unknown, Acc) ->
    Acc.

tell(#st{owner = Owner}, Event) -> Owner ! {unkernel_tty, self(), Event}.

%%% ---------------------------------------------------------------- exec ---

%% The session's last event comes before its 'DOWN', so a 'DOWN' here means
%% it ended without one.
collect(S, Mon, Max, Out, Err, Failure) ->
    receive
        {unkernel_tty, S, {stdout, B}} ->
            {Out1, F} = keep(S, B, Out, Max, Failure),
            collect(S, Mon, Max, Out1, Err, F);
        {unkernel_tty, S, {stderr, B}} ->
            {Err1, F} = keep(S, B, Err, Max, Failure),
            collect(S, Mon, Max, Out, Err1, F);
        {'DOWN', Mon, process, S, _} ->
            {error, lost};
        {unkernel_tty, S, {error, _} = E} ->
            E;
        {unkernel_tty, S, End} when Failure =:= ok ->
            {Code, Signal} = case End of
                                 {exit, C} -> {C, undefined};
                                 {signal, N} -> {undefined, N}
                             end,
            {ok, #{stdout => output(Out), stderr => output(Err),
                   exit_code => Code, signal => Signal}};
        {unkernel_tty, S, _End} ->
            Failure
    end.

keep(_S, _B, Acc, _Max, {error, _} = F) ->
    {Acc, F};
keep(S, B, {Bs, N}, Max, ok) when N + byte_size(B) > Max ->
    _ = kill(S, <<"KILL">>),
    {{Bs, N}, {error, enobufs}};
keep(_S, B, {Bs, N}, _Max, ok) ->
    {{[B | Bs], N + byte_size(B)}, ok}.

output({Bs, _}) -> iolist_to_binary(lists:reverse(Bs)).

%%% -------------------------------------------------------------- frames ---

frame(Type, Flags, Payload) ->
    P = iolist_to_binary(Payload),
    <<Type, Flags, (byte_size(P)):16/little, P/binary>>.

frames(Bin) -> frames(Bin, []).

frames(<<Type, Flags, Len:16/little, P:Len/binary, Rest/binary>>, Acc) ->
    frames(Rest, [{Type, Flags, P} | Acc]);
frames(Rest, Acc) ->
    {lists:reverse(Acc), Rest}.

chunks(<<>>) -> [];
chunks(<<C:?MAX_WRITE/binary, Rest/binary>>) -> [C | chunks(Rest)];
chunks(C) -> [C].

size_bytes(Cols, Rows) -> <<Rows:16/little, Cols:16/little, 0:16, 0:16>>.

opt(Tag, Value) ->
    V = iolist_to_binary(Value),
    <<Tag, (byte_size(V)):16/little, V/binary>>.

open_payload(Kind, File, Args, Opts) ->
    {Cols, Rows} = case Kind of
                       pty -> {maps:get(cols, Opts, 80), maps:get(rows, Opts, 24)};
                       pipes -> {0, 0}
                   end,
    Term = case {Kind, maps:get(term, Opts, undefined)} of
               {pty, undefined} -> [opt(?O_TERM, <<"xterm-256color">>)];
               {_, undefined} -> [];
               {_, T} -> [opt(?O_TERM, text(T))]
           end,
    Env = [opt(?O_ENV, [text(K), $=, text(V)])
           || {K, V} <- maps:to_list(maps:get(env, Opts, #{}))],
    Argv = case File of
               undefined -> [];
               _ -> [opt(?O_ARG, text(A)) || A <- [File | Args]]
           end,
    Cwd = [opt(?O_CWD, text(D)) || D <- [maps:get(cwd, Opts, undefined)], D =/= undefined],
    Pipes = [opt(?O_PIPES, <<>>) || Kind =:= pipes],
    User = user_opt(maps:get(user, Opts, undefined)),
    Payload = iolist_to_binary([<<?VERSION:16/little>>, size_bytes(Cols, Rows),
                                Term, Env, Argv, Cwd, Pipes, User]),
    byte_size(Payload) =< 65535 orelse error(badarg),
    Payload.

%% Root runs without the critical bit, so an older kwtty that does not know
%% the option still starts the program, as root.
user_opt(undefined) -> opt(?O_USER, <<>>);
user_opt(Uid) when is_integer(Uid) -> user_opt(integer_to_binary(Uid));
user_opt(User) ->
    case text(User) of
        U when U =:= <<"root">>; U =:= <<"0">>; U =:= <<>> -> opt(?O_USER, U);
        U -> opt(?O_USER bor ?CRITICAL_OPT, U)
    end.

%% Text for the guest: no NUL inside, since the guest reads C strings.
text(A) when is_atom(A) -> text(atom_to_binary(A));
text(I) when is_integer(I) -> integer_to_binary(I);
text(T) ->
    case unicode:characters_to_binary(T) of
        B when is_binary(B) ->
            binary:match(B, <<0>>) =:= nomatch orelse error(badarg),
            B;
        _ ->
            error(badarg)
    end.

signal_name(Signal) ->
    Name = case text(Signal) of
               <<"SIG", N/binary>> -> N;
               N -> N
           end,
    lists:member(Name, ?SIGNALS) orelse error(badarg),
    Name.
