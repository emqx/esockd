%%--------------------------------------------------------------------
%% Copyright (c) 2020 EMQ Technologies Co., Ltd. All Rights Reserved.
%%
%% Licensed under the Apache License, Version 2.0 (the "License");
%% you may not use this file except in compliance with the License.
%% You may obtain a copy of the License at
%%
%%     http://www.apache.org/licenses/LICENSE-2.0
%%
%% Unless required by applicable law or agreed to in writing, software
%% distributed under the License is distributed on an "AS IS" BASIS,
%% WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
%% See the License for the specific language governing permissions and
%% limitations under the License.
%%--------------------------------------------------------------------

-module(esockd_transport).

-include("esockd.hrl").
-include_lib("ssl/src/ssl_api.hrl").

-export([type/1, is_ssl/1]).
-export([listen/2]).
-export([ready/3, ready/4, wait/1]).
-export([send/2, async_send/2, async_send/3, recv/2, recv/3, async_recv/2, async_recv/3]).
-export([controlling_process/2]).
-export([close/1, fast_close/1]).
-export([getopts/2, setopts/2, getstat/2]).
-export([sockname/1, peername/1, shutdown/2]).
-export([peercert/1, peer_cert_subject/1, peer_cert_common_name/1, peersni/1]).
-export([ensure_ok_or_exit/2]).
-export([gc/1]).

%% Internal callbacks
-export([ ssl_upgrade_fun/1
        , ssl_upgrade/3
        , proxy_upgrade_fun/1
        , proxy_upgrade/2
        ]).

-export_type([socket/0, listen_socket/0]).

%% Since OTP 26, prim_inet:send/3 prefixes the data with a monitor
%% reference, and the inet driver replies with {inet_reply, Sock, Status,
%% Ref}. A plain erlang:port_command/3 no longer works on a TCP port, so
%% async_send/3 on OTP 26 and later sends with gen_tcp:send/2 or
%% prim_inet:send_async/3, and the reply carries a fourth element.
-if(?OTP_RELEASE >= 26).
-define(ASYNC_SEND_REPLY(Sock, Status), {inet_reply, Sock, Status, send_async}).
-define(SEND_ASYNC_MODULE_KEY, esockd_transport_send_async_module).
-else.
-define(ASYNC_SEND_REPLY(Sock, Status), {inet_reply, Sock, Status}).
-endif.

%% ssl:handshake/3 starts the connection processes with
%% supervisor:start_child(tls_connection_sup, ...), and each start scans that
%% supervisor's whole mailbox, because proc_lib:sync_start/2 waits in a
%% selective receive the compiler cannot mark. So the cost of one start grows
%% with the backlog, and a large enough backlog never clears. The mailbox
%% length is the number of handshakes waiting to start. Refuse new handshakes
%% while it is too long, to keep each start cheap.
-define(SSL_SUP, tls_connection_sup).
-define(DEFAULT_MAX_PENDING_HANDSHAKES, 100).

