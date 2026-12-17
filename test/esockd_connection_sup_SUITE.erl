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

-module(esockd_connection_sup_SUITE).

-compile(export_all).
-compile(nowarn_export_all).

-include_lib("eunit/include/eunit.hrl").

all() -> esockd_ct:all(?MODULE).

t_start_connection(_) ->
    with_conn_sup([{max_connections, 1024}],
                  fun(ConnSup) ->
                          {ok, ConnPid} = esockd_connection_sup:start_connection(ConnSup, ?MODULE, sock, []),
                          ?assert(is_process_alive(ConnPid))
                  end).

t_shutdown_connection_count(_) ->
    StartThenShutdown =
        fun(ConnSup, Reason) ->
                {ok, ConnPid} = esockd_connection_sup:start_connection(ConnSup, ?MODULE, sock, []),
                ?assert(is_process_alive(ConnPid)),
                _ = monitor(process, ConnPid),
                ConnPid ! {shutdown, Reason},
                ConnPid
        end,
    WaitDown =
        fun(ConnPid, ExpectedReason) ->
                receive
                    {'DOWN', _, _, ConnPid, Reason} ->
                        ?assertEqual({shutdown, ExpectedReason}, Reason)
                    after
                        1000 ->
                            error(timeout)
               end
        end,
    with_conn_sup([{max_connections, 1024}],
                  fun(ConnSup) ->
                          Reason1 = {ssl_error, bar},
                          Reason2 = #{shutdown_count => foo, reason => bar},
                          %% Not counted, the same as `normal'.
                          Reason3 = normal,
                          Pid1 = StartThenShutdown(ConnSup, Reason1),
                          Pid2 = StartThenShutdown(ConnSup, Reason2),
                          Pid3 = StartThenShutdown(ConnSup, Reason3),
                          WaitDown(Pid1, Reason1),
                          WaitDown(Pid2, Reason2),
                          WaitDown(Pid3, Reason3),
                          Counts = esockd_connection_sup:get_shutdown_count(ConnSup),
                          ?assertEqual([{foo, 1}, {ssl_error, 1}], lists:sort(Counts))
                  end).

%% A connection that exits with an unidentified `{shutdown, Reason}' is
%% reported at error level, unless `classify_shutdown' returns an atom for
%% it: then that atom is counted, and nothing is reported.
t_classify_shutdown(_) ->
    Classify = fun({closed, _}) -> closed;
                  ({bad, _}) -> "not an atom"
               end,
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{pid => self()}}),
    try
        ?assertEqual({not_reported, [{closed, 1}]},
                     shutdown_report([{classify_shutdown, Classify}], {closed, "by peer"})),
        %% The classifier raises.
        ?assertEqual({reported, []},
                     shutdown_report([{classify_shutdown, Classify}], {other, x})),
        %% The classifier returns a non-atom.
        ?assertEqual({reported, []},
                     shutdown_report([{classify_shutdown, Classify}], {bad, x})),
        %% No classifier.
        ?assertEqual({reported, []}, shutdown_report([], {closed, "by peer"})),
        %% Set on a running supervisor.
        ?assertEqual({not_reported, [{closed, 1}]},
                     shutdown_report([], {closed, "by peer"},
                                     [{classify_shutdown, Classify}]))
    after
        logger:remove_handler(?MODULE)
    end.

shutdown_report(Opts, Reason) ->
    shutdown_report(Opts, Reason, []).

shutdown_report(Opts, Reason, SetOpts) ->
    Self = self(),
    with_conn_sup([{max_connections, 1024} | Opts],
                  fun(ConnSup) ->
                          ok = esockd_connection_sup:set_options(ConnSup, SetOpts),
                          {ok, ConnPid} = esockd_connection_sup:start_connection(ConnSup, ?MODULE, sock, []),
                          MRef = monitor(process, ConnPid),
                          ConnPid ! {shutdown, Reason},
                          receive {'DOWN', MRef, process, ConnPid, _} -> ok end,
                          %% The supervisor handles the 'EXIT' before this call.
                          Counts = esockd_connection_sup:get_shutdown_count(ConnSup),
                          Result = receive
                                       {logged, ConnSup, _} -> reported
                                   after 200 ->
                                       not_reported
                                   end,
                          Self ! {?FUNCTION_NAME, {Result, Counts}}
                  end),
    receive {?FUNCTION_NAME, Result} -> Result end.

%% When the listener closes, a connection can exit with a `{shutdown, Reason}'
%% of its own, as a Cowboy connection does. The supervisor counts nothing
%% then, but it must not report a reason that `classify_shutdown' names.
%% It must still report the reasons that it cannot name. This holds for a
%% connection that exits on the shutdown signal, and for one that exited
%% before the supervisor started to close.
t_classify_shutdown_on_close(_) ->
    Classify = fun({stop, _}) -> stopped;
                  ({bad, _}) -> "not an atom"
               end,
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{pid => self()}}),
    try
        Opts = [{classify_shutdown, Classify}],
        ?assertEqual(not_reported, close_report(Opts, on_signal, {shutdown, {stop, x}})),
        ?assertEqual(not_reported, close_report(Opts, exited, {shutdown, {stop, x}})),
        ?assertEqual(not_reported, close_report(Opts, exited, closed)),
        %% The classifier raises, or returns a non-atom.
        ?assertEqual(reported, close_report(Opts, on_signal, {shutdown, {other, x}})),
        ?assertEqual(reported, close_report(Opts, exited, {shutdown, {bad, x}})),
        %% No classifier.
        ?assertEqual(reported, close_report([], on_signal, {shutdown, {stop, x}})),
        ?assertEqual(reported, close_report([], exited, {shutdown, {stop, x}})),
        %% Not a shutdown.
        ?assertEqual(reported, close_report(Opts, on_signal, {crash, x})),
        ?assertEqual(reported, close_report(Opts, exited, {crash, x}))
    after
        logger:remove_handler(?MODULE)
    end.

%% Start a connection, close the supervisor, and tell whether the
%% supervisor reported an error.
%% on_signal: the connection traps exits, and exits with `Exit' when the
%% supervisor stops it.
%% exited: the connection exits with `Exit', and the supervisor closes
%% before it handles the 'EXIT'.
close_report(Opts, When, Exit) ->
    {ok, ConnSup} = esockd_connection_sup:start_link([{connection_mfargs, echo_server},
                                                      {max_connections, 1024},
                                                      {shutdown, 5000} | Opts]),
    {ok, ConnPid} = esockd_connection_sup:start_connection(ConnSup, ?MODULE, sock, []),
    MRef = monitor(process, ConnPid),
    case When of
        on_signal ->
            ConnPid ! {trap_exit, Exit, self()},
            receive {trapping, ConnPid} -> ok end,
            ok = esockd_connection_sup:stop(ConnSup);
        exited ->
            %% A suspended supervisor leaves the 'EXIT' in its queue,
            %% but it still handles the stop request.
            ok = sys:suspend(ConnSup),
            ConnPid ! {exit, Exit},
            receive {'DOWN', MRef, process, ConnPid, _} -> ok end,
            wait_queued(ConnSup, {'EXIT', ConnPid, Exit}),
            ok = esockd_connection_sup:stop(ConnSup)
    end,
    receive
        {logged, ConnSup, _} -> reported
    after 200 ->
        not_reported
    end.

wait_queued(Pid, Msg) ->
    {messages, Msgs} = process_info(Pid, messages),
    case lists:member(Msg, Msgs) of
        true -> ok;
        false -> timer:sleep(1), wait_queued(Pid, Msg)
    end.

%% A connection that does not stop within the shutdown time is killed,
%% and reported once, with every killed connection.
t_close_kills_stalled(_) ->
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{pid => self()}}),
    try
        lists:foreach(
          fun(N) ->
                  {ok, ConnSup} = esockd_connection_sup:start_link([{connection_mfargs, echo_server},
                                                                    {max_connections, 1024},
                                                                    {shutdown, 100}]),
                  Pids = [begin
                              {ok, P} = esockd_connection_sup:start_connection(ConnSup, ?MODULE, sock, []),
                              P ! {stall, self()},
                              receive {stalled, P} -> P end
                          end || _ <- lists:seq(1, N)],
                  ok = esockd_connection_sup:stop(ConnSup),
                  Report = receive {logged, ConnSup, R} -> R after 200 -> not_reported end,
                  ?assertMatch([_ | _], Report, N),
                  ?assertEqual({N, connection_shutdown_error, killed},
                               {N, proplists:get_value(errorContext, Report),
                                proplists:get_value(reason, Report)}),
                  Offender = proplists:get_value(offender, Report),
                  ?assertEqual({N, lists:sort(Pids)},
                               {N, lists:sort(proplists:get_value(pid, Offender))}),
                  ?assertEqual({N, nothing_else},
                               {N, receive {logged, ConnSup, _} = M -> M after 0 -> nothing_else end})
          end, [1, 3])
    after
        logger:remove_handler(?MODULE)
    end.

%% A running supervisor reports an unidentified shutdown with the reason
%% inside `{shutdown, _}', and a crash with its whole reason. It does not
%% report `{shutdown, normal}', which a Cowboy HTTP/1.1 connection exits
%% with when it closes the connection after the last request.
t_shutdown_report_reason(_) ->
    ok = logger:add_handler(?MODULE, ?MODULE, #{config => #{pid => self()}}),
    try
        ?assertEqual({connection_shutdown, {other, x}},
                     runtime_report({shutdown, {other, x}})),
        ?assertEqual({connection_crashed, {crash, x}},
                     runtime_report({crash, x})),
        ?assertEqual(not_reported, runtime_report({shutdown, normal}))
    after
        logger:remove_handler(?MODULE)
    end.

%% The error context and reason that a running supervisor reports when its
%% connection exits with `Exit'.
runtime_report(Exit) ->
    {ok, ConnSup} = esockd_connection_sup:start_link([{connection_mfargs, echo_server},
                                                      {max_connections, 1024}]),
    {ok, ConnPid} = esockd_connection_sup:start_connection(ConnSup, ?MODULE, sock, []),
    MRef = monitor(process, ConnPid),
    ConnPid ! {exit, Exit},
    receive {'DOWN', MRef, process, ConnPid, _} -> ok end,
    %% The supervisor handles the 'EXIT' before this call.
    _ = esockd_connection_sup:get_shutdown_count(ConnSup),
    Result = receive
                 {logged, ConnSup, Report} ->
                     {proplists:get_value(errorContext, Report),
                      proplists:get_value(reason, Report)}
             after 200 ->
                 not_reported
             end,
    ok = esockd_connection_sup:stop(ConnSup),
    Result.

t_classify_shutdown_bad_value(_) ->
    process_flag(trap_exit, true),
    ?assertEqual({error, {bad_classify_shutdown, foo}},
                 esockd_connection_sup:start_link([{connection_mfargs, echo_server},
                                                   {max_connections, 1024},
                                                   {classify_shutdown, foo}])),
    with_conn_sup([{max_connections, 1024}],
                  fun(ConnSup) ->
                          ?assertEqual({error, bad_classify_shutdown},
                                       esockd_connection_sup:set_options(
                                         ConnSup, [{classify_shutdown, fun() -> x end}])),
                          ?assertEqual(undefined,
                                       proplists:get_value(classify_shutdown,
                                                           esockd_connection_sup:get_options(ConnSup)))
                  end).

%% logger handler callback
log(#{level := error, msg := {report, #{report := Report}}, meta := #{pid := Pid}},
    #{config := #{pid := TestPid}}) ->
    TestPid ! {logged, Pid, Report};
log(#{level := error, meta := #{pid := Pid}}, #{config := #{pid := TestPid}}) ->
    TestPid ! {logged, Pid, undefined};
log(_Event, _Config) ->
    ok.

t_allow_deny(_) ->
    AccessRules = [{allow, "192.168.1.0/24"}],
    with_conn_sup([{access_rules, AccessRules}],
                  fun(ConnSup) ->
                          ?assertEqual([{allow, "192.168.1.0/24"}],
                                       esockd_connection_sup:access_rules(ConnSup)),
                          ok = esockd_connection_sup:allow(ConnSup, "10.10.0.0/16"),
                          ok = esockd_connection_sup:deny(ConnSup, "172.16.1.1/16"),
                          ?assertEqual([{deny,  "172.16.0.0/16"},
                                        {allow, "10.10.0.0/16"},
                                        {allow, "192.168.1.0/24"}
                                       ], esockd_connection_sup:access_rules(ConnSup))
                  end).

t_get_shutdown_count(_) ->
    with_conn_sup([{max_connections, 1024}],
                  fun(ConnSup) ->
                          ?assertEqual([], esockd_connection_sup:get_shutdown_count(ConnSup))
                  end).

t_count_connections(_) ->
    with_conn_sup([{max_connections, 1024}],
                  fun(ConnSup) ->
                          ?assertEqual(0, esockd_connection_sup:count_connections(ConnSup))
                  end).

t_get_set_max_connections(_) ->
    with_conn_sup([{max_connections, 100}],
                  fun(ConnSup) ->
                          ?assertEqual(100, esockd_connection_sup:get_max_connections(ConnSup)),
                          ok = esockd_connection_sup:set_options(ConnSup, [{max_connections, 200}]),
                          ?assertEqual(200, esockd_connection_sup:get_max_connections(ConnSup))
                  end).

t_handle_unexpected(_) ->
    {reply, ignore, state} = esockd_connection_sup:handle_call(req, from, state),
    {noreply, state} = esockd_connection_sup:handle_cast(msg, state),
    {noreply, state} = esockd_connection_sup:handle_info(info, state).

with_conn_sup(Opts, Fun) ->
    {ok, ConnSup} = esockd_connection_sup:start_link([{connection_mfargs, echo_server} | Opts]),
    Fun(ConnSup),
    ok = esockd_connection_sup:stop(ConnSup).

%% Transport

peername(_Sock) -> {ok, {{127,0,0,1}, 3456}}.

recv(_Sock, _Len) ->
    receive
        {shutdown, Reason} -> {shutdown, Reason};
        {trap_exit, Exit, From} ->
            %% Exit with `Exit' when the supervisor stops this connection.
            process_flag(trap_exit, true),
            From ! {trapping, self()},
            receive {'EXIT', _, _} -> exit(Exit) end;
        {exit, Exit} -> exit(Exit);
        {stall, From} ->
            %% Ignore the shutdown signal, until killed.
            process_flag(trap_exit, true),
            From ! {stalled, self()},
            receive after infinity -> ok end
    after 100 ->
        {ok, <<"Hi">>}
    end.

send(_Sock, _Data) -> ok.

ready(_ConnPid, _Sock, []) -> ok.

wait(_Sock) -> {ok, _Sock}.

controlling_process(_Sock, _ConnPid) -> ok.
