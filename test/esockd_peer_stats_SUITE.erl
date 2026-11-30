%%--------------------------------------------------------------------
%% Copyright (c) 2026 EMQ Technologies Co., Ltd. All Rights Reserved.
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

-module(esockd_peer_stats_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("eunit/include/eunit.hrl").
-include_lib("common_test/include/ct.hrl").

-define(IP1, {192, 0, 2, 1}).
-define(IP2, {192, 0, 2, 2}).
-define(IP3, {192, 0, 2, 3}).
-define(LOCAL, {127, 0, 0, 1}).

all() -> esockd_ct:all(?MODULE).

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(esockd),
    Config.

end_per_suite(_Config) ->
    application:stop(esockd).

%% Start, count, stop, read after stop, clear.
t_api(_) ->
    Ref = {test, 7100},
    ?assertEqual({error, not_found}, esockd:get_peer_stats(Ref)),
    %% No collection: does nothing.
    ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
    ok = esockd:start_peer_stats(Ref, #{}),
    ?assertEqual({error, already_running}, esockd:start_peer_stats(Ref, #{})),
    ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
    ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
    ok = esockd:inc_peer_stats(Ref, ?IP2, auth_failed),
    {ok, R1} = esockd:get_peer_stats(Ref),
    ?assertMatch(#{state := running, stopped_at := undefined, peer_count := 2,
                   totals := #{banned := 2, auth_failed := 1}}, R1),
    ?assertEqual([{?IP1, #{banned => 2}}, {?IP2, #{auth_failed => 1}}],
                 maps:get(top, R1)),
    ok = esockd:stop_peer_stats(Ref),
    ok = esockd:stop_peer_stats(Ref),
    %% Stopped: not counted, but the data is kept.
    ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
    {ok, R2} = esockd:get_peer_stats(Ref),
    ?assertMatch(#{state := stopped, stopped_at := T} when is_integer(T), R2),
    ?assertEqual(maps:get(top, R1), maps:get(top, R2)),
    %% A new start discards the old data.
    ok = esockd:start_peer_stats(Ref, #{}),
    ?assertMatch({ok, #{state := running, peer_count := 0, top := [], totals := #{}}},
                 esockd:get_peer_stats(Ref)),
    ok = esockd:clear_peer_stats(Ref),
    ok = esockd:clear_peer_stats(Ref),
    ?assertEqual({error, not_found}, esockd:get_peer_stats(Ref)),
    ok = esockd:inc_peer_stats(Ref, ?IP1, banned).

t_invalid_opts(_) ->
    Ref = {test, 7101},
    ?assertEqual({error, {invalid_opts, #{duration => 0}}},
                 esockd:start_peer_stats(Ref, #{duration => 0})),
    ?assertEqual({error, not_found}, esockd:get_peer_stats(Ref)),
    ok = esockd:start_peer_stats(Ref, #{}),
    try
        ?assertEqual({error, {invalid_opts, #{top => 0}}},
                     esockd:get_peer_stats(Ref, #{top => 0})),
        ?assertEqual({error, {invalid_opts, #{sort_by => "x"}}},
                     esockd:get_peer_stats(Ref, #{sort_by => "x"}))
    after
        ok = esockd:clear_peer_stats(Ref)
    end.

%% A read that is scanning the table when the collection stops gets the
%% data of the stopped collection, not `not_found'.
t_read_during_stop(_) ->
    Ref = {test, 7104},
    N = 50000,
    ok = esockd:start_peer_stats(Ref, #{}),
    try
        ok = fill(Ref, N),
        {ok, R} = read_during(Ref, fun() -> ok = esockd:stop_peer_stats(Ref) end),
        ?assertMatch(#{state := stopped, peer_count := N, totals := #{banned := N}}, R)
    after
        ok = esockd:clear_peer_stats(Ref)
    end.

%% The same for the automatic stop.
t_read_during_expiry(_) ->
    Ref = {test, 7105},
    N = 50000,
    ok = esockd:start_peer_stats(Ref, #{duration => 600000}),
    try
        ok = fill(Ref, N),
        Expire = fun() ->
                         %% Fire the timer now, as when the duration ends.
                         #{Ref := #{timer := TRef}} = sys:get_state(esockd_peer_stats),
                         esockd_peer_stats ! {timeout, TRef, {stop, Ref}},
                         ok = wait_for(fun() -> state(Ref) =:= stopped end, 5000)
                 end,
        {ok, R} = read_during(Ref, Expire),
        ?assertMatch(#{state := stopped, peer_count := N}, R)
    after
        ok = esockd:clear_peer_stats(Ref)
    end.

%% A read that overlaps a clear gets `not_found'.
t_read_during_clear(_) ->
    Ref = {test, 7106},
    ok = esockd:start_peer_stats(Ref, #{}),
    ok = fill(Ref, 50000),
    ?assertEqual({error, not_found},
                 read_during(Ref, fun() -> ok = esockd:clear_peer_stats(Ref) end)).

%% The top list is limited at read time; the totals and the address count
%% still cover all addresses.
t_top(_) ->
    Ref = {test, 7102},
    ok = esockd:start_peer_stats(Ref, #{}),
    try
        Ips = [{192, 0, 2, I} || I <- lists:seq(1, 50)],
        %% Address I gets I `accepted' and 51 - I `banned'.
        lists:foreach(
          fun({_, _, _, I} = Ip) ->
                  [ok = esockd:inc_peer_stats(Ref, Ip, accepted) || _ <- lists:seq(1, I)],
                  [ok = esockd:inc_peer_stats(Ref, Ip, banned) || _ <- lists:seq(1, 51 - I)]
          end, Ips),
        ok = esockd:inc_peer_stats(Ref, {0, 0, 0, 0, 0, 0, 0, 1}, accepted),
        {ok, R1} = esockd:get_peer_stats(Ref, #{top => 3, sort_by => accepted}),
        ?assertMatch(#{peer_count := 51, totals := #{accepted := 1276, banned := 1275}}, R1),
        ?assertEqual([{{192, 0, 2, 50}, #{accepted => 50, banned => 1}},
                      {{192, 0, 2, 49}, #{accepted => 49, banned => 2}},
                      {{192, 0, 2, 48}, #{accepted => 48, banned => 3}}],
                     maps:get(top, R1)),
        {ok, R2} = esockd:get_peer_stats(Ref, #{top => 2, sort_by => banned}),
        ?assertEqual([{192, 0, 2, 1}, {192, 0, 2, 2}], [Ip || {Ip, _} <- maps:get(top, R2)]),
        %% `total' is 51 for every IPv4 address; ties go to the higher address.
        {ok, R3} = esockd:get_peer_stats(Ref, #{top => 1}),
        ?assertEqual([{192, 0, 2, 50}], [Ip || {Ip, _} <- maps:get(top, R3)]),
        %% A tag that no address has: all score 0.
        {ok, R4} = esockd:get_peer_stats(Ref, #{top => 100, sort_by => nothing}),
        ?assertEqual(51, length(maps:get(top, R4)))
    after
        ok = esockd:clear_peer_stats(Ref)
    end.

t_auto_stop(_) ->
    Ref = {test, 7103},
    ok = esockd:start_peer_stats(Ref, #{duration => 50}),
    try
        ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
        ok = wait_for(fun() ->
                              {ok, #{state := S}} = esockd:get_peer_stats(Ref),
                              S =:= stopped
                      end, 5000),
        ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
        {ok, R} = esockd:get_peer_stats(Ref),
        ?assertEqual([{?IP1, #{banned => 1}}], maps:get(top, R)),
        %% Can start again after it stopped by itself.
        ok = esockd:start_peer_stats(Ref, #{})
    after
        ok = esockd:clear_peer_stats(Ref)
    end.

t_tcp_listener(_) ->
    Port = 7110,
    {ok, _} = esockd:open(echo, Port, listener_opts()),
    try
        check_listener(Port)
    after
        ok = esockd:close(echo, Port)
    end.

%% Acceptors started while a collection runs (here by set_options) count too.
t_acceptor_restart(_) ->
    Port = 7113,
    Ref = {echo, Port},
    {ok, _} = esockd:open(echo, Port, [{acceptors, 2}, {connection_mfargs, echo_server}]),
    try
        ok = esockd:start_peer_stats(Ref, #{}),
        ok = esockd:set_options(Ref, [{acceptors, 3}]),
        Socks = [connect(Port) || _ <- lists:seq(1, 5)],
        ok = wait_for(fun() -> local_counts(Ref) =:= #{accepted => 5} end, 5000),
        [gen_tcp:close(S) || S <- Socks]
    after
        ok = esockd:clear_peer_stats(Ref),
        ok = esockd:close(echo, Port)
    end.

t_tcpsocket_listener(_) ->
    Port = 7111,
    {ok, _} = esockd:open_tcpsocket(echo, Port, listener_opts()),
    try
        check_listener(Port)
    after
        ok = esockd:close(echo, Port)
    end.

%% With a tarpit, a refused socket is counted under the tarpit tag.
t_tarpit(_) ->
    Port = 7112,
    {ok, _} = esockd:open(echo, Port,
                          [{tarpit, #{size => 10, delay => 60000}} | listener_opts()]),
    Ref = {echo, Port},
    try
        ok = esockd:start_peer_stats(Ref, #{}),
        Socks = [connect(Port) || _ <- lists:seq(1, 3)],
        Want = #{accepted => 1, closed_rate_limited_tarpit => 2},
        ok = wait_for(fun() -> local_counts(Ref) =:= Want end, 5000),
        [gen_tcp:close(S) || S <- Socks]
    after
        ok = esockd:clear_peer_stats(Ref),
        ok = esockd:close(echo, Port)
    end.

%% With proxy protocol, an accepted socket is counted under the source
%% address from the header. A refused socket, and one whose header cannot be
%% read (an upgrade error), is counted under the proxy's address.
t_proxy_protocol_tcp(_) ->
    check_proxy_protocol(7120, open).

t_proxy_protocol_tcpsocket(_) ->
    check_proxy_protocol(7121, open_tcpsocket).

check_proxy_protocol(Port, OpenFun) ->
    Ref = {echo, Port},
    {ok, _} = esockd:OpenFun(echo, Port,
                             [{proxy_protocol, true},
                              {proxy_protocol_timeout, 5000},
                              {acceptors, 1},
                              %% The 1st and 2nd sockets are accepted, the next ones refused.
                              {limiter, #{module => esockd_limiter,
                                          capacity => 3, interval => 60}},
                              {connection_mfargs, echo_server}]),
    try
        ok = esockd:start_peer_stats(Ref, #{}),
        %% PPv2, TCP over IPv4, source 127.50.210.1.
        Sock1 = connect(Port),
        ok = gen_tcp:send(Sock1, <<13,10,13,10,0,13,10,81,85,73,84,10,33,17,0,
                                   12,127,50,210,1,210,21,16,142,250,32,1,181>>),
        ok = gen_tcp:send(Sock1, <<"Hello">>),
        {ok, <<"Hello">>} = gen_tcp:recv(Sock1, 0, 5000),
        %% Not a proxy protocol header.
        Sock2 = connect(Port),
        ok = gen_tcp:send(Sock2, <<"GET / HTTP/1.1\r\n">>),
        {error, closed} = gen_tcp:recv(Sock2, 0, 5000),
        Sock3 = connect(Port),
        Want = [{{127, 0, 0, 1}, #{closed_upgrade_error => 1, closed_rate_limited => 1}},
                {{127, 50, 210, 1}, #{accepted => 1}}],
        ok = wait_for(fun() ->
                              {ok, #{top := Top}} = esockd:get_peer_stats(Ref),
                              lists:sort(Top) =:= Want
                      end, 5000),
        ?assertMatch(#{accepted := 2, closed_rate_limited := 1},
                     maps:from_list(esockd:get_stats(Ref))),
        [gen_tcp:close(S) || S <- [Sock1, Sock2, Sock3]]
    after
        ok = esockd:clear_peer_stats(Ref),
        ok = esockd:close(echo, Port)
    end.

%% A connection that waits for its proxy protocol header when the collection
%% stops does not change the stopped result.
t_frozen_after_stop_tcp(_) ->
    check_frozen(7122, open, stop).

t_frozen_after_stop_tcpsocket(_) ->
    check_frozen(7123, open_tcpsocket, stop).

t_frozen_after_expiry_tcp(_) ->
    check_frozen(7124, open, expire).

t_frozen_after_expiry_tcpsocket(_) ->
    check_frozen(7125, open_tcpsocket, expire).

check_frozen(Port, OpenFun, How) ->
    Ref = {echo, Port},
    {ok, _} = esockd:OpenFun(echo, Port,
                             [{proxy_protocol, true},
                              {proxy_protocol_timeout, 10000},
                              {connection_mfargs, echo_server}]),
    try
        Duration = case How of
                       stop -> 60000;
                       expire -> 300
                   end,
        ok = esockd:start_peer_stats(Ref, #{duration => Duration}),
        Sock = connect(Port),
        %% The connection process is started and waits for the header.
        ok = wait_for(fun() ->
                              #{accepted := N} = maps:from_list(esockd:get_stats(Ref)),
                              N =:= 1
                      end, 5000),
        case How of
            stop -> ok = esockd:stop_peer_stats(Ref);
            expire -> ok
        end,
        ok = wait_for(fun() ->
                              {ok, #{state := S}} = esockd:get_peer_stats(Ref),
                              S =:= stopped
                      end, 5000),
        {ok, R1} = esockd:get_peer_stats(Ref),
        ok = gen_tcp:send(Sock, <<13,10,13,10,0,13,10,81,85,73,84,10,33,17,0,
                                  12,127,50,210,1,210,21,16,142,250,32,1,181>>),
        ok = gen_tcp:send(Sock, <<"Hello">>),
        {ok, <<"Hello">>} = gen_tcp:recv(Sock, 0, 5000),
        ?assertMatch(#{totals := T, top := []} when map_size(T) =:= 0, R1),
        ?assertEqual({ok, R1}, esockd:get_peer_stats(Ref)),
        gen_tcp:close(Sock)
    after
        ok = esockd:clear_peer_stats(Ref),
        ok = esockd:close(echo, Port)
    end.

%%--------------------------------------------------------------------
%% Helpers
%%--------------------------------------------------------------------

listener_opts() ->
    [{acceptors, 1},
     {limiter, #{module => esockd_limiter,
                 %% The first consume that leaves 0 tokens pauses for 60 s,
                 %% so the 1st socket is accepted and the next ones refused.
                 capacity => 2, interval => 60}},
     {connection_mfargs, echo_server}].

%% The first socket is accepted and the next ones are closed by the rate
%% limit. The caller's own tag is counted next to the acceptor's tags.
check_listener(Port) ->
    Ref = {echo, Port},
    ok = esockd:start_peer_stats(Ref, #{}),
    try
        Socks = [connect(Port) || _ <- lists:seq(1, 3)],
        ok = esockd:inc_peer_stats(Ref, ?LOCAL, banned),
        Want = #{accepted => 1, closed_rate_limited => 2, banned => 1},
        ok = wait_for(fun() -> local_counts(Ref) =:= Want end, 5000),
        Stats = maps:from_list(esockd:get_stats(Ref)),
        ?assertMatch(#{accepted := 1, closed_rate_limited := 2}, Stats),
        %% Stopped: the acceptors no longer count.
        ok = esockd:stop_peer_stats(Ref),
        Sock4 = connect(Port),
        ok = wait_for(fun() ->
                              #{closed_rate_limited := N} = maps:from_list(esockd:get_stats(Ref)),
                              N =:= 3
                      end, 5000),
        ?assertEqual(Want, local_counts(Ref)),
        [gen_tcp:close(S) || S <- [Sock4 | Socks]]
    after
        ok = esockd:clear_peer_stats(Ref)
    end.

connect(Port) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    Sock.

%% N distinct addresses, one `banned' each.
fill(Ref, N) ->
    lists:foreach(
      fun(I) ->
              Ip = {10, I bsr 16, (I bsr 8) band 255, I band 255},
              ok = esockd:inc_peer_stats(Ref, Ip, banned)
      end, lists:seq(1, N)).

state(Ref) ->
    {ok, #{state := S}} = esockd:get_peer_stats(Ref),
    S.

%% Start a read, suspend the reader inside its table scan, run Fun, then let
%% the reader finish. Returns the result of the read.
read_during(Ref, Fun) ->
    Self = self(),
    Reader = spawn_link(fun() ->
                                receive go -> ok end,
                                Self ! {read, self(), esockd:get_peer_stats(Ref, #{top => 1})}
                        end),
    MFA = {esockd_peer_stats, scan_row, 2},
    1 = erlang:trace(Reader, true, [call]),
    _ = erlang:trace_pattern(MFA, true, [local]),
    Reader ! go,
    receive {trace, Reader, call, {esockd_peer_stats, scan_row, _}} -> ok
    after 5000 -> ct:fail(scan_not_started)
    end,
    true = erlang:suspend_process(Reader),
    _ = erlang:trace_pattern(MFA, false, [local]),
    1 = erlang:trace(Reader, false, [call]),
    flush_trace(Reader),
    %% The reader is still in the scan of the first table.
    receive {read, Reader, Early} -> ct:fail({scan_finished_too_soon, Early})
    after 0 -> ok
    end,
    try Fun()
    after true = erlang:resume_process(Reader)
    end,
    receive {read, Reader, Result} -> Result
    after 5000 -> ct:fail(read_timeout)
    end.

flush_trace(Pid) ->
    receive {trace, Pid, call, _} -> flush_trace(Pid)
    after 0 -> ok
    end.

local_counts(Ref) ->
    {ok, #{top := Top}} = esockd:get_peer_stats(Ref),
    proplists:get_value(?LOCAL, Top, #{}).

wait_for(Fun, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    wait_for_loop(Fun, Deadline).

wait_for_loop(Fun, Deadline) ->
    case Fun() of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true ->
                    {error, timeout};
                false ->
                    receive after 10 -> ok end,
                    wait_for_loop(Fun, Deadline)
            end
    end.
