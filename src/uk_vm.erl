-module(uk_vm).
-moduledoc """
One unkernel machine: the kernel's instance, and everything the host keeps
for it between calls.

The kernel runs each of its tasks on a stack of its own. Under JavaScript
that is JSPI: `wasm_switch_to` suspends one stack and resumes another. Here a
task is an Erlang process calling into the same instance, and a switch hands
control from one process to the next, so exactly one of them runs wasm at a
time. The instance's mutable state, its globals and tables, travels with the
switch: the process that parks commits it (`wasm_instance:commit_inflight/0`)
and the one that resumes reads it back (`wasm_instance:refresh_inflight/0`),
which is how erlang_wasm runs cooperative component threads.

This process builds the instance and owns it, so a task process may stop
without taking the machine down. It never calls into wasm itself: it holds
what more than one task process needs, the console input, the files the WASI
host offers, the packets queued for the guest's vsock device, which process
each parked task is waiting in, and the idle task to wake when input or a
packet arrives. It starts the console (`uk_console`) and the host's end of
vsock (`uk_vsock`), and they stop with it.

One machine runs per node: the process is registered as `uk_vm`.
""".
-behaviour(gen_server).

-export([start_link/1, stop/1]).
-export([input/1, input/2, console_size/3, console/1, vsock/1, ninep/1]).
-export([switch/5, idle/1, unidle/1, read_stdin/1, stdin_queued/0,
         take_irqs/0, open/1, read_file/2, close/1, file_size/1,
         halt/1, stderr/1, info/0]).
