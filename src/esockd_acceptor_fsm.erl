%%--------------------------------------------------------------------
%% Copyright (c) 2020-2025 EMQ Technologies Co., Ltd. All Rights Reserved.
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

-module(esockd_acceptor_fsm).

-behaviour(gen_statem).

-include("esockd.hrl").

-export([start_link/7]).

-export([set_peer_stats/2]).

%% state callbacks
-export([handle_event/4]).

%% The state diagram:
%%   init
%%     |   +---------------------+
%%     |   |                     |
%%   +-V---v-----+      +--------+----------+
%%   |  waiting  +----->+ accepting-waiting |
%%   +-+----^----+      +--------+----------+
%%     |    |                    |
%%     |    +--------------+     |
%%     |                   |     |
%%     |                 +-+-----v------+
%%     +---------------->+  suspending  +<-----------+
%%                       +--------------+            |
%%                               |                   |
%%                               |                   |
%%                    +----------v-----------+       |
%%                    | accepting-suspending +-------+
%%                    +----------------------+

%% gen_statem Callbacks
-export([
    init/1,
    callback_mode/0,
    terminate/3,
    code_change/4
]).

%% time to suspend if system-limit reached (emfile/enfile)
-define(SYS_LIMIT_SUSPEND_MS, 1000).

-record(d, {
    listener_ref :: esockd:listener_ref(),
    modctx :: {module(), _Ctx},
    %% As given at start, and as passed to the connection: with the peer
    %% stats table added to the proxy protocol upgrade, while a collection runs.
    upgrade_funs0 :: [esockd:sock_fun()],
    upgrade_funs :: [esockd:sock_fun()],
    %% With proxy protocol, the connection process counts an accepted socket
    %% in the peer stats, under the source address from the header.
    proxy_protocol :: boolean(),
    conn_limiter :: undefined | esockd_generic_limiter:limiter(),
    tarpit :: undefined | esockd_tarpit:handle(),
    %% Set while a peer stats collection runs for the listener.
    peer_stats :: undefined | esockd_peer_stats:tab(),
    listener :: pid(),
    conn_sup :: pid()
                %% NOTE: Only for tests
                | {function(), [term()]}
}).

%% @doc Start an acceptor
-spec start_link(
    esockd:listener_ref(),
    pid(),
    {module(), _Options},
    [esockd:sock_fun()],
    esockd_generic_limiter:limiter(),
    undefined | esockd_tarpit:handle(),
    _ListenSocket
) ->
    {ok, pid()} | {error, term()}.
start_link(ListenerRef, ConnSup, ModOpts, UpgradeFuns, Limiter, Tarpit, LSock) ->
    gen_statem:start_link(
        ?MODULE,
        [ListenerRef, ConnSup, ModOpts, UpgradeFuns, Limiter, Tarpit, LSock],
        []
    ).

%% @doc Start or stop counting accepted sockets by peer address.
%% Called by esockd_peer_stats.
-spec set_peer_stats(pid(), undefined | esockd_peer_stats:tab()) -> ok.
set_peer_stats(Acceptor, Tab) ->
    gen_statem:cast(Acceptor, {set_peer_stats, Tab}).

%%--------------------------------------------------------------------
%% gen_server callbacks
%%--------------------------------------------------------------------

callback_mode() ->
    handle_event_function.

init([ListenerRef, ConnSup, {Mod, Opts}, UpgradeFuns, Limiter, Tarpit, LSock]) ->
    _ = erlang:process_flag(trap_exit, true),
    {_Mod, Listener} = esockd_server:get_listener_prop(ListenerRef, listener),
    Ctx = Mod:init(LSock, Opts),
    PeerStats = esockd_peer_stats:lookup(ListenerRef),
    D0 = #d{
        listener_ref = ListenerRef,
        modctx = {Mod, Ctx},
        upgrade_funs0 = UpgradeFuns,
        upgrade_funs = UpgradeFuns,
        proxy_protocol = lists:any(fun is_proxy_upgrade/1, UpgradeFuns),
        conn_limiter = Limiter,
        tarpit = Tarpit,
        listener = Listener,
        conn_sup = ConnSup
    },
    %% A collection can be running already, e.g. after a restart.
    D = set_peer_stats_tab(D0, PeerStats),
    {ok, waiting, D, {next_event, internal, accept}}.