-type(ssl_socket() :: #ssl_socket{}).
-type(proxy_socket() :: #proxy_socket{}).
-type(listen_socket() :: inet:socket()).
-type(socket() :: inet:socket() | ssl_socket() | proxy_socket() | #sslsocket{}).

-spec(type(socket()) -> tcp | ssl | proxy).
type(Sock) when is_port(Sock) ->
    tcp;
type(#ssl_socket{})  ->
    ssl;
type(#proxy_socket{}) ->
    proxy.

-spec(is_ssl(socket()) -> boolean()).
is_ssl(Sock) when is_port(Sock) ->
    false;
is_ssl(#ssl_socket{})  ->
    true;
is_ssl(#proxy_socket{socket = Sock}) ->
    is_ssl(Sock).

-spec(ready(pid(), socket(), [esockd:sock_fun()]) -> any()).
ready(Pid, Sock, UpgradeFuns) ->
    Pid ! {sock_ready, Sock, UpgradeFuns}.

%% @doc ready/3 while a peer stats collection runs.
-spec(ready(pid(), socket(), [esockd:sock_fun()], esockd_peer_stats:tab()) -> any()).
ready(Pid, Sock, UpgradeFuns, PeerStats) ->
    Pid ! {sock_ready, Sock, UpgradeFuns, PeerStats}.

-spec(wait(socket()) -> {ok, socket()} | {error, term()}).
wait(Sock) ->
    receive
        {sock_ready, Sock, UpgradeFuns} ->
            upgrade(Sock, UpgradeFuns);
        {sock_ready, Sock, UpgradeFuns, PeerStats} ->
            %% Read now: a failed upgrade closes the socket.
            RawIp = peer_ip(Sock),
            Result = upgrade(Sock, UpgradeFuns),
            ok = esockd_peer_stats:inc_upgraded(PeerStats, RawIp, Result, fun peer_ip/1),
            Result
    end.

-spec(upgrade(socket(), [esockd:sock_fun()]) -> {ok, socket()} | {error, term()}).
upgrade(Sock, []) ->
    {ok, Sock};
upgrade(Sock, [{Fun, Args}|More]) ->
    case apply(Fun, [Sock|Args]) of
        {ok, NewSock} -> upgrade(NewSock, More);
        Error         -> fast_close(Sock), Error
    end.

-spec(listen(inet:port_number(), [gen_tcp:listen_option()])
      -> {ok, listen_socket()} | {error, system_limit | inet:posix()}).
listen(Port, Opts) ->
    gen_tcp:listen(Port, Opts).

-spec(controlling_process(socket(), pid()) -> ok | {error, Reason} when
      Reason :: closed | not_owner | badarg | inet:posix()).
controlling_process(Sock, NewOwner) when is_port(Sock) ->
    gen_tcp:controlling_process(Sock, NewOwner);
controlling_process(#ssl_socket{ssl = SslSock}, NewOwner) ->
    ssl:controlling_process(SslSock, NewOwner);
controlling_process(#proxy_socket{socket = Sock}, NewOwner) ->
    controlling_process(Sock, NewOwner);
%% Before upgrading, the DTLS socket is #sslsocket{}
%% type, instead of a port().
%%
%% See: ssl:transport_accept/1
controlling_process(SslSock = #sslsocket{}, NewOwner) ->
    ssl:controlling_process(SslSock, NewOwner).

-spec(close(socket()) -> ok | {error, term()}).
close(Sock) when is_port(Sock) ->
    gen_tcp:close(Sock);
close(#ssl_socket{ssl = SslSock}) ->
    ssl:close(SslSock);
close(#proxy_socket{socket = Sock}) ->
    close(Sock).

-spec(fast_close(socket()) -> ok).
fast_close(Sock) when is_port(Sock) ->
    fast_close_port(Sock);
fast_close(#ssl_socket{tcp = Sock, ssl = SslSock}) ->
    _ = fast_close_sslsock(SslSock),
    fast_close_port(Sock);
fast_close(SslSock = #sslsocket{}) ->
    fast_close_sslsock(SslSock);
fast_close(#proxy_socket{socket = Sock}) ->
    fast_close(Sock).

%% @private
fast_close_port(Sock) ->
    try port_close(Sock) of
        _ -> ok
    catch
        _:_ -> ok
    end.

%% @private
fast_close_sslsock(SslSock) ->
    {Pid, MRef} = spawn_monitor(fun() -> ssl:close(SslSock) end),
    TRef = erlang:send_after(?SSL_CLOSE_TIMEOUT, self(), {Pid, ssl_close_timeout}),
    _ = receive
            {Pid, ssl_close_timeout} ->
                erlang:demonitor(MRef, [flush]),
                exit(Pid, kill);
            {'DOWN', MRef, process, Pid, _Reason} ->
                erlang:cancel_timer(TRef)
        end,
    ok.

-spec(send(socket(), iodata()) -> ok | {error, Reason} when
      Reason :: closed | timeout | inet:posix()).
send(Sock, Data) when is_port(Sock) ->
    gen_tcp:send(Sock, Data);
send(#ssl_socket{ssl = SslSock}, Data) ->
    ssl:send(SslSock, Data);
send(#proxy_socket{socket = Sock}, Data) ->
    send(Sock, Data).

%% @doc Send data and return without waiting for the result.
%%
%% The result arrives later as a message to the caller, one message for
%% each `ok' return, in send order. On OTP 26 and later the message is
%% `{inet_reply, Sock, ok | {error, Reason}, send_async}'. On older OTP
%% releases it is `{inet_reply, Sock, ok | {error, Reason}}'.
%%
%% For a TCP port, the send is asynchronous when the running OTP exports
%% `prim_inet:send_async/3' (EMQX OTP builds). With the `nosuspend' option
%% and a busy port, the function then returns `{error, busy}' and queues
%% nothing: the caller can send the data again, for example with
%% `send/2'. When `prim_inet:send_async/3' is not exported (OTP 26 and
%% later), the function sends with `gen_tcp:send/2' and sends the reply
%% message to the caller itself. TLS sockets always send synchronously.
-spec(async_send(socket(), iodata()) -> ok | {error, Reason} when
      Reason :: busy | closed | timeout | inet:posix()).
async_send(Sock, Data) ->
    async_send(Sock, Data, []).

-spec(async_send(socket(), iodata(), [force|nosuspend]) -> ok | {error, Reason} when
      Reason :: busy | closed | timeout | inet:posix()).
async_send(Sock, Data, Options) when is_port(Sock) ->
    do_port_command(Sock, Data, Options);
async_send(Sock = #ssl_socket{ssl = SslSock}, Data, _Options) ->
    case ssl:send(SslSock, Data) of
        ok ->
            self() ! ?ASYNC_SEND_REPLY(Sock, ok),
            ok;
        Error ->
            Error
    end;
async_send(#proxy_socket{socket = Sock}, Data, _Options) ->
    async_send(Sock, Data).

-if(?OTP_RELEASE >= 26).
do_port_command(Sock, Data, Options) ->
    case send_async_module() of
        undefined ->
            case gen_tcp:send(Sock, Data) of
                ok ->
                    self() ! ?ASYNC_SEND_REPLY(Sock, ok),
                    ok;
                {error, Reason} ->
                    {error, Reason}
            end;
        Mod ->
            %% The driver replies with `{inet_reply, Sock, Status, send_async}'.
            Mod:send_async(Sock, Data, Options)
    end.

%% Return `prim_inet' when it exports `send_async/3', else `undefined'.
%% The result is computed once and kept in a persistent term. The module
%% name is a runtime value, so that xref and dialyzer accept the call on
%% an OTP without the function.
send_async_module() ->
    case persistent_term:get(?SEND_ASYNC_MODULE_KEY, unknown) of
        unknown ->
            Mod = probe_send_async_module(prim_inet),
            persistent_term:put(?SEND_ASYNC_MODULE_KEY, Mod),
            Mod;
        Mod ->
            Mod
    end.

probe_send_async_module(Mod) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, send_async, 3) of
        true -> Mod;
        false -> undefined
    end.
-else.
do_port_command(Sock, Data, Options) ->
    try erlang:port_command(Sock, Data, Options) of
        true ->
            ok;
        false -> %% nosuspend option and port busy
            {error, busy}
    catch
        error:_Error ->
            {error, einval}
    end.
-endif.

-spec(recv(socket(), non_neg_integer())
      -> {ok, iodata()} | {error, closed | inet:posix()}).
recv(Sock, Length) when is_port(Sock) ->
    gen_tcp:recv(Sock, Length);
recv(#ssl_socket{ssl = SslSock}, Length) ->
    ssl:recv(SslSock, Length);
recv(#proxy_socket{socket = Sock}, Length) ->
    recv(Sock, Length).

-spec(recv(socket(), non_neg_integer(), timeout())
      -> {ok, iodata()} | {error, closed | inet:posix()}).
recv(Sock, Length, Timeout) when is_port(Sock) ->
    gen_tcp:recv(Sock, Length, Timeout);
recv(#ssl_socket{ssl = SslSock}, Length, Timeout)  ->
    ssl:recv(SslSock, Length, Timeout);
recv(#proxy_socket{socket = Sock}, Length, Timeout) ->
    recv(Sock, Length, Timeout).

%% @doc Async receive data.
-spec(async_recv(socket(), non_neg_integer()) -> {ok, reference()}).
async_recv(Sock, Length) ->
    async_recv(Sock, Length, infinity).

-spec(async_recv(socket(), non_neg_integer(), timeout()) -> {ok, reference()}).
async_recv(Sock = #ssl_socket{ssl = SslSock}, Length, Timeout) ->
    Self = self(),
    Ref = make_ref(),
    spawn(fun() ->
              Self ! {inet_async, Sock, Ref, ssl:recv(SslSock, Length, Timeout)}
          end),
    {ok, Ref};
async_recv(Sock, Length, infinity) when is_port(Sock) ->
    prim_inet:async_recv(Sock, Length, -1);
async_recv(Sock, Length, Timeout) when is_port(Sock) ->
    prim_inet:async_recv(Sock, Length, Timeout);
async_recv(#proxy_socket{socket = Sock}, Length, Timeout) ->
    async_recv(Sock, Length, Timeout).

%% @doc Get socket options.
-spec(getopts(socket(), [inet:socket_getopt()])
      -> {ok, [inet:socket_setopt()]} | {error, inet:posix()}).
getopts(Sock, OptionNames) when is_port(Sock) ->
    inet:getopts(Sock, OptionNames);
getopts(#ssl_socket{ssl = SslSock}, OptionNames) ->
    ssl:getopts(SslSock, OptionNames);
getopts(SslSock = #sslsocket{}, OptionNames) ->
    ssl:getopts(SslSock, OptionNames);
getopts(#proxy_socket{socket = Sock}, OptionNames) ->
    getopts(Sock, OptionNames).

%% @doc Set socket options
-spec(setopts(socket(), [inet:socket_setopt()]) -> ok | {error, inet:posix()}).
setopts(Sock, Opts) when is_port(Sock) ->
    inet:setopts(Sock, Opts);
setopts(#ssl_socket{ssl = SslSock}, Opts) ->
    ssl:setopts(SslSock, Opts);
setopts(SslSock = #sslsocket{}, Opts) ->
    ssl:setopts(SslSock, Opts);
setopts(#proxy_socket{socket = Socket}, Opts) ->
    setopts(Socket, Opts).

%% @doc Get socket stats
-spec(getstat(socket(), [inet:stat_option()])
      -> {ok, [{inet:stat_option(), integer()}]} | {error, inet:posix()}).
getstat(Sock, Stats) when is_port(Sock) ->
    inet:getstat(Sock, Stats);
getstat(#ssl_socket{tcp = Sock}, Stats) when is_port(Sock) ->
    inet:getstat(Sock, Stats);
getstat(#ssl_socket{ssl = SslSock}, Stats) ->
    ssl_getstat(SslSock, Stats);
getstat(SslSock = #sslsocket{}, Stats) ->
    ssl_getstat(SslSock, Stats);
getstat(#proxy_socket{socket = Sock}, Stats) ->
    getstat(Sock, Stats).

%% Below OTP 23, the ssl:getstats/2 will get a funcation_clause
%% exception for dtls socket
-if(?OTP_RELEASE >= 23).
ssl_getstat(SslSock, Stats) ->
    ssl:getstat(SslSock, Stats).
-else.
ssl_getstat(#sslsocket{fd = {gen_udp, {_,{{_sockhost,_sockport}, SockPort}},_}}, Stats) ->
    inet:getstat(SockPort, Stats);
ssl_getstat(SslSock, Stats) ->
    ssl:getstat(SslSock, Stats).
-endif.

%% @doc Sockname
-spec(sockname(socket()) -> {ok, {inet:ip_address(), inet:port_number()}} |
                          {error, inet:posix()}).
sockname(Sock) when is_port(Sock) ->
    inet:sockname(Sock);
sockname(#ssl_socket{ssl = SslSock}) ->
    ssl:sockname(SslSock);
sockname(SslSock = #sslsocket{}) ->
    ssl:sockname(SslSock);
sockname(#proxy_socket{dst_addr = DstAddr, dst_port = DstPort}) ->
    {ok, {DstAddr, DstPort}}.

%% @doc Peername
-spec(peername(socket()) -> {ok, {inet:ip_address(), inet:port_number()}} |
                          {error, inet:posix()}).
peername(Sock) when is_port(Sock) ->
    inet:peername(Sock);
peername(#ssl_socket{ssl = SslSock}) ->
    ssl:peername(SslSock);
peername(#proxy_socket{src_addr = SrcAddr, src_port = SrcPort}) ->
    {ok, {SrcAddr, SrcPort}};
%% Before upgrading, the DTLS socket is #sslsocket{}
%% type, instead of a port().
%%
%% See: ssl:transport_accept/1
peername(SslSock = #sslsocket{}) ->
    ssl:peername(SslSock).

%% @doc Socket peercert
-spec(peercert(socket()) -> nossl | binary() | list(pp2_additional_ssl_field()) |
                          {error, term()}).
peercert(Sock) when is_port(Sock) ->
    nossl;
peercert(#ssl_socket{ssl = SslSock}) ->
    case ssl:peercert(SslSock) of
        {ok, Cert} -> Cert;
        %% One-way SSL
        {error, no_peercert} ->
            undefined;
        Error -> Error
    end;
peercert(SslSock = #sslsocket{}) ->
    case ssl:peercert(SslSock) of
        {ok, Cert} -> Cert;
        {error, no_peercert} -> undefined;
        Error -> Error
    end;
%% A proxied connection to an SSL listener has two places a client
%% certificate can come from, and which one holds it depends on where
%% TLS was terminated.
%%
%% A proxy that terminates mTLS sends the client's details in the
%% PROXY V2 SSL TLVs. It is the hop closest to the client, so those
%% TLVs describe the client itself. The inner certificate, if the
%% re-encrypted hop presents one at all, belongs to the proxy.
%%
%% A TCP-passthrough proxy does not terminate TLS. It sends no SSL
%% TLVs, and the client certificate is on the inner ssl_socket.
%%
%% Read the SSL TLVs first and use the inner socket only when the
%% header carries no certificate information. Enabling proxy_protocol
%% on a listener already declares the upstream trusted: the peer
%% address comes from the same header.
%%
%% pp2_ssl_info/1 decides this for every accessor below, so the
%% certificate, its subject and its common name always describe the
%% same peer.
peercert(#proxy_socket{socket = #ssl_socket{} = Sock} = ProxySock) ->
    case pp2_ssl_info(ProxySock) of
        [] -> peercert(Sock);
        SSLInfo -> SSLInfo
    end;
peercert(#proxy_socket{} = ProxySock) ->
    pp2_ssl_info(ProxySock).

pp2_ssl_info(#proxy_socket{pp2_additional_info = AdditionalInfo}) ->
    proplists:get_value(pp2_ssl, AdditionalInfo, []).

pp2_common_name(SSLInfo) ->
    proplists:get_value(pp2_ssl_cn, SSLInfo).

%% @doc Peercert subject
-spec(peer_cert_subject(socket()) -> undefined | binary()).
peer_cert_subject(Sock) when is_port(Sock) ->
    undefined;
peer_cert_subject(#ssl_socket{ssl = SslSock}) ->
    case ssl:peercert(SslSock) of
        {ok, Cert} ->
            esockd_ssl:peer_cert_subject(Cert);
        _Error -> undefined
    end;
peer_cert_subject(#proxy_socket{socket = #ssl_socket{} = Sock} = ProxySock) ->
    case pp2_ssl_info(ProxySock) of
        %% Common Name? Haproxy PP2 will not pass subject.
        [] -> peer_cert_subject(Sock);
        SSLInfo -> pp2_common_name(SSLInfo)
    end;
peer_cert_subject(#proxy_socket{} = ProxySock) ->
    pp2_common_name(pp2_ssl_info(ProxySock)).

%% @doc Peercert common name
-spec(peer_cert_common_name(socket()) -> undefined | binary()).
peer_cert_common_name(Sock) when is_port(Sock) ->
    undefined;
peer_cert_common_name(#ssl_socket{ssl = SslSock}) ->
    case ssl:peercert(SslSock) of
        {ok, Cert} ->
            esockd_ssl:peer_cert_common_name(Cert);
        _Error -> undefined
    end;
peer_cert_common_name(#proxy_socket{socket = #ssl_socket{} = Sock} = ProxySock) ->
    case pp2_ssl_info(ProxySock) of
        [] -> peer_cert_common_name(Sock);
        SSLInfo -> pp2_common_name(SSLInfo)
    end;
peer_cert_common_name(#proxy_socket{} = ProxySock) ->
    pp2_common_name(pp2_ssl_info(ProxySock)).

-spec(peersni(socket()) -> undefined | binary()).
peersni(Sock) when is_port(Sock) ->
    undefined;
peersni(#ssl_socket{ssl = SslSock}) ->
    case ssl:connection_information(SslSock, [sni_hostname]) of
        {ok, [{sni_hostname, SNI}]} when is_list(SNI) -> list_to_binary(SNI);
        %% If the client does not support SNI extensions,
        %% an empty list will be returned here
        %%
        %% see: https://github.com/erlang/otp/blob/e6ef9cb92499377c24d818376bfd60cbbcf68e60/lib/ssl/src/ssl.erl#L927-L935
        {ok, []} -> undefined;
        {error, _Reason} -> undefined
    end;
peersni(#proxy_socket{socket = #ssl_socket{} = Sock} = ProxySock) ->
    case pp2_peersni(ProxySock) of
        undefined -> peersni(Sock);
        SNI -> SNI
    end;
peersni(#proxy_socket{} = ProxySock) ->
    pp2_peersni(ProxySock).

pp2_peersni(#proxy_socket{pp2_additional_info = AdditionalInfo}) ->
    proplists:get_value(pp2_authority, AdditionalInfo, undefined).

%% @doc Shutdown socket
-spec(shutdown(socket(), How) -> ok | {error, inet:posix()} when
    How :: read | write | read_write).
shutdown(Sock, How) when is_port(Sock) ->
    gen_tcp:shutdown(Sock, How);
shutdown(#ssl_socket{ssl = SslSock}, How) ->
    ssl:shutdown(SslSock, How);
shutdown(#proxy_socket{socket = Sock}, How) ->
    shutdown(Sock, How).

%% @doc TCP/DTLS socket -> #ssl_socket{}
-spec(ssl_upgrade_fun([ssl_option()]) -> esockd:sock_fun()).
ssl_upgrade_fun(SslOpts) ->
    {Timeout, SslOpts1} = take_handshake_timeout(SslOpts),
    {GCAfterHandshake, SslOpts2} = take_gc_after_handshake(SslOpts1),
    {fun ?MODULE:ssl_upgrade/3, [SslOpts2, #{timeout => Timeout,
                                             gc_after_handshake => GCAfterHandshake}]}.

ssl_upgrade(Sock, SslOpts1, #{timeout := Timeout,
                              gc_after_handshake := GCAfterHandshake}) ->
    case too_many_pending_handshakes() of
        true ->
            %% A bare atom gets its own esockd_connection_sup shutdown key.
            {error, too_many_handshakes};
        false ->
            do_ssl_upgrade(Sock, SslOpts1, Timeout, GCAfterHandshake)
    end.

%% @private Return false when the supervisor is not registered, so a DTLS-only
%% listener and a node without the ssl application behave as before.
too_many_pending_handshakes() ->
    case application:get_env(esockd, max_pending_handshakes,
                             ?DEFAULT_MAX_PENDING_HANDSHAKES) of
        infinity ->
            false;
        MaxPending ->
            case whereis(?SSL_SUP) of
                undefined ->
                    false;
                Pid ->
                    case erlang:process_info(Pid, message_queue_len) of
                        {message_queue_len, Len} when Len >= MaxPending ->
                            true;
                        _ ->
                            false
                    end
            end
    end.

do_ssl_upgrade(Sock, SslOpts1, Timeout, GCAfterHandshake) ->
    try do_ssl_handshake(Sock, SslOpts1, Timeout) of
        {ok, NSock} ->
            GCAfterHandshake andalso gc(NSock),
            {ok, NSock};
        {error, Reason} when Reason =:= closed; Reason =:= timeout ->
            {error, Reason};
        {error, Reason} ->
            {error, {ssl_error, Reason}}
    catch
        _E:Reason ->
            {error, {ssl_failure, Reason}}
    end.

%% @private
do_ssl_handshake(Sock, SslOpts, Timeout) when is_port(Sock) ->
    case ssl:handshake(Sock, SslOpts, Timeout) of
        {ok, SslSock} ->
            {ok, #ssl_socket{tcp = Sock, ssl = SslSock}};
        {ok, SslSock, _Ext} -> %% OTP 21.0
            {ok, #ssl_socket{tcp = Sock, ssl = SslSock}};
        {error, _} = E -> E
    end;
%% dtls only
do_ssl_handshake(Sock, _SslOpts, Timeout) when is_record(Sock, sslsocket) ->
    case ssl:handshake(Sock, Timeout) of
        {ok, SslSock} ->
            {ok, #ssl_socket{tcp = undefined, ssl = SslSock}};
        {ok, SslSock, _Ext} -> %% OTP 21.0
            {ok, #ssl_socket{tcp = undefined, ssl = SslSock}};
        {error, _} = E -> E
    end;
do_ssl_handshake(ProxySock = #proxy_socket{socket = Sock}, SslOpts, Timeout) when is_port(Sock) ->
    case ssl:handshake(Sock, SslOpts, Timeout) of
        {ok, SslSock} ->
            {ok, ProxySock#proxy_socket{socket = #ssl_socket{tcp = Sock, ssl = SslSock}}};
        {ok, SslSock, _Ext} -> %% OTP 21.0
            {ok, ProxySock#proxy_socket{socket = #ssl_socket{tcp = Sock, ssl = SslSock}}};
        {error, _} = E -> E
    end.

take_handshake_timeout(SslOpts) ->
    case lists:keytake(handshake_timeout, 1, SslOpts) of
        {value, {handshake_timeout, Timeout}, SslOpts1} ->
            {Timeout, SslOpts1};
        false ->
            {?SSL_HANDSHAKE_TIMEOUT, SslOpts}
    end.

take_gc_after_handshake(SslOpts) ->
    {proplists:get_bool(gc_after_handshake, SslOpts),
     proplists:delete(gc_after_handshake, SslOpts)}.

%% @doc TCP | SSL -> ProxySocket
proxy_upgrade_fun(Opts) ->
    Timeout = proxy_protocol_timeout(Opts),
    {fun ?MODULE:proxy_upgrade/2, [Timeout]}.

proxy_upgrade(Sock, Timeout) ->
    case esockd_proxy_protocol:recv(?MODULE, Sock, Timeout) of
        {ok, ProxySock} -> {ok, ProxySock};
        {error, Reason} -> {error, Reason}
    end.

%% The peer address; the source address from the header for a proxy socket.
peer_ip(Sock) ->
    case peername(Sock) of
        {ok, {Ip, _Port}} -> Ip;
        {error, _} -> undefined
    end.

proxy_protocol_timeout(Opts) ->
    proplists:get_value(proxy_protocol_timeout, Opts, ?PROXY_RECV_TIMEOUT).

-spec(ensure_ok_or_exit(atom(), list(term())) -> term()).
ensure_ok_or_exit(Fun, Args = [Sock|_]) when is_atom(Fun), is_list(Args) ->
    case erlang:apply(?MODULE, Fun, Args) of
        {error, Reason} when Reason =:= enotconn; Reason =:= closed ->
            fast_close(Sock),
            exit(normal);
        {error, Reason} ->
            fast_close(Sock),
            exit({shutdown, Reason});
         Result -> Result
    end.

gc(Sock) when is_port(Sock) ->
    case erlang:port_info(Sock, connected) of
        {connected, Pid} ->
            erlang:garbage_collect(Pid),
            ok;
        undefined ->
            ok
    end;
%% In OTP 21-27 the socket is a 3-tuple: {sslsocket, Fd, PidOrPidList}, see
%% ssl/src/ssl_api.hrl in the matching OTP. OTP 21.0 has a single pid there,
%% OTP 21.1-27 a list of the connection process and, for TLS, its tls_sender
%% (DTLS has no sender).
gc(#ssl_socket{ssl = {sslsocket, _, Pid}}) when is_pid(Pid) ->
    gc_tls_pids([Pid]);
gc(#ssl_socket{ssl = {sslsocket, _, Pids}}) when is_list(Pids) ->
    gc_tls_pids(Pids);
%% In OTP 28+ the socket is an 8-tuple:
%% -record(sslsocket, {socket_handle, connection_handler, payload_sender,
%%                     transport_cb, connection_cb, tab, listener_config}).
gc(#ssl_socket{ssl = {sslsocket, _, ConnHandler, PayloadSender, _, _, _, _}}) ->
    gc_tls_pids([ConnHandler, PayloadSender]);
gc(#proxy_socket{socket = Sock}) ->
    gc(Sock);
gc(_Sock) -> ok.

%% GC the given TLS worker processes. On OTP 28 a listen socket has no workers
%% (undefined fields), and DTLS reports the same pid for both fields.
gc_tls_pids(Pids) ->
    lists:foreach(fun gc_proc/1, lists:usort(Pids)).

gc_proc(Pid) when is_pid(Pid) ->
    erlang:garbage_collect(Pid),
    ok;
gc_proc(_) ->
    ok.