-export([vsock_init/2, vsock_rx_len/0, vsock_recv/0, vsock_deliver/2]).
-export([net_rx_len/0, net_recv/0, net_deliver/2]).
-export([snapshot/3, snapshot_point/0, snapshot_taken/3, snapshot_failed/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-include_lib("wasm/include/wasm.hrl").

%% Bits of the kernel's IRQ word, as the JavaScript host sets them.
-define(IRQ_CONSOLE, 2).
-define(IRQ_NET, (1 bsl 2)).
-define(IRQ_VSOCK, (1 bsl 6)).
%% Park every task and call `wasm_snapshot_point'; with it, sync and drop
%% the file caches first.
-define(IRQ_SNAPSHOT, (1 bsl 8)).
-define(IRQ_DROP_CACHES, (1 bsl 11)).
-define(SNAPSHOT_TIMEOUT, 60000).
-define(SNAPSHOT_RETRY, 100).
-define(ENODEV, -19).
-define(PAGE, 4096).

%% The options that make the machine, which a snapshot records and a
%% restore takes back; the others (`console', `output', `owner', `compile',
%% `module') are the host's and may differ.
-define(MACHINE_KEYS, [memory_mib, vsock, net, cmdline, distro, disks, data]).

%% `snapshot': the snapshot asked for and not answered yet. `vsock_dev': what
%% the guest's vsock driver told the host when it started, which a restored
%% kernel does not tell again.
-record(st, {inst, irq_addr, input = <<>>, waiter, files = #{}, next_fd = 4,
             initrd = <<>>, tasks = #{}, task_pids = #{}, cols = 80, rows = 24,
             console, owner, stderr = <<>>, t0, shared,
             vsock, vsock_rx = queue:new(), ninep, block,
             net, net_rx = queue:new(),
             kernel, machine, resumable = false, snapshot, vsock_dev}).

%% The guest's MAC, the SDK's.
-define(MAC, <<16#52, 16#54, 0, 16#12, 16#34, 16#56>>).

%%% ------------------------------------------------------------------ api ---

-doc """
Boot a machine. `Opts`: `console`, `uk_console`'s mode (`none` unless set);
`output`, a pid subscribed to the console from the start; `owner`, told
`{unkernel_exit, Vm, Code, Reason}` when the kernel stops; `memory_mib`,
guest memory, 512 with a distro and 128 without unless set; `cmdline`,
extra kernel arguments after the bundled ones; `vsock`, `false` to leave the
device out; `compile`, `true` to let erlang_wasm's compiled tier translate
the hottest functions to BEAM code; `distro`, `disks` and `data`, the disks,
and `net`, the network (`unkernel_beam:boot/1`).
""".
start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, [{timeout, infinity}]).

stop(Vm) -> gen_server:stop(Vm).

-doc "Bytes typed at the console.".
input(Bytes) -> input(?MODULE, Bytes).
input(Vm, Bytes) -> gen_server:cast(Vm, {input, Bytes}).

console_size(Vm, Cols, Rows) -> gen_server:cast(Vm, {size, Cols, Rows}).

-doc "The console process, to subscribe to.".
console(Vm) -> gen_server:call(Vm, console).

-doc "The host's end of vsock, or `undefined` when the device is left out.".
vsock(Vm) -> gen_server:call(Vm, vsock).

-doc "The 9p server (`uk_9p`), or `undefined` without vsock.".
ninep(Vm) -> gen_server:call(Vm, ninep).

-doc """
Save the machine to `File` (`unkernel_beam:snapshot/3`). The kernel parks
every task, and the host copies the guest's memory at that point.
""".
snapshot(Vm, File, Opts) ->
    Deadline = case maps:get(timeout, Opts, ?SNAPSHOT_TIMEOUT) of
                   infinity -> infinity;
                   Ms -> erlang:monotonic_time(millisecond) + Ms
               end,
    snapshot_until(Vm, File, Opts, Deadline).

%% A refusal that says to try again, packets on their way to the guest or a
%% task that did not park in time, is tried again until the time runs out.
snapshot_until(Vm, File, Opts, Deadline) ->
    Ref = monitor(process, Vm),
    R = gen_server:call(Vm, {snapshot, File, Opts#{timeout => left(Deadline)}}, infinity),
    case {R, maps:get(stop, Opts, false)} of
        %% With `stop', the answer comes once the machine is gone.
        {ok, true} ->
            receive {'DOWN', Ref, process, _, _} -> ok end,
            R;
        {{error, {Why, _}}, _} when Why =:= busy; Why =:= not_parked ->
            demonitor(Ref, [flush]),
            case left(Deadline) of
                T when T =:= infinity; T > ?SNAPSHOT_RETRY ->
                    timer:sleep(?SNAPSHOT_RETRY),
                    snapshot_until(Vm, File, Opts, Deadline);
                _ ->
                    R
            end;
        _ ->
            demonitor(Ref, [flush]),
            R
    end.

left(infinity) -> infinity;
left(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).


%% The calls below are made from task processes, inside host functions.

switch(Prev, Next, IsNew, PrevDead, Self) ->
    gen_server:call(?MODULE, {switch, Prev, Next, IsNew, PrevDead, Self}, infinity).

idle(Self) -> gen_server:call(?MODULE, {idle, Self}, infinity).
unidle(Self) -> gen_server:call(?MODULE, {unidle, Self}, infinity).
read_stdin(Want) -> gen_server:call(?MODULE, {read_stdin, Want}, infinity).
open(Name) -> gen_server:call(?MODULE, {open, Name}, infinity).
read_file(Fd, Want) -> gen_server:call(?MODULE, {read_file, Fd, Want}, infinity).
close(Fd) -> gen_server:call(?MODULE, {close, Fd}, infinity).
file_size(Fd) -> gen_server:call(?MODULE, {file_size, Fd}, infinity).
halt(Code) -> gen_server:cast(?MODULE, {halt, Code}).
stderr(Bytes) -> gen_server:cast(?MODULE, {stderr, Bytes}).
info() -> gen_server:call(?MODULE, info).

%% The vsock device: the guest's driver comes up, and reads the packets the
%% host's end queued for it, one at a time.
vsock_init(Cid, RxMax) -> gen_server:call(?MODULE, {vsock_init, Cid, RxMax}, infinity).
vsock_rx_len() -> gen_server:call(?MODULE, vsock_rx_len, infinity).
vsock_recv() -> gen_server:call(?MODULE, vsock_recv, infinity).

-doc "Queue a packet for the guest and raise the vsock interrupt.".
vsock_deliver(Vm, Packet) -> gen_server:cast(Vm, {vsock_deliver, Packet}).

%% The network device: the guest reads the frames the stack queued for it,
%% one at a time.
net_rx_len() -> gen_server:call(?MODULE, net_rx_len, infinity).
net_recv() -> gen_server:call(?MODULE, net_recv, infinity).

-doc "Queue a frame for the guest and raise the network interrupt.".
net_deliver(Vm, Frame) -> gen_server:cast(Vm, {net_deliver, Frame}).

%% The snapshot point, every task parked: whether a snapshot is wanted, and
%% then the memory the task copied, or why the kernel could not park.
snapshot_point() -> gen_server:call(?MODULE, snapshot_point, infinity).
snapshot_taken(Bytes, Pages, MonotonicNs) ->
    gen_server:call(?MODULE, {snapshot_taken, Bytes, Pages, MonotonicNs}, infinity).
snapshot_failed(Errno, Blocker) -> gen_server:cast(?MODULE, {snapshot_failed, Errno, Blocker}).

%% Read without a message: the shared counters, which a task asks on every
%% clock read.
stdin_queued() -> atomics:get(shared(), 1).
take_irqs() -> atomics:exchange(shared(), 2, 0).

shared() -> persistent_term:get({?MODULE, shared}).

%%% ------------------------------------------------------------- callbacks ---

init(Opts) ->
    process_flag(trap_exit, true),
    try
        start(Opts)
    catch
        throw:{stop, Why} ->
            _ = persistent_term:erase({?MODULE, shared}),
            {stop, Why}
    end.

start(Opts) ->
    Shared = atomics:new(2, [{signed, false}]),
    persistent_term:put({?MODULE, shared}, Shared),
    Restore = restore_file(Opts),
    Default = filename:join(code:priv_dir(unkernel_beam), "unkernel.wasm"),
    Path = maps:get(module, Opts, Default),
    %% The kernel's compiled code built ahead of time (`make unit') loads
    %% while this process reads and instantiates the kernel, and `_start'
    %% waits for it. Only for the kernel the unit was built from; a miss, such
    %% as no unit file, boots interpreted.
    Preload = case Path =:= Default of
                  true -> start_preload(Default ++ ".unit");
                  false -> none
              end,
    {ok, Bin} = file:read_file(Path),
    %% Named by the hash of its bytes, which is what the unit is built for, so
    %% the kernel's tasks find it.
    Kernel = crypto:hash(sha256, Bin),
    {ok, Mod} = wasm:compile(Bin, #{identity => {sha256, Kernel}}),
    Machine = machine(Opts, Restore, Kernel),
    Initrd = custom(Mod, <<"unkernel.initrd">>),
    Cmdline = string:trim(<<(custom(Mod, <<"unkernel.cmdline">>))/binary, " ",
                            (maps:get(cmdline, Machine))/binary>>),
    ok = check_disks(Machine, Restore),
    Disks = start_disks(Machine, Mod),
    MiB = maps:get(memory_mib, Machine),
    {ok, Mem} = wasm_memory:new(MiB * 16, MiB * 16),
    %% A restored guest's monotonic clock goes on from where it was saved.
    T0 = erlang:monotonic_time(nanosecond) - case Restore of
                                                 none -> 0;
                                                 {_, #{monotonic_ns := Ns}} -> Ns
                                             end,
    put(uk_t0, T0),
    Imports = uk_host:imports(Mod, #{args => [<<"vmlinux">>, Cmdline], t0 => T0}),
    Tier = case maps:get(compile, Opts, true) of
               true -> #{compile => true};
               false -> #{}
           end,
    {ok, Inst} = wasm:instantiate(Mod, Imports#{{<<"env">>, <<"memory">>} => Mem},
                                  maps:merge(limits(), Tier)),
    Unit = await_preload(Preload),
    IrqAddr = global(Inst, <<"wasm_host_irqs">>),
    ok = restore_memory(Inst, Restore),
    Owner = maps:get(owner, Opts),
    {ok, Console} = uk_console:start_link(maps:get(console, Opts, none),
                                          #{owner => Owner, vm => self(),
                                            output => maps:get(output, Opts, undefined)}),
    Vm = self(),
    Vsock = case maps:get(vsock, Machine) of
                true ->
                    {ok, V} = uk_vsock:start_link(fun(P) -> vsock_deliver(Vm, P) end),
                    V;
                false ->
                    undefined
            end,
    VsockDev = case Restore of
                   {_, #{vsock := {Cid, RxMax}}} when Vsock =/= undefined ->
                       uk_vsock:device_ready(Vsock, Cid, RxMax),
                       {Cid, RxMax};
                   _ ->
                       undefined
               end,
    Ninep = case Vsock of
                undefined -> undefined;
                _ -> {ok, P9} = uk_9p:start_link(Vsock), P9
            end,
    %% The shares, served again before the kernel runs, on the connections
    %% the restored guest keeps.
    Keep = case Restore of
               {File, #{ninep := #{} = Saved}} when Ninep =/= undefined ->
                   case uk_9p:restore(Ninep, Saved) of
                       {ok, K} -> K;
                       {error, Why} -> throw({stop, {restore, File, Why}})
                   end;
               _ ->
                   []
           end,
    Net = case maps:get(net, Machine) of
              false ->
                  undefined;
              NetOpts ->
                  NO = maps:merge(case NetOpts of true -> #{}; #{} -> NetOpts end,
                                  #{mac => ?MAC}),
                  {ok, N} = uk_net:start_link(fun(F) -> net_deliver(Vm, F) end, NO),
                  N
          end,
    uk_console:write(Console, banner(Inst, MiB, Cmdline, byte_size(Initrd), Unit, Disks,
                                     Restore)),
    %% The terminal this node runs in, when it is one; 80 by 24 otherwise.
    {Cols, Rows} = case {io:columns(), io:rows()} of
                       {{ok, C}, {ok, R}} -> {C, R};
                       _ -> {80, 24}
                   end,
    Input = case Restore of
                none -> <<>>;
                {_, #{input := In}} -> In
            end,
    atomics:put(Shared, 1, byte_size(Input)),
    ok = restore_irqs(Inst, IrqAddr, Restore, {Cols, Rows}, Input),
    St = #st{inst = Inst, irq_addr = IrqAddr, initrd = Initrd,
             console = Console, owner = Owner, t0 = T0,
             shared = Shared, cols = Cols, rows = Rows, vsock = Vsock,
             ninep = Ninep, block = case Disks of {B, _} -> B; none -> undefined end,
             net = Net, input = Input, kernel = Kernel, machine = Machine,
             resumable = has_export(Mod, <<"kw_resume">>), vsock_dev = VsockDev},
    persistent_term:put({?MODULE, context}, #{inst => Inst, irq_addr => IrqAddr,
                                               console => Console, t0 => T0,
                                               vsock => Vsock, disks => Disks,
                                               net => Net, mac => ?MAC,
                                               vsock_keep => Keep}),
    %% A restored kernel enters at `kw_resume': its idle task, on a fresh
    %% stack, resumes the parked tasks, each on a fresh stack too.
    Entry = case Restore of
                none -> <<"_start">>;
                _ -> <<"kw_resume">>
            end,
    {_, St1} = spawn_task(St, Entry, []),
    {ok, St1}.

handle_call({switch, Prev, Next, IsNew, PrevDead, Self}, _From, St0) ->
    St1 = case PrevDead of
              true -> St0;
              false -> park(Prev, Self, St0)
          end,
    St2 = case IsNew of
              true ->
                  {_, St} = spawn_task(drop_stack(Next, St1), <<"ret_from_fork">>,
                                       [Prev, Next]),
                  St;
              false ->
                  resume(Next, Prev, St1)
          end,
    case PrevDead of
        %% A dead task's stack is never resumed. Its process waits in the
        %% host call and is killed outright, so nothing on its way out can
        %% write the instance's state over the live task's.
        true -> exit(Self, kill), {reply, ok, St2};
        false -> {reply, ok, St2}
    end;
handle_call({idle, Self}, _From, #st{input = In, shared = Sh} = St) ->
    %% Input, or an interrupt raised since the idle task last took them:
    %% nothing to wait for.
    case byte_size(In) > 0 orelse atomics:get(Sh, 2) =/= 0 of
        true -> {reply, ready, St#st{waiter = undefined}};
        false -> {reply, wait, St#st{waiter = Self}}
    end;
handle_call({unidle, Self}, _From, #st{waiter = Self} = St) ->
    {reply, ok, St#st{waiter = undefined}};
handle_call({unidle, _}, _From, St) ->
    {reply, ok, St};
handle_call({read_stdin, Want}, _From, #st{input = In, shared = Sh} = St) ->
    N = min(Want, byte_size(In)),
    <<Got:N/binary, Rest/binary>> = In,
    atomics:put(Sh, 1, byte_size(Rest)),
    {reply, Got, St#st{input = Rest}};
handle_call({open, <<"initrd">>}, _From, #st{files = Fs, next_fd = Fd} = St) ->
    {reply, {ok, Fd}, St#st{files = Fs#{Fd => 0}, next_fd = Fd + 1}};
handle_call({open, _}, _From, St) ->
    {reply, {error, noent}, St};
handle_call({read_file, Fd, Want}, _From, #st{files = Fs, initrd = I} = St) ->
    case maps:find(Fd, Fs) of
        {ok, Pos} ->
            N = max(0, min(Want, byte_size(I) - Pos)),
            {reply, {ok, binary:part(I, Pos, N)}, St#st{files = Fs#{Fd := Pos + N}}};
        error ->
            {reply, {error, badf}, St}
    end;
handle_call({file_size, Fd}, _From, #st{files = Fs, initrd = I} = St) ->
    case maps:is_key(Fd, Fs) of
        true -> {reply, {ok, byte_size(I)}, St};
        false -> {reply, {error, badf}, St}
    end;
handle_call({close, Fd}, _From, #st{files = Fs} = St) ->
    case maps:is_key(Fd, Fs) of
        true -> {reply, ok, St#st{files = maps:remove(Fd, Fs)}};
        false -> {reply, {error, badf}, St}
    end;
handle_call({vsock_init, _, _}, _From, #st{vsock = undefined} = St) ->
    {reply, ?ENODEV, St};
handle_call({vsock_init, Cid, RxMax}, _From, #st{vsock = V} = St) ->
    uk_vsock:device_ready(V, Cid, RxMax),
    {reply, 0, St#st{vsock_dev = {Cid, RxMax}}};
handle_call(vsock_rx_len, _From, #st{vsock_rx = Q} = St) ->
    case queue:peek(Q) of
        {value, P} -> {reply, byte_size(P), St};
        empty -> {reply, 0, St}
    end;
handle_call(vsock_recv, _From, #st{vsock_rx = Q} = St) ->
    case queue:out(Q) of
        {{value, P}, Q1} -> {reply, P, St#st{vsock_rx = Q1}};
        {empty, _} -> {reply, none, St}
    end;
handle_call(net_rx_len, _From, #st{net_rx = Q} = St) ->
    case queue:peek(Q) of
        {value, F} -> {reply, byte_size(F), St};
        empty -> {reply, 0, St}
    end;
handle_call(net_recv, _From, #st{net_rx = Q} = St) ->
    case queue:out(Q) of
        {{value, F}, Q1} -> {reply, F, St#st{net_rx = Q1}};
        {empty, _} -> {reply, none, St}
    end;
handle_call(console, _From, St) ->
    {reply, St#st.console, St};
handle_call(vsock, _From, St) ->
    {reply, St#st.vsock, St};
handle_call(ninep, _From, St) ->
    {reply, St#st.ninep, St};
handle_call({snapshot, File, Opts}, From, St) ->
    case snapshot_refusal(St) of
        none ->
            Stop = maps:get(stop, Opts, false),
            Bits = ?IRQ_SNAPSHOT bor case maps:get(drop_caches, Opts, Stop) of
                                         true -> ?IRQ_DROP_CACHES;
                                         false -> 0
                                     end,
            Ref = make_ref(),
            Timer = case maps:get(timeout, Opts, ?SNAPSHOT_TIMEOUT) of
                        infinity -> undefined;
                        Ms -> erlang:send_after(Ms, self(), {snapshot_timeout, Ref})
                    end,
            raise(Bits, St),
            {noreply, wake(St#st{snapshot = #{from => From, file => File, stop => Stop,
                                              ref => Ref, timer => Timer}})};
        Why ->
            {reply, {error, Why}, St}
    end;
%% Every task is parked and nothing runs: the shares' sessions are saved and
%% the disks sealed now, before the task copies the memory. A packet queued
%% for the guest would be lost with the host's end of its device, and so
%% would a 9p request in hand: the snapshot is refused then, and the kernel
%% resumes everything.
handle_call(snapshot_point, _From, #st{snapshot = undefined} = St) ->
    {reply, busy, St};
handle_call(snapshot_point, _From, #st{snapshot = S, net_rx = NQ, vsock_rx = VQ} = St) ->
    case [network_frames || not queue:is_empty(NQ)] ++ [vsock_packets || not queue:is_empty(VQ)] of
        [] ->
            case ninep_snapshot(St) of
                busy ->
                    {reply, busy, finish_snapshot({error, {busy, [shares]}}, St)};
                Ninep ->
                    case seal(St) of
                        {ok, Ids} ->
                            {reply, {ok, maps:get(stop, S)},
                             St#st{snapshot = S#{disks => Ids, ninep => Ninep}}};
                        {error, Why} ->
                            {reply, busy, finish_snapshot({error, {disk, Why}}, St)}
                    end
            end;
        Queued ->
            {reply, busy, finish_snapshot({error, {busy, Queued}}, St)}
    end;
handle_call({snapshot_taken, Bytes, Pages, Ns}, _From,
            #st{snapshot = #{file := File, stop := Stop, disks := Ids}} = St) ->
    Snap = #{version => 1, kernel => St#st.kernel, memory_bytes => Bytes,
             monotonic_ns => Ns, console => {St#st.cols, St#st.rows},
             input => St#st.input, vsock => St#st.vsock_dev,
             machine => St#st.machine, disks => Ids, pages => Pages,
             ninep => maps:get(ninep, St#st.snapshot)},
    case Stop of
        %% Nothing runs after the copy: the task waits for good, and the
        %% machine stops once the file is written. Should that fail, it goes
        %% on as after a snapshot without `stop'.
        true ->
            case uk_snapshot:save(Snap, File) of
                ok -> {stop, normal, stop, finish_snapshot(ok, St)};
                {error, _} = E -> {reply, continue, finish_snapshot(E, St)}
            end;
        false ->
            #{from := From, timer := Timer} = St#st.snapshot,
            cancel(Timer),
            _ = spawn(fun() -> gen_server:reply(From, uk_snapshot:save(Snap, File)) end),
            {reply, continue, St#st{snapshot = undefined}}
    end;
handle_call({snapshot_taken, _, _, _}, _From, St) ->
    {reply, continue, St};
handle_call(info, _From, St) ->
    {reply, #{tasks => map_size(St#st.task_pids), parked => map_size(St#st.tasks),
              input => byte_size(St#st.input), cols => St#st.cols,
              rows => St#st.rows}, St}.

handle_cast({input, Bytes}, #st{input = In, shared = Sh} = St) ->
    In1 = <<In/binary, Bytes/binary>>,
    atomics:put(Sh, 1, byte_size(In1)),
    raise(?IRQ_CONSOLE, St),
    {noreply, wake(St#st{input = In1})};
handle_cast({vsock_deliver, Packet}, #st{vsock_rx = Q} = St) ->
    raise(?IRQ_VSOCK, St),
    {noreply, wake(St#st{vsock_rx = queue:in(Packet, Q)})};
handle_cast({net_deliver, Frame}, #st{net_rx = Q} = St) ->
    raise(?IRQ_NET, St),
    {noreply, wake(St#st{net_rx = queue:in(Frame, Q)})};
handle_cast({size, Cols, Rows}, St) ->
    raise(?IRQ_CONSOLE, St),
    {noreply, wake(St#st{cols = Cols, rows = Rows})};
handle_cast({stderr, Bytes}, #st{stderr = E} = St) ->
    All = <<E/binary, Bytes/binary>>,
    Keep = binary:part(All, max(0, byte_size(All) - 4096), min(4096, byte_size(All))),
    {noreply, St#st{stderr = Keep}};
handle_cast({snapshot_failed, Errno, Blocker}, #st{snapshot = #{}} = St) ->
    Why = case Blocker of
              <<"-">> -> {errno, Errno};
              <<>> -> {errno, Errno};
              _ -> {not_parked, Blocker}
          end,
    {noreply, finish_snapshot({error, Why}, St)};
handle_cast({snapshot_failed, _, _}, St) ->
    {noreply, St};
handle_cast({halt, Code}, #st{owner = Owner, stderr = E} = St) ->
    Reason = case Code of
                 253 -> {panic, string:trim(E)};
                 _ -> halt
             end,
    Owner ! {unkernel_exit, self(), Code, Reason},
    {stop, normal, St}.

%% A task process that ends on its own has either trapped or, for `_start'
%% and `ret_from_fork', returned, which the kernel never does.
handle_info({'EXIT', Pid, Why}, #st{task_pids = Ps, owner = Owner} = St) ->
    case maps:take(Pid, Ps) of
        {Entry, Ps1} when Why =/= killed ->
            Owner ! {unkernel_exit, self(), 254, {task_ended, Entry, Why}},
            {stop, normal, St#st{task_pids = Ps1}};
        {_, Ps1} ->
            {noreply, St#st{task_pids = Ps1}};
        error ->
            {noreply, St}
    end;
handle_info({snapshot_timeout, Ref}, #st{snapshot = #{ref := Ref} = S} = St) ->
    {noreply, finish_snapshot({error, timeout}, St#st{snapshot = S#{timer => undefined}})};
handle_info(_Msg, St) ->
    {noreply, St}.

%% The tasks are linked to this process but do not stop with it on their
%% own: a stop is normal, and a parked task waits for a message forever.
terminate(_Why, #st{task_pids = Ps, console = Console, vsock = Vsock, ninep = P9,
                    block = Block, net = Net}) ->
    _ = [exit(P, kill) || P <- maps:keys(Ps)],
    _ = [exit(P, kill) || P <- [P9, Console, Vsock, Block, Net], is_pid(P)],
    _ = persistent_term:erase({?MODULE, context}),
    _ = persistent_term:erase({?MODULE, shared}),
    ok.

%%% -------------------------------------------------------------- helpers ---

%% The task takes the instance from `persistent_term', which hands out a
%% reference and never a copy. Captured in the closure instead, the whole
%% instance, every lowered function body of the kernel, was copied onto each
%% task's heap without its sharing (about 420 MiB a task), and every full
%% collection of the task copied it again: three quarters of the boot was
%% spent collecting.
%%
%% The interpreter allocates about 1.2 GB a second, and a task keeps the
%% function bodies it lowered in its dictionary, on its heap, so a small
%% heap is collected hundreds of times a second and its full collections
%% copy those bodies. A 32 MiB floor took the boot to the prompt from 96 s
%% to 35-40 s for about 1 GB more; 128 MiB gave 30 s for 4.5 GB more.
-define(TASK_HEAP_WORDS, (4 * 1024 * 1024)).

spawn_task(#st{task_pids = Ps} = St, Entry, Args) ->
    Pid = spawn_opt(fun() -> run_task(Entry, Args) end,
                    [link, {min_heap_size, ?TASK_HEAP_WORDS}]),
    {Pid, St#st{task_pids = Ps#{Pid => {Entry, Args}}}}.

run_task(Entry, Args) ->
    #{inst := Inst} = persistent_term:get({?MODULE, context}),
    exit({returned, wasm:call(Inst, Entry, Args, limits())}).

park(Task, Pid, #st{tasks = Ts} = St) -> St#st{tasks = Ts#{Task => Pid}}.

%% A parked task can be started again on a fresh stack: after a park cycle
%% (`/proc/kwpark', the base of snapshots) the kernel resumes every task
%% that way. Its old stack never runs again, so the process waiting in it
%% goes, unlinked first, since it ends by our hand and not on its own.
drop_stack(Task, #st{tasks = Ts, task_pids = Ps} = St) ->
    case maps:take(Task, Ts) of
        {Pid, Ts1} ->
            unlink(Pid),
            exit(Pid, kill),
            St#st{tasks = Ts1, task_pids = maps:remove(Pid, Ps)};
        error ->
            St
    end.

resume(Next, Prev, #st{tasks = Ts, owner = Owner} = St) ->
    case maps:take(Next, Ts) of
        {Pid, Ts1} -> Pid ! {uk_resume, Prev}, St#st{tasks = Ts1};
        error -> Owner ! {unkernel_exit, self(), 254, {unknown_task, Next}}, St
    end.

wake(#st{waiter = undefined} = St) -> St;
wake(#st{waiter = W} = St) -> W ! uk_wake, St#st{waiter = undefined}.

%% The bits are applied by the task that runs next, inside one of its host
%% calls: only one task runs wasm at a time, so nothing else can be writing
%% the IRQ word then.
raise(Bit, #st{shared = Sh}) ->
    or_bits(Sh, Bit).

or_bits(Sh, Bit) ->
    Old = atomics:get(Sh, 2),
    case atomics:compare_exchange(Sh, 2, Old, Old bor Bit) of
        ok -> ok;
        _ -> or_bits(Sh, Bit)
    end.

%% Loading the unit takes about 3 s, nearly all of it the emulator
%% translating the code, and that step does not yield: any module load waits
%% for all of it, as does a process queued behind it on its scheduler. So the
%% modules the rest of init/1 calls are loaded first, and the load runs in a
%% process of its own, which holds the unit for as long as this one lives.
start_preload(File) ->
    _ = code:ensure_modules_loaded(
          [string, unicode_util |
           lists:append([Ms || App <- [wasm, unkernel_beam],
                               {ok, Ms} <- [application:get_key(App, modules)]])]),
    Vm = self(),
    spawn_monitor(fun() ->
                          Down = monitor(process, Vm),
                          Vm ! {self(), preloaded, wasm:preload(File)},
                          receive {'DOWN', Down, process, Vm, _} -> ok end
                  end).

await_preload(none) ->
    {miss, other_module};
await_preload({Pid, Ref}) ->
    receive
        {Pid, preloaded, Unit} -> demonitor(Ref, [flush]), Unit;
        {'DOWN', Ref, process, Pid, _} -> {miss, preload_died}
    end.

%% The disks, numbered in the order the SDK attaches them: the distro, then
%% the caller's own, then the data disk, made from the kernel's template the
%% first time. The kernel probes them once, from `_start', so they are open
%% before it runs. `none' without any.
start_disks(Machine, Mod) ->
    Specs = disk_specs(Machine),
    _ = [data_disk(P, Mod) || #{data := P} <- [Machine], P =/= none],
    case Specs of
        [] ->
            none;
        _ ->
            case uk_block:start_link(Specs) of
                {ok, Pid} -> {Pid, list_to_tuple(uk_block:table(Pid))};
                {error, Why} -> throw({stop, Why})
            end
    end.

disk_specs(#{distro := D, disks := Disks, data := Data}) ->
    [#{path => distro_path(D), read_only => true, distro => true} || D =/= none]
        ++ Disks
        ++ [#{path => Data, read_only => false} || Data =/= none].

%% A distro by name is an image `make alpine' or `make debian' fetched.
distro_path({name, Name}) ->
    filename:join(code:priv_dir(unkernel_beam), <<Name/binary, ".erofs">>);
distro_path({path, Path}) ->
    Path.

disk_spec(#{path := Path} = D) -> #{path => absolute(Path), read_only => maps:get(read_only, D, false)};
disk_spec(Path) -> #{path => absolute(Path), read_only => false}.

data_disk(Path, Mod) ->
    case uk_block:data_disk(Path, custom(Mod, <<"unkernel.datadisk">>)) of
        ok -> ok;
        {error, Why} -> throw({stop, {data, Path, Why}})
    end.

%%% ------------------------------------------------------------ snapshots ---

snapshot_refusal(#st{snapshot = #{}}) ->
    in_progress;
snapshot_refusal(#st{resumable = false}) ->
    kernel_cannot_resume;
snapshot_refusal(_) ->
    none.

ninep_snapshot(#st{ninep = undefined}) ->
    none;
ninep_snapshot(#st{ninep = P9}) ->
    case uk_9p:snapshot(P9) of
        {ok, N} -> N;
        {error, busy} -> busy
    end.

seal(#st{block = undefined}) -> {ok, []};
seal(#st{block = B}) -> uk_block:seal(B).

finish_snapshot(Result, #st{snapshot = #{from := From, timer := Timer}} = St) ->
    cancel(Timer),
    gen_server:reply(From, Result),
    St#st{snapshot = undefined}.

cancel(undefined) -> ok;
cancel(Timer) -> _ = erlang:cancel_timer(Timer), ok.

restore_file(Opts) ->
    case maps:find(restore, Opts) of
        error ->
            none;
        {ok, File} ->
            case uk_snapshot:load(File) of
                {ok, Snap} -> {File, Snap};
                {error, Why} -> throw({stop, {restore, File, Why}})
            end
    end.

%% The machine's own options, as a snapshot records them: every path
%% absolute, the distro by name or by path, the defaults filled in. A
%% restore takes the saved ones; an option given beside `restore' must say
%% the same.
machine(Opts, none, _Kernel) ->
    Given = given(Opts),
    maps:merge(#{memory_mib => case maps:get(distro, Given, none) of
                                   none -> 128;
                                   _ -> 512
                               end,
                 vsock => true, net => false, cmdline => <<>>, distro => none,
                 disks => [], data => none},
               Given);
machine(Opts, {File, #{kernel := Saved, machine := M, memory_bytes := Bytes}}, Kernel) ->
    Saved =:= Kernel orelse throw({stop, {restore, File, another_kernel}}),
    Bytes =:= maps:get(memory_mib, M) bsl 20 orelse throw({stop, {restore, File, corrupt}}),
    case [K || {K, V} <- maps:to_list(given(Opts)), maps:get(K, M) =/= V] of
        [] -> M;
        Keys -> throw({stop, {restore, File, {differs, lists:sort(Keys)}}})
    end.

given(Opts) ->
    maps:from_list([{K, machine_value(K, V)} || K := V <- maps:with(?MACHINE_KEYS, Opts)]).

machine_value(distro, undefined) -> none;
machine_value(distro, none) -> none;
machine_value(distro, Name) when is_atom(Name) -> {name, atom_to_binary(Name)};
machine_value(distro, Path) -> {path, absolute(Path)};
machine_value(disks, Disks) -> [disk_spec(D) || D <- Disks];
machine_value(data, undefined) -> none;
machine_value(data, none) -> none;
machine_value(data, Path) -> absolute(Path);
machine_value(net, #{} = Net) -> maps:with([host_loopback], Net);
machine_value(cmdline, Cmdline) -> iolist_to_binary(Cmdline);
machine_value(_, V) -> V.

absolute(Path) -> unicode:characters_to_binary(filename:absname(Path)).

has_export(#module{exports = Es}, Name) ->
    lists:keymember(Name, #export.name, Es).

%% A disk the snapshot knew must be as it was: nothing wrote it since.
check_disks(_Machine, none) ->
    ok;
check_disks(Machine, {File, #{disks := Saved}}) ->
    Specs = disk_specs(Machine),
    length(Specs) =:= length(Saved) orelse throw({stop, {restore, File, corrupt}}),
    _ = [throw({stop, {restore, File, {disk_changed, P}}})
         || {#{path := P} = S, Id} <- lists:zip(Specs, Saved), uk_block:identity(S) =/= Id],
    ok.

%% The snapshot's pages over a fresh instance's memory. Below `_end' the
%% instance holds the kernel image its data segments wrote, which the guest
%% may have freed and reused since: every page there that the snapshot left
%% out, a free page, is cleared. Above it, a fresh memory is zero already.
restore_memory(_Inst, none) ->
    ok;
restore_memory(Inst, {_, #{pages := Pages}}) ->
    _ = [ok = wasm:write_memory(Inst, Off, Bin) || {Off, Bin} <- Pages],
    End = (global(Inst, <<"_end">>) + ?PAGE - 1) band bnot (?PAGE - 1),
    _ = [zero(Inst, A, B) || {A, B} <- gaps(Pages, 0, End)],
    ok.

gaps([{Off, Bin} | Rest], From, End) when From < End ->
    [{From, min(Off, End)} || Off > From] ++ gaps(Rest, Off + byte_size(Bin), End);
gaps(_, From, End) when From < End ->
    [{From, End}];
gaps(_, _, _) ->
    [].

zero(Inst, A, B) when A < B ->
    N = min(B - A, 1 bsl 20),
    ok = wasm:write_memory(Inst, A, <<0:(N * 8)>>),
    zero(Inst, A + N, B);
zero(_, _, _) ->
    ok.

%% What the kernel had raised before the snapshot is gone; console input
%% waiting, or a console of another size, is news for the restored one.
restore_irqs(_Inst, _Addr, none, _Size, _Input) ->
    ok;
restore_irqs(Inst, Addr, {_, #{console := Saved}}, Size, Input) ->
    Bits = case Saved =:= Size andalso Input =:= <<>> of
               true -> 0;
               false -> ?IRQ_CONSOLE
           end,
    wasm:write_memory(Inst, Addr, <<Bits:32/little>>).

restored_line(none) -> [];
restored_line({File, _}) -> io_lib:format("[unkernel_beam] restored from ~ts~n", [File]).

limits() ->
    #{fuel => infinity, timeout => infinity, max_depth => 16384}.

custom(#module{customs = Cs}, Name) ->
    case lists:keyfind(Name, 1, Cs) of
        {Name, Bytes} -> Bytes;
        false -> <<>>
    end.

global(Inst, Name) ->
    {ok, [V]} = wasm:get_global(Inst, Name),
    V.

banner(Inst, MiB, Cmdline, InitrdBytes, Unit, Disks, Restore) ->
    Addr = global(Inst, <<"linux_banner">>),
    Banner = case wasm:read_memory(Inst, Addr, 160) of
                 {ok, B} -> hd(binary:split(B, <<0>>));
                 _ -> <<>>
             end,
    iolist_to_binary(
      io_lib:format("[unkernel_beam] ~ts~n[unkernel_beam] ~b MiB, initrd ~b KiB, cmdline \"~ts\"~n"
                    "[unkernel_beam] booting on erlang_wasm, ~ts; Ctrl-] quits~n",
                    [string:trim(Banner), MiB, InitrdBytes div 1024, Cmdline,
                     case Unit of
                         ok -> "compiled";
                         {miss, _} -> "interpreted"
                     end])
      ++ disks_line(Disks) ++ restored_line(Restore)).

disks_line(none) ->
    [];
disks_line({_, Table}) ->
    Names = [io_lib:format("wd~c ~b MiB~s", [$a + I, Size bsr 20,
                                              case Flags band 1 of 1 -> " ro"; 0 -> "" end])
             || {I, {Size, Flags}} <- lists:enumerate(0, tuple_to_list(Table))],
    io_lib:format("[unkernel_beam] disks: ~ts~n", [lists:join(", ", Names)]).
