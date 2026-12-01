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
                    | {access_rules, [esockd_access:rule()]}
                    | {shutdown, brutal_kill | infinity | pos_integer()}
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

Stats (`esockd:get_stats/1`): `closed_rate_limited` counts the sockets refused
by the rate limit and closed at once, `closed_rate_limited_tarpit` the ones held
in the tarpit. The number held right now:

    esockd:get_tarpit_count({echo, 5000}).

The tarpit applies to `tcp`, `ssl` and `tcpsocket` listeners, not to `dtls`.
At present it holds only sockets refused by the rate limit.

### Connections per source address

`esockd:get_stats/1` counts all sockets of a listener together. To find which
source addresses use up the rate limit, count them by peer address for a
short time:

    ok = esockd:start_peer_stats({echo, 5000}, #{duration => 60000}).
    %% ... 60 seconds later, or at any time while it runs:
    {ok, #{state := stopped, peer_count := N, totals := Totals, top := Top}} =
        esockd:get_peer_stats({echo, 5000}, #{top => 20, sort_by => closed_rate_limited}).
    %% Top = [{{198,51,100,7}, #{accepted => 3, closed_rate_limited => 410}}, ...]
    ok = esockd:clear_peer_stats({echo, 5000}).

Each accepted socket is counted once under its peer IP address, with the
same tag as in `esockd:get_stats/1`: `accepted`, `closed_rate_limited`,
`closed_rate_limited_tarpit`, `closed_early` and so on. A socket whose address
cannot be read, because the client already closed it, is counted under
`undefined`.

The acceptor counts the sockets it closes or holds. A socket handed to a
connection process is counted there, after its upgrades (proxy protocol,
TLS): as `accepted` under the peer address of the upgraded socket, or as
`closed_upgrade_error` under the address of the raw socket when an upgrade
failed, for example a TLS handshake error.

- The collection stops by itself after `duration` ms (default 60000).
  `esockd:stop_peer_stats/1` stops it earlier. The data is kept until the next
  start or `esockd:clear_peer_stats/1`. A socket that is still in its
  upgrades at the stop is counted when they end, so wait for the upgrade
  timeouts (15 s by default) after the stop before the final read.
- The acceptors are told when a collection starts and stops. When none runs,
  an accepted socket costs nothing extra. While one runs, the acceptor reads
  the peer address and updates one ets counter.
- The table has no size limit while counting; the time limit bounds it, and
  each address had to complete a TCP handshake. A row (one address and tag)
  uses about 130 bytes, so 100,000 addresses with 2 tags use about 25 MB.
- `esockd:get_peer_stats/2` returns the `top` addresses (default 100), highest
  `sort_by` first (default `total`, the sum of all tags of an address), plus
  `peer_count` and `totals` over all addresses. It reads the whole table:
  about 110 ms for 100,000 addresses.

A protocol layer can count its own outcomes for the same address, for
example a client it rejects after the CONNECT packet, or the real client
address from a proxy protocol header. It costs one ets lookup when no
collection runs:

    ok = esockd:inc_peer_stats({echo, 5000}, PeerIp, banned).

With proxy protocol, an accepted socket is counted under the source address
from the header. A socket whose header cannot be read is counted as
`closed_upgrade_error` under the proxy's address. A socket refused by the rate
limit is not read, so it is counted under the proxy's address.

The acceptors count for `tcp`, `ssl` and `tcpsocket` listeners, not for `dtls`
or `udp`.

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