handle_event(internal, accept, State, D) when State =:= waiting orelse
                                              State =:= suspending ->
    case async_accept(State, D) of
        {ok, Sock} ->
            handle_accepted(Sock, State, D);
        {async, Ref} ->
            {next_state, {accepting, Ref, State}, D};
        {error, econnaborted} ->
            inc_stats(D, econnaborted),
            {keep_state, D, {next_event, internal, accept}};
        {error, closed} ->
            listener_socket_closed(D);
        {error, Reason} ->
            {stop, Reason, D}
    end;
handle_event(info, Message, State = {accepting, Ref, InState}, D) ->
    case async_accept_result(Message, Ref, D) of
        {ok, Sock} ->
            handle_accepted(Sock, InState, D);
        {error, closed} ->
            %% The listen socket is closed, no client socket to count.
            listener_socket_closed(D);
        {error, Reason} ->
            inc_stats(D, Reason),
            handle_socket_error(Reason, InState, D);
        {async, NRef} ->
            {next_state, {accepting, NRef, InState}, D};
        Info ->
            handle_info(info, Info, State, D)
    end;
handle_event(cast, {set_peer_stats, Tab}, _State, D) ->
    {keep_state, set_peer_stats_tab(D, Tab)};
handle_event({timeout, cooldown}, begin_waiting, {accepting, Ref, suspending}, D) ->
    {next_state, {accepting, Ref, waiting}, D};
handle_event({timeout, cooldown}, begin_waiting, suspending, D) ->
    enter_waiting(D);
handle_event(Type, Content, State, D) ->
    handle_info(Type, Content, State, D).

handle_info(info, {'EXIT', Port, _Reason}, _State, _D) when is_port(Port) ->
    %% An accepted socket stays linked to the acceptor until it is handed
    %% over to the connection process. When the acceptor closes the socket
    %% itself, fast_close/1 waits only 1 ms for this exit signal, so it can
    %% arrive later. A socket held in the tarpit stays linked too, and the
    %% tarpit closes it. The socket is already closed.
    keep_state_and_data;
handle_info(Type, Content, State, _D) ->
    logger:log(warning, #{msg => "esockd_acceptor_fsm_unhandled_event",
                          state => State,
                          event_type => Type,
                          event_content => Content}),
    keep_state_and_data.

handle_accepted(Sock, waiting, D = #d{conn_limiter = Limiter}) ->
    %% Read the peer address first: the socket can be closed below.
    Peer = peer_stats_peer(D, Sock),
    case esockd_generic_limiter:consume(1, Limiter) of
        {ok, NLimiter} ->
            ND = D#d{conn_limiter = NLimiter},
            ok = count(ND, Peer, handle_socket(Sock, ND)),
            enter_waiting(ND);
        {pause, PauseTime, NLimiter} ->
            ok = count(D, Peer, refuse(D, Sock)),
            ND = D#d{conn_limiter = NLimiter},
            enter_suspending(ND, PauseTime)
    end;
handle_accepted(Sock, suspending, D) ->
    Peer = peer_stats_peer(D, Sock),
    ok = count(D, Peer, refuse(D, Sock)),
    {next_state, suspending, D, {next_event, internal, accept}}.

enter_waiting(D) ->
    Action = {next_event, internal, accept},
    {next_state, waiting, D, Action}.

enter_suspending(D, Timeout) ->
    Actions = [{next_event, internal, accept},
               {{timeout, cooldown}, Timeout, begin_waiting}],
    {next_state, suspending, D, Actions}.

%% Returns the stats tag.
handle_socket(
    Sock,
    D = #d{
        modctx = {Mod, Ctx},
        upgrade_funs = UpgradeFuns,
        conn_sup = ConnSup
    }
) ->
    case Mod:post_accept(Sock, Ctx) of
        {ok, TransportMod, NSock} ->
            case start_connection(ConnSup, TransportMod, NSock, UpgradeFuns) of
                {ok, _Pid} ->
                    accepted;
                ignore ->
                    close(D, NSock),
                    ignore;
                {error, Reason} ->
                    maybe_log_start_error(Reason, D),
                    maybe_close(D, NSock, Reason),
                    Reason
            end;
        {error, Reason} ->
            %% the socket became invalid before
            %% starting the owner process
            maybe_close(D, Sock, Reason),
            Reason
    end.

