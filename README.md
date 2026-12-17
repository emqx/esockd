# esockd [![Build status](https://github.com/emqx/esockd/actions/workflows/run_test_case.yaml/badge.svg)](https://github.com/emqx/esockd/actions/workflows/run_test_case.yaml)

Erlang General Non-blocking TCP/SSL Socket Server.

## Features

* General Non-blocking TCP/SSL Socket Server
* Acceptor Pool and Asynchronous TCP Accept
* UDP/DTLS Server
* Max connections management
* Allow/Deny by peer address
* Proxy Protocol V1/V2
* Keepalive Support
* Rate Limit
* IPv6 Support

## Usage

A Simple TCP Echo Server:

    -module(echo_server).

    -export([start_link/2, init/2]).

    start_link(Transport, Sock) ->
        {ok, spawn_link(?MODULE, init, [Transport, Sock])}.

    init(Transport, Sock) ->
        case Transport:wait(Sock) of
            {ok, NewSock} ->
                loop(Transport, NewSock);
            Error -> Error
        end.

    loop(Transport, Sock) ->
        case Transport:recv(Sock, 0) of
            {ok, Data} ->
                {ok, Peername} = Transport:peername(Sock),
                Transport:send(Sock, Data),
                loop(Transport, Sock);
            {error, Reason} ->
                io:format("TCP Error: ~s~n", [Reason]),
                {stop, Reason}
        end.

Setup Echo Server:

    %% Start esockd application
    ok = esockd:start().
    Options = [{acceptors, 10}, {max_connections, 1024}, {tcp_options, [binary, {reuseaddr, true}]}].
    MFArgs = {echo_server, start_link, []},
    esockd:open(echo, 5000, Options, MFArgs).

## Examples

Example                 | Description
------------------------|---------------------------
examples/async_recv     | prim_net async recv/send
examples/gen_server     | gen_server behaviour
examples/simple         | simple echo server
examples/ssl            | ssl echo server
examples/proxy_protocol | proxy protocol v1/2
examples/udp            | udp echo server
examples/dtls           | dtls echo server

## API

### Open a listener

    esockd:open(echo, 5000, [{tcp_options, [binary, {reuseaddr, true}]}],
                {echo_server, start_link, []}).

    esockd:open(echo, {"127.0.0.1", 6000}, [{tcp_options, [binary, {reuseaddr, true}]}],
                {echo_server, start_link, []}).

Spec:

    -spec(open(Protocol, ListenOn, Options, MFArgs) -> {ok, pid()} | {error, term()} when
               Protocol :: atom(),
               ListenOn :: inet:port_number() | {host(), inet:port_number()}),
               Options  :: [option()],
               MFArgs   :: esockd:mfargs()).

