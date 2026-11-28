# Talk over vsock

This page shows you how to open byte streams between Erlang and programs in
the guest. vsock is a virtual socket between a machine and its host: no
network, no addresses to configure, and flow control on both sides. You
need it when a guest program and your Erlang code should talk directly,
or when you want to reach a TCP server running inside the guest.

The host is CID 2 and the guest is CID 3. Ports are numbers, as in TCP.

## Accept connections from the guest

```erlang
{ok, L} = unkernel_beam:vsock_listen(Vm, 5000).
```

Guest programs now reach you at CID 2, port 5000. The base system's
`kwbox` can connect from a shell:

```erlang
{ok, _} = unkernel_beam:exec(Vm, "sh", ["-c", "echo hello | kwbox vsock connect 5000"]).
```

You get each connection as a message, and you own it:

```erlang
receive {vsock_connection, L, Conn} -> ok end,
receive {vsock, Conn, Data} -> Data end,          % <<"hello\n">>
receive {vsock_closed, Conn} -> ok end,
ok = uk_vsock:close(Conn).
```

`uk_vsock:close(L)` stops listening.

## Connect to a guest program

```erlang
{ok, C} = unkernel_beam:vsock_connect(Vm, 6000),
ok = uk_vsock:send(C, <<"ping">>).
```

A program in the guest must listen on port 6000, for example
`kwbox vsock listen 6000`. Nothing listening answers
`{error, econnrefused}`.

## Reach a TCP port in the guest

```erlang
{ok, Sock} = unkernel_beam:connect(Vm, 8000),
ok = uk_vsock:send(Sock, <<"GET / HTTP/1.0\r\n\r\n">>),
receive {vsock, Sock, Reply} -> Reply end.
```

`connect/2` reaches a TCP server on the guest's loopback, here
`127.0.0.1:8000`, through the guest's terminal server: kwtty connects to the
port in the guest and the vsock connection carries the TCP stream byte for
byte. The guest needs no network for this. Nothing listening on the port
answers `{error, econnrefused}`.

## Use a connection

A connection works like a `gen_tcp` socket in active mode. The process
that owns it gets:

| message | when |
| --- | --- |
| `{vsock, Conn, Bytes}` | data arrived |
| `{vsock_closed, Conn}` | the guest sends nothing more; sent once |

And it uses `uk_vsock`:

```erlang
ok = uk_vsock:send(Conn, Data),               % returns once the guest has room
ok = uk_vsock:shutdown(Conn),                 % half-close: the guest reads end of file
ok = uk_vsock:controlling_process(Conn, Pid), % give it, and its messages, away
ok = uk_vsock:close(Conn).
```

To read at your own pace instead, open it passive. The guest then waits
while you do not read, because the host only gives it credit for what you
have read:

```erlang
{ok, C} = unkernel_beam:vsock_connect(Vm, 6000, #{active => false}),
{ok, Bytes} = uk_vsock:recv(C, 5000),
ok = uk_vsock:setopts(C, [{active, true}]).
```

## Notes

- The owner's death closes its connections and listeners.
- `send/2` blocks while the guest has no room; that is the flow control.
- A connection the guest resets ends with `{vsock_closed, Conn}` too; the
  next `send/2` answers `{error, closed}`.
