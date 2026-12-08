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

-module(esockd_udp_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("eunit/include/eunit.hrl").
-record(state, {proto, sock, port, rate_limit,
  conn_limiter, limit_timer, max_peers,
  peers, options, access_rules, mfa, health_check_request, health_check_reply}).

all() -> esockd_ct:all(?MODULE).

init_per_testcase(_TestCase, Config) ->
    Config.

end_per_testcase(_TestCase, Config) ->
    Config.

%%--------------------------------------------------------------------
%% Test cases for UDP Server
%%--------------------------------------------------------------------

t_udp_server(_) ->
    with_udp_server(
      fun(_Srv, Port) ->
              {ok, Sock} = gen_udp:open(0, [binary, {active, false}]),
              ok = udp_send_and_recv(Sock, Port, <<"hello">>),
              ok = udp_send_and_recv(Sock, Port, <<"world">>)
      end).

t_count_peers(_) ->
    with_udp_server(
      fun(Srv, Port) ->
              {ok, Sock1} = gen_udp:open(0, [binary, {active, false}]),
              ok = udp_send_and_recv(Sock1, Port, <<"hello">>),
              {ok, Sock2} = gen_udp:open(0, [binary, {active, false}]),
              ok = udp_send_and_recv(Sock2, Port, <<"world">>),
              ?assertEqual(2, esockd_udp:count_peers(Srv))
      end).

t_peer_down(_) ->
    with_udp_server(
      fun(Srv, Port) ->
              {ok, Sock} = gen_udp:open(0, [binary, {active, false}]),
              ok = udp_send_and_recv(Sock, Port, <<"hello">>),
              ?assertEqual(1, esockd_udp:count_peers(Srv)),
              ok = gen_udp:send(Sock, {127,0,0,1}, Port, <<"stop">>),
              timer:sleep(100),
              ?assertEqual(0, esockd_udp:count_peers(Srv))
      end).

t_udp_error(_) ->
  with_udp_server(
    fun(Srv, Port) ->
      process_flag(trap_exit, true),
      {ok, Sock} = gen_udp:open(0, [binary, {active, false}]),
      ok = udp_send_and_recv(Sock, Port, <<"hello">>),
      ?assertEqual(1, esockd_udp:count_peers(Srv)),
      #state{sock = SrvSock, peers = Peers} = sys:get_state(Srv),
      ?assertEqual(2, maps:size(Peers)),
      erlang:send(Srv, {udp_error, SrvSock, unknown}),
      receive
        Msg ->
          ?assertMatch({'EXIT', _, {udp_error,unknown}}, Msg)
      after 1000 ->
        throw(udp_error_timeout)
      end,
      ?assertEqual(false, erlang:is_process_alive(Srv)),
      maps:foreach(fun(K, V) ->
        ?assertNot(is_pid(K) andalso erlang:is_process_alive(K)),
        ?assertNot(is_pid(V) andalso erlang:is_process_alive(V))
                   end, Peers)
    end).

t_health_check(_) ->
    with_udp_server(fun(_Srv, Port) ->
                            {ok, Sock} = gen_udp:open(0, [binary, {active, false}]),
                            ok = udp_send_and_recv(Sock, Port, <<"hello">>),
                           ok = udp_send_and_recv(Sock, Port, <<"request">>, <<"reply">>)
                    end,
                    [{health_check, #{request => <<"request">>, reply => <<"reply">>}}]).

udp_send_and_recv(Sock, Port, Data) ->
    udp_send_and_recv(Sock, Port, Data, Data).

%% Exercise both directions with the connection and its UDP proxy on different nodes.
t_remote_proxy_close(_) ->
    case code:ensure_loaded(peer) of
        {module, peer} -> remote_proxy_close();
        {error, nofile} -> {skip, peer_requires_otp_25}
    end.

remote_proxy_close() ->
    case node() of
        nonode@nohost ->
            _ = os:cmd("epmd -daemon"),
            {ok, _} = net_kernel:start([esockd_proxy_test, shortnames]);
        _ ->
            ok
    end,
    {ok, Peer, Remote} = peer:start_link(#{name => esockd_proxy_peer}),
    try
        {ok, Apps} = application:ensure_all_started(esockd),
        try check_remote_close(Remote)
        after lists:foreach(fun application:stop/1, lists:reverse(Apps))
        end
    after
        peer:stop(Peer)
    end.

check_remote_close(Remote) ->
    {Mod, Bin, File} = code:get_object_code(esockd_udp_proxy),
    {module, Mod} = rpc:call(Remote, code, load_binary, [Mod, File, Bin]),
    Owner = rpc:call(Remote, erlang, spawn, [timer, sleep, [infinity]]),
    Opts = #{owner => Owner, parent => self(), esockd_proxy_opts => #{connection_mod => ?MODULE}},
    {ok, Srv} = esockd_udp:server(test_proxy, {{127,0,0,1}, 0}, [
        {connection_mfargs, {esockd_udp_proxy, start_link, [Opts]}}
    ]),
    try
        #state{sock = Listener} = sys:get_state(Srv),
        {ok, Port} = inet:port(Listener),
        Proxy = attach_proxy(Port, Owner),
        ?assertEqual(ok, rpc:call(Remote, esockd_udp_proxy, close, [Proxy])),
        receive {closed, Proxy, Owner} -> ok after 3000 -> error(no_close) end,
        ?assertEqual(ok, rpc:call(Remote, esockd_udp_proxy, close, [Proxy]))
    after
        esockd_udp:stop(Srv)
    end.

attach_proxy(Port, Owner) ->
    {ok, Sock} = gen_udp:open(0, [binary]),
    try
        ok = gen_udp:send(Sock, {127,0,0,1}, Port, <<"hello">>),
        receive {dispatched, Pid, Owner} -> Pid after 3000 -> error(no_proxy) end
    after
        gen_udp:close(Sock)
    end.

%% UDP proxy callbacks used by the remote close case.
initialize(#{parent := Parent}) -> Parent.
get_connection_id(_, _, State, Data) -> {ok, Data, Data, State}.
find_or_create(_, _, _, #{owner := Owner}) -> {ok, Owner}.
dispatch(Owner, Parent, _) -> Parent ! {dispatched, self(), Owner}, ok.
close(Owner, Parent) -> Parent ! {closed, self(), Owner}, ok.

udp_send_and_recv(Sock, Port, Send, Recv) ->
    ok = gen_udp:send(Sock, {127,0,0,1}, Port, Send),
    {ok, {_Addr, Port, Recv}} = gen_udp:recv(Sock, 0),
    ok.

with_udp_server(TestFun) ->
    with_udp_server(TestFun, []).

with_udp_server(TestFun, ExtraOpts) ->
    dbg:tracer(),
    dbg:p(all, c),
    dbg:tpl({emqx_connection_sup, '_', '_'}, x),
    MFA = {?MODULE, udp_echo_init},
    {ok, Srv} = esockd_udp:server(test,
                                  {{127,0,0,1}, 6000},
                                  [{connection_mfargs, MFA}] ++ ExtraOpts),
    TestFun(Srv, 6000),
    is_process_alive(Srv) andalso (ok = esockd_udp:stop(Srv)).

udp_echo_init(Transport, Peer) ->
    {ok, spawn(fun() -> udp_echo_loop(Transport, Peer) end)}.

udp_echo_loop(Transport, Peer) ->
    receive
        {datagram, _From, <<"stop">>} ->
            exit(normal);
        {datagram, From, Packet} ->
            From ! {datagram, Peer, Packet},
            udp_echo_loop(Transport, Peer)
    end.

t_handle_call(_) ->
    {reply, ignore, state} = esockd_udp:handle_call(req, from, state).

t_handle_cast(_) ->
    {noreply, state} = esockd_udp:handle_cast(msg, state).

t_handle_info(_) ->
  {noreply, state} = esockd_udp:handle_info(info, state).

t_code_change(_) ->
    {ok, state} = esockd_udp:code_change(oldvsn, state, extra).