Option:

    -type(option() :: {acceptors, pos_integer()}
                    | {max_connections, pos_integer()}
                    | {max_conn_rate, pos_integer()}
                    | {tarpit, #{size := non_neg_integer(), delay := pos_integer()}}
                    | {access_event_handler, undefined | {function(), list()}}
                    | {access_rules, [esockd_access:rule()]}
                    | {shutdown, brutal_kill | infinity | pos_integer()}
                    | {classify_shutdown, undefined | fun((term()) -> atom())}
                    | tune_buffer | {tune_buffer, boolean()}
                    | proxy_protocol | {proxy_protocol, boolean()}
                    | {proxy_protocol_timeout, timeout()}
                    | {ssl_options, [ssl:ssl_option()]}
                    | {udp_options, [gen_udp:option()]}
                    | {dtls_options, [gen_udp:option() | ssl:ssl_option()]}).

MFArgs:

    -type(mfargs() :: atom() | {atom(), atom()} | {module(), atom(), [term()]}).

### Get Setting and Stats

Get stats:

    esockd:get_stats({echo, 5000}).

Get acceptors:

    esockd:get_acceptors({echo, {"127.0.0.1", 6000}}).

Get/Set max connections:

    esockd:get_max_connections({echo, 5000}).
    esockd:set_max_connections({echo, 5000}, 100000).

### Shutdown counts

A connection that exits with `{shutdown, Reason}` is counted by reason, see
`esockd:get_shutdown_count/1`. An atom `Reason` is its own counter name, and
so are `{ssl_error, _}` (`ssl_error`) and a map with a `shutdown_count` key
(its value). Any other `Reason` is reported at error level, unless the
`classify_shutdown` option names it: the function gets `Reason` and returns the counter name, an
atom. When it returns anything else or raises, the shutdown is reported at
error level.

    esockd:open(http, 8080, [{classify_shutdown, fun my_http:classify_shutdown/1}], MFArgs).

The function runs in the connection supervisor of the listener, once for each
such exit, so it must be fast and must not block. Give it as `fun M:F/1`, which
keeps working after the module is reloaded. Each atom it returns is a counter
for the life of the listener, so return a small, fixed set of names. Set it
with `esockd:open/4` or `esockd:set_options/2`; another value than a fun of
arity 1 or `undefined` is refused.

### Allow/Deny

Same to Allow/Deny Syntax of nginx:

    allow address | CIDR | all;

    deny address | CIDR | all;

allow/deny by options:

    esockd:open(echo, 5000, [{access, [{deny, "192.168.1.1"}, {allow, "192.168.1.0/24"}, {deny, all}]}], MFArgs).

allow/deny by API:

    esockd:allow({echo, 5000}, all).
    esockd:allow({echo, 5000}, "192.168.0.1/24").
    esockd:deny({echo, 5000}, all).
    esockd:deny({echo, 5000}, "10.10.0.0/16").

### Rate limit and tarpit

The `limiter` option limits how fast new connections are accepted. A socket
over the limit is still accepted, so the backlog keeps draining, but it is
closed at once.

A client that reconnects in a loop sees the close right away and comes back at
once. With the `tarpit` option (off by default), the acceptor holds a refused
socket for `delay` milliseconds without reading it, then closes it with a TCP
reset:

    esockd:open(echo, 5000, [{limiter, #{module => esockd_limiter,
                                         capacity => 100, interval => 1}},
                             {tarpit, #{size => 1000, delay => 5000}}], MFArgs).

Each held socket uses one file descriptor. `size` caps the number of held
sockets per listener. When the tarpit is full, a refused socket is closed at
once. `size => 0` turns the tarpit off. The held sockets are reset when accept
fails with `emfile` or `enfile`, to free their file descriptors. They are
closed when the listener stops or its options change.

The holder does not read a held socket, so it does not see a client that
closes first. The slot stays taken until the delay ends.

#### Choosing `delay` and `size`

Keep `delay` below the connect timeout of the clients, which is often about 30
seconds for MQTT clients. A client that gives up first reconnects at its own
pace, and its slot stays taken for the rest of the delay.

Derive `size` from the connection rate:

    size = rate (connections/s) * delay (ms) / 1000

The held sockets then come back at about the rate the limiter lets in. A larger
tarpit sends back more clients than the limiter admits, and they are refused
again. A smaller one closes the rest at once. For example, 100 connections/s
and a 5000 ms delay give a size of 500. `esockd_tarpit:auto_size/2` computes
it and caps it at 10% of the max fds (`esockd:ulimit/0`):

    Delay = 5000,
    Size = esockd_tarpit:auto_size(100, Delay),
    esockd:open(echo, 5000, [{limiter, #{module => esockd_limiter,
                                         capacity => 100, interval => 1}},
                             {tarpit, #{size => Size, delay => Delay}}], MFArgs).

The cap is per listener: listeners that share a node share its fds. When the
rate changes, compute the size again and pass both options in the same
`esockd:set_options/2` call.

Stats (`esockd:get_stats/1`): `closed_rate_limited` counts the sockets refused
by the rate limit and closed at once, `closed_rate_limited_tarpit` the ones held
in the tarpit. The number held right now:

    esockd:get_tarpit_count({echo, 5000}).

The tarpit applies to `tcp`, `ssl` and `tcpsocket` listeners, not to `dtls`.
At present it holds only sockets refused by the rate limit.

### Access events

The `access_event_handler` option (off by default) reports the outcome of each
accepted socket, with the client address. Use it to find the sources behind a
reconnect storm, without tracing the node:

    Tab = ets:new(access_events, [public, set, {write_concurrency, true}]),
    Count = fun(Event, Meta, T) ->
                    IP = case Meta of
                             #{peer := {Addr, _Port}} -> Addr;
                             #{} -> undefined
                         end,
                    ets:update_counter(T, {IP, Event}, 1, {{IP, Event}, 0})
            end,
    esockd:set_options({echo, 5000}, [{access_event_handler, {Count, [Tab]}}]).

The acceptor calls `apply(Fun, [Event, Meta | Args])`:

- `Event` is the name of the counter in `esockd:get_stats/1` that the socket
  adds to: `accepted`, `closed_rate_limited`, `closed_rate_limited_tarpit`,
  `closed_forbidden`, `closed_early`, and so on.
- `Meta` (`esockd:access_event_meta()`) is `#{listener => ListenerRef, peer => {IP, Port} | undefined}`.
  `closed_early`, `closed_sys_limit` and `closed_other_reasons` group several
  reasons, so their `Meta` also has `reason`. `peer` is `undefined` when accept
  failed before there was a socket, or when the address could not be read.

Notes:

- `Fun` can be an anonymous function, for an ad-hoc handler from a remote
  shell. A handler that must survive a code reload is a remote function:
  `fun Mod:Fun/Arity`.
- The handler runs in the acceptor, for each socket. A slow handler slows
  accepting. A handler that raises an exception is logged once per acceptor;
  the socket is handled as without a handler. After `esockd:set_options/2`,
  which restarts the acceptors, a crash is logged again.
- `peer` is the address of the TCP connection. With `proxy_protocol`, it is the
  proxy's address. The acceptor reports `accepted` when it hands the socket to
  the connection process, before the proxy header and the TLS handshake are
  read.
- `esockd:set_options/2` restarts the acceptors, so the handler takes effect
  for the sockets accepted after the call. Set it to `undefined` to turn it off.
- It applies to `tcp`, `ssl` and `tcpsocket` listeners, not to `dtls` or `udp`.

### Close a listener

    esockd:close(echo, 5000).
    esockd:close(echo, {"127.0.0.1", 6000}).

Spec:

    -spec(close(Protocol, ListenOn) -> ok when Protocol :: atom(), ListenOn :: inet:port_number() | {host(), inet:port_number()}).

### SSL

Connecting to ssl_echo_server:

    openssl s_client -connect 127.0.0.1:5000 -ssl3

    openssl s_client -connect 127.0.0.1:5000 -tls1

## Design

### Supervisor Tree

    esockd_sup
        -> esockd_listener_sup
            -> esockd_listener
            -> esockd_acceptor_sup
                -> esockd_acceptor
                -> esockd_acceptor
                -> ......
            -> esockd_connection_sup
                -> esockd_connection
                -> esockd_connection
                -> ......

### Acceptor

1. Acceptor Pool

2. Suspend for one second when e{n, m}file errors happened

### Connection Sup

1. Create a connection, and let it run...

2. Control maximum connections

3. Count active connections

4. Count shutdown reasons

### CIDR

CIDR Wiki: https://en.wikipedia.org/wiki/Classless_Inter-Domain_Routing

## Benchmark

Benchmark 2.1.0-alpha release on one 8 cores, 32G memory ubuntu/14.04 server::

    250K concurrent connections, 50K messages/sec, 40Mbps In/Out consumed 5G memory, 20% CPU/core

## License

Apache License Version 2.0

## Author

EMQX Team.

