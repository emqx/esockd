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
    ?assertMatch(#{state := running, stopped_at := undefined, max_entries := 100000,
                   overflow := #{}}, R1),
    ?assertEqual(#{?IP1 => #{banned => 2}, ?IP2 => #{auth_failed => 1}},
                 maps:get(peers, R1)),
    ok = esockd:stop_peer_stats(Ref),
    ok = esockd:stop_peer_stats(Ref),
    %% Stopped: not counted, but the data is kept.
    ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
    {ok, R2} = esockd:get_peer_stats(Ref),
    ?assertMatch(#{state := stopped, stopped_at := T} when is_integer(T), R2),
    ?assertEqual(maps:get(peers, R1), maps:get(peers, R2)),
    %% A new start discards the old data.
    ok = esockd:start_peer_stats(Ref, #{}),
    ?assertMatch({ok, #{state := running, peers := P}} when map_size(P) =:= 0,
                 esockd:get_peer_stats(Ref)),
    ok = esockd:clear_peer_stats(Ref),
    ok = esockd:clear_peer_stats(Ref),
    ?assertEqual({error, not_found}, esockd:get_peer_stats(Ref)),
    ok = esockd:inc_peer_stats(Ref, ?IP1, banned).

t_invalid_opts(_) ->
    Ref = {test, 7101},
    ?assertEqual({error, {invalid_opts, #{duration => 0}}},
                 esockd:start_peer_stats(Ref, #{duration => 0})),
    ?assertEqual({error, {invalid_opts, #{max_entries => infinity}}},
                 esockd:start_peer_stats(Ref, #{max_entries => infinity})),
    ?assertEqual({error, not_found}, esockd:get_peer_stats(Ref)).

%% When the table is full, new addresses are counted in `overflow'.
t_overflow(_) ->
    Ref = {test, 7102},
    ok = esockd:start_peer_stats(Ref, #{max_entries => 2}),
    try
        ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
        ok = esockd:inc_peer_stats(Ref, ?IP2, banned),
        %% Full: a new address goes to overflow, a known one still counts.
        ok = esockd:inc_peer_stats(Ref, ?IP3, banned),
        ok = esockd:inc_peer_stats(Ref, ?IP3, accepted),
        ok = esockd:inc_peer_stats(Ref, ?IP1, banned),
        {ok, R} = esockd:get_peer_stats(Ref),
        ?assertEqual(#{?IP1 => #{banned => 2}, ?IP2 => #{banned => 1}},
                     maps:get(peers, R)),
        %% The overflow rows can take the table over max_entries.
        ?assertEqual(#{banned => 1, accepted => 1}, maps:get(overflow, R))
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
        ?assertEqual(#{?IP1 => #{banned => 1}}, maps:get(peers, R)),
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
        [gen_tcp:close(S) || S <- Socks]
    after
        ok = esockd:clear_peer_stats(Ref)
    end.

connect(Port) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    Sock.

local_counts(Ref) ->
    {ok, #{peers := Peers}} = esockd:get_peer_stats(Ref),
    maps:get(?LOCAL, Peers, #{}).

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
