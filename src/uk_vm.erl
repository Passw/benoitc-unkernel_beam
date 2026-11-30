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
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-include_lib("wasm/include/wasm.hrl").

%% Bits of the kernel's IRQ word, as the JavaScript host sets them.
-define(IRQ_CONSOLE, 2).
-define(IRQ_NET, (1 bsl 2)).
-define(IRQ_VSOCK, (1 bsl 6)).
-define(ENODEV, -19).

-record(st, {inst, irq_addr, input = <<>>, waiter, files = #{}, next_fd = 4,
             initrd = <<>>, tasks = #{}, task_pids = #{}, cols = 80, rows = 24,
             console, owner, stderr = <<>>, t0, shared,
             vsock, vsock_rx = queue:new(), ninep, block,
             net, net_rx = queue:new()}).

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
    {ok, Mod} = wasm:compile(Bin, #{identity => {sha256, crypto:hash(sha256, Bin)}}),
    Initrd = custom(Mod, <<"unkernel.initrd">>),
    Cmdline = string:trim(<<(custom(Mod, <<"unkernel.cmdline">>))/binary, " ",
                            (maps:get(cmdline, Opts, <<>>))/binary>>),
    Disks = start_disks(Opts, Mod),
    MiB = maps:get(memory_mib, Opts, case maps:is_key(distro, Opts) of
                                         true -> 512;
                                         false -> 128
                                     end),
    {ok, Mem} = wasm_memory:new(MiB * 16, MiB * 16),
    T0 = erlang:monotonic_time(nanosecond),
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
    Owner = maps:get(owner, Opts),
    {ok, Console} = uk_console:start_link(maps:get(console, Opts, none),
                                          #{owner => Owner, vm => self(),
                                            output => maps:get(output, Opts, undefined)}),
    Vm = self(),
    Vsock = case maps:get(vsock, Opts, true) of
                true ->
                    {ok, V} = uk_vsock:start_link(fun(P) -> vsock_deliver(Vm, P) end),
                    V;
                false ->
                    undefined
            end,
    Ninep = case Vsock of
                undefined -> undefined;
                _ -> {ok, P9} = uk_9p:start_link(Vsock), P9
            end,
    Net = case maps:get(net, Opts, false) of
              false ->
                  undefined;
              NetOpts ->
                  NO = maps:merge(case NetOpts of true -> #{}; #{} -> NetOpts end,
                                  #{mac => ?MAC}),
                  {ok, N} = uk_net:start_link(fun(F) -> net_deliver(Vm, F) end, NO),
                  N
          end,
    uk_console:write(Console, banner(Inst, MiB, Cmdline, byte_size(Initrd), Unit, Disks)),
    %% The terminal this node runs in, when it is one; 80 by 24 otherwise.
    {Cols, Rows} = case {io:columns(), io:rows()} of
                       {{ok, C}, {ok, R}} -> {C, R};
                       _ -> {80, 24}
                   end,
    St = #st{inst = Inst, irq_addr = IrqAddr, initrd = Initrd,
             console = Console, owner = Owner, t0 = T0,
             shared = Shared, cols = Cols, rows = Rows, vsock = Vsock,
             ninep = Ninep, block = case Disks of {B, _} -> B; none -> undefined end,
             net = Net},
    persistent_term:put({?MODULE, context}, #{inst => Inst, irq_addr => IrqAddr,
                                               console => Console, t0 => T0,
                                               vsock => Vsock, disks => Disks,
                                               net => Net, mac => ?MAC}),
    {_, St1} = spawn_task(St, <<"_start">>, []),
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
    {reply, 0, St};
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
start_disks(Opts, Mod) ->
    Specs = [#{path => distro_path(D), read_only => true}
             || D <- [maps:get(distro, Opts, undefined)], D =/= undefined]
        ++ [disk_spec(D) || D <- maps:get(disks, Opts, [])]
        ++ [data_spec(P, Mod) || P <- [maps:get(data, Opts, undefined)], P =/= undefined],
    case Specs of
        [] ->
            none;
        _ ->
            case uk_block:start_link(Specs) of
                {ok, Pid} -> {Pid, list_to_tuple(uk_block:table(Pid))};
                {error, Why} -> throw({stop, Why})
            end
    end.

%% A distro by name is an image `make alpine' or `make debian' fetched.
distro_path(Name) when is_atom(Name) ->
    filename:join(code:priv_dir(unkernel_beam), atom_to_list(Name) ++ ".erofs");
distro_path(Path) ->
    Path.

disk_spec(#{path := Path} = D) -> #{path => Path, read_only => maps:get(read_only, D, false)};
disk_spec(Path) -> #{path => Path, read_only => false}.

data_spec(Path, Mod) ->
    case uk_block:data_disk(Path, custom(Mod, <<"unkernel.datadisk">>)) of
        ok -> #{path => Path, read_only => false};
        {error, Why} -> throw({stop, {data, Path, Why}})
    end.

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

banner(Inst, MiB, Cmdline, InitrdBytes, Unit, Disks) ->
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
      ++ disks_line(Disks)).

disks_line(none) ->
    [];
disks_line({_, Table}) ->
    Names = [io_lib:format("wd~c ~b MiB~s", [$a + I, Size bsr 20,
                                              case Flags band 1 of 1 -> " ro"; 0 -> "" end])
             || {I, {Size, Flags}} <- lists:enumerate(0, tuple_to_list(Table))],
    io_lib:format("[unkernel_beam] disks: ~ts~n", [lists:join(", ", Names)]).