terminate(normal, _StateName, _) ->
    ok;
terminate(shutdown, _StateName, _) ->
    ok;
terminate({shutdown, _}, _StateName, _) ->
    ok;
terminate(Reason, _StateName, _D) ->
    logger:log(error, #{msg => "esockd_acceptor_terminating", reason => Reason}),
    ok.

code_change(_OldVsn, State, D, _Extra) ->
    {ok, State, D}.

%%--------------------------------------------------------------------
%% Internal funcs
%%--------------------------------------------------------------------

maybe_close(_D, _Sock, closed) ->
    ok;
maybe_close(D, Sock, _Reason) ->
    close(D, Sock).

close(#d{modctx = {Mod, _}}, Sock) ->
    Mod:fast_close(Sock).

%% Hand a refused socket to the tarpit, or close it now when the tarpit
%% is off or full. The acceptor stays the owner of a held socket.
%% Returns the stats tag.
refuse(D = #d{tarpit = undefined}, Sock) ->
    _ = close(D, Sock),
    rate_limited;
refuse(D = #d{tarpit = Tarpit, modctx = {Mod, _}}, Sock) ->
    case esockd_tarpit:hold(Tarpit, Mod, Sock) of
        ok ->
            rate_limited_tarpit;
        full ->
            _ = close(D, Sock),
            rate_limited
    end.

%% emfile/enfile: free the fds held in the tarpit.
flush_tarpit(#d{tarpit = undefined}) ->
    ok;
flush_tarpit(#d{tarpit = Tarpit}) ->
    esockd_tarpit:flush(Tarpit).

maybe_log_start_error(econnreset, _) ->
    ok;
maybe_log_start_error(enotconn, _) ->
    ok;
maybe_log_start_error(einval, _) ->
    ok;
maybe_log_start_error(overloaded, _) ->
    ok;
maybe_log_start_error(Reason, D) ->
    logger:log(error, #{msg => "failed_to_start_connection_process",
                        listener => format_sockname(D),
                        cause => Reason}).

%% {error, econnaborted} -> accept
handle_socket_error(econnaborted, State, D) ->
    {next_state, State, D, {next_event, internal, accept}};
handle_socket_error(Reason, suspending, D) when Reason =:= emfile; Reason =:= enfile ->
    log_system_limit(Reason, D),
    ok = flush_tarpit(D),
    {next_state, suspending, D, {next_event, internal, accept}};
handle_socket_error(Reason, _State, D) when Reason =:= emfile; Reason =:= enfile ->
    log_system_limit(Reason, D),
    ok = flush_tarpit(D),
    enter_suspending(D, ?SYS_LIMIT_SUSPEND_MS);
handle_socket_error(Reason, _State, D) ->
    {stop, Reason, D}.

listener_socket_closed(#d{listener = Listener} = D) ->
    Listener ! {listen_socket_closed, self()},
    {stop, normal, D}.

explain_posix(emfile) ->
    "EMFILE (Too many open files)";
explain_posix(enfile) ->
    "ENFILE (File table overflow)".

log_system_limit(Reason, D) ->
    logger:log(critical,
               #{msg => "cannot_accept_more_connections",
                 listener => format_sockname(D),
                 cause => explain_posix(Reason)}).

format_sockname(#d{modctx = {Mod, Ctx}}) ->
    case Mod:sockname(Ctx) of
        {ok, SockName} ->
            esockd:format(SockName);
        {error, Reason} ->
            Reason
    end.

inc_stats(#d{listener_ref = ListenerRef}, Tag) ->
    _ = esockd_server:inc_stats(ListenerRef, counter(Tag), 1),
    ok.

%% Count one accepted socket in the listener stats, and by its peer address
%% when a peer stats collection runs.
count(D, Peer, Tag) ->
    ok = inc_stats(D, Tag),
    case D of
        #d{peer_stats = undefined} -> ok;
        #d{proxy_protocol = true} when Tag =:= accepted -> ok;
        #d{peer_stats = Tab} -> esockd_peer_stats:inc_tab(Tab, Peer, counter(Tag))
    end.

set_peer_stats_tab(D = #d{upgrade_funs0 = Funs0}, Tab) ->
    Funs = case Tab of
               undefined -> Funs0;
               _ -> [add_peer_stats(F, Tab) || F <- Funs0]
           end,
    D#d{peer_stats = Tab, upgrade_funs = Funs}.

is_proxy_upgrade({F, [_Timeout]}) ->
    F =:= fun esockd_transport:proxy_upgrade/2 orelse
        F =:= fun esockd_socket:proxy_upgrade/2;
is_proxy_upgrade(_) ->
    false.

add_peer_stats({F, [Timeout]} = UpgradeFun, Tab) ->
    IsTransport = F =:= fun esockd_transport:proxy_upgrade/2,
    IsSocket = F =:= fun esockd_socket:proxy_upgrade/2,
    if
        IsTransport -> {fun esockd_transport:proxy_upgrade/3, [Timeout, Tab]};
        IsSocket -> {fun esockd_socket:proxy_upgrade/3, [Timeout, Tab]};
        true -> UpgradeFun
    end;
add_peer_stats(UpgradeFun, _Tab) ->
    UpgradeFun.

%% The peer address is read only while a peer stats collection runs.
%% A socket whose address cannot be read (the client already closed it) is
%% counted under `undefined', so the totals match the listener stats.
peer_stats_peer(#d{peer_stats = undefined}, _Sock) ->
    undefined;
peer_stats_peer(#d{modctx = {Mod, _}}, Sock) ->
    case Mod:peer_ip(Sock) of
        {ok, Ip} -> Ip;
        {error, _} -> undefined
    end.

counter(accepted) -> ?ARG_ACCEPTED;
counter(emfile) -> ?ARG_CLOSED_SYS_LIMIT;
counter(enfile) -> ?ARG_CLOSED_SYS_LIMIT;
counter(?ERROR_MAXLIMIT) -> ?ARG_CLOSED_MAX_LIMIT;
counter(overloaded) -> ?ARG_CLOSED_OVERLOADED;
counter(rate_limited) -> ?ARG_CLOSED_RATE_LIMITED;
counter(rate_limited_tarpit) -> ?ARG_CLOSED_RATE_LIMITED_TARPIT;
counter(econnaborted) -> ?ARG_CLOSED_EARLY;
counter(econnreset) -> ?ARG_CLOSED_EARLY;
counter(enotconn) -> ?ARG_CLOSED_EARLY;
counter(einval) -> ?ARG_CLOSED_EARLY;
counter(closed) -> ?ARG_CLOSED_EARLY;
counter(forbidden) -> ?ARG_CLOSED_FORBIDDEN;
counter(_) -> ?ARG_CLOSED_OTHER_REASONS.

start_connection(ConnSup, Transport, Sock, UpgradeFuns) when is_pid(ConnSup) ->
    esockd_connection_sup:start_connection(ConnSup, Transport, Sock, UpgradeFuns);
start_connection({F, A}, _Transport, Sock, UpgradeFuns) when is_function(F) ->
    %% only in tests so far
    apply(F, A ++ [Sock, UpgradeFuns]).

%% To throttle system-limit error logs,
%% if system limit reached, slow down the state machine by
%% turning the immediate return to a delayed async message.
%% The first delayed message should cause acceptor to enter suspending state.
%% Then it should continue to accept 10 more sockets (which are all likely
%% to result in emfile error anyway) during suspending state.
async_accept(CurrentState, #d{modctx = {Mod, Ctx}}) ->
    case Mod:async_accept(Ctx) of
        {error, Reason} when Reason =:= emfile orelse Reason =:= enfile ->
            Delay = case CurrentState of
                        suspending -> ?SYS_LIMIT_SUSPEND_MS div 10;
                        _Waiting -> 0
                    end,
            Ref = make_ref(),
            Msg = {?MODULE, Ref, {error, Reason}},
            _ = erlang:send_after(Delay, self(), Msg),
            {async, Ref};
        Other ->
            Other
    end.

async_accept_result({?MODULE, Ref, {error, Reason}}, Ref, _) ->
    {error, Reason};
async_accept_result(Message, Ref, #d{modctx = {Mod, Ctx}}) ->
    Mod:async_accept_result(Message, Ref, Ctx).
