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

%% @doc Per-source-address connection counts for a listener, collected for a
%% bounded time on request.
%%
%% A collection is started for one listener and runs for `duration' ms, or
%% until it is stopped. Each accepted socket is counted under its peer IP
%% address and the outcome tag that `esockd:get_stats/1' uses (`accepted',
%% `closed_rate_limited', `closed_rate_limited_tarpit', ...). A caller above
%% esockd can add its own tags for the same address with `inc/3', for example
%% when the protocol layer rejects the client later.
%%
%% The server tells the acceptors of the listener when a collection starts
%% and stops, and they keep the table in their state. So when no collection
%% runs, an acceptor does no extra work for an accepted socket.
%%
%% The table is not size limited while counting: the collection is bounded in
%% time instead, and each row needs an address that completed a TCP
%% handshake. The limit applies when reading: `collect/2' returns the top
%% `top' addresses.
%%
%% The data of a stopped collection is kept until the next start or clear,
%% so it can be read after the collection ends.
-module(esockd_peer_stats).

-behaviour(gen_server).

-export([start_link/0]).

-export([
    start/2,
    stop/1,
    clear/1,
    collect/2,
    inc/3
]).

%% Internal, for the acceptors and connection processes.
-export([
    lookup/1,
    inc_tab/3,
    inc_upgraded/4
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2
]).

-export_type([tab/0, opts/0, collect_opts/0, result/0]).

-define(SERVER, ?MODULE).
%% Running collections: {ListenerRef, Tab}.
-define(REG, esockd_peer_stats_reg).
-define(DEFAULT_DURATION, 60000).
-define(DEFAULT_TOP, 100).

-type listener_ref() :: esockd:listener_ref().
-type tag() :: atom().
-type peer() :: inet:ip_address() | undefined.
-type counts() :: #{tag() => pos_integer()}.

-opaque tab() :: ets:tid().

-type opts() :: #{duration => pos_integer()}.

-type collect_opts() :: #{
    top => pos_integer(),
    %% `total': the sum of all tags of an address.
    sort_by => total | tag()
}.

-type result() :: #{
    state := running | stopped,
    started_at := integer(),
    stopped_at := integer() | undefined,
    %% Number of distinct addresses.
    peer_count := non_neg_integer(),
    %% Sums over all addresses.
    totals := counts(),
    %% Highest first. `undefined': the address of the socket could not be read.
    top := [{peer(), counts()}]
}.

%%--------------------------------------------------------------------
%% API
%%--------------------------------------------------------------------

-spec start_link() -> {ok, pid()} | ignore | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%% @doc Start a collection for a listener. Any earlier data for the listener
%% is discarded. The collection stops by itself after `duration' ms
%% (default 60000).
-spec start(listener_ref(), opts()) -> ok | {error, already_running | {invalid_opts, term()}}.
start(ListenerRef, Opts) when is_map(Opts) ->
    Duration = maps:get(duration, Opts, ?DEFAULT_DURATION),
    case is_integer(Duration) andalso Duration > 0 of
        true ->
            gen_server:call(?SERVER, {start, ListenerRef, Duration}, infinity);
        false ->
            {error, {invalid_opts, #{duration => Duration}}}
    end.

%% @doc Stop a running collection. The data is kept for `collect/2'.
-spec stop(listener_ref()) -> ok.
stop(ListenerRef) ->
    gen_server:call(?SERVER, {stop, ListenerRef}, infinity).

%% @doc Stop the collection and delete its data.
-spec clear(listener_ref()) -> ok.
clear(ListenerRef) ->
    gen_server:call(?SERVER, {clear, ListenerRef}, infinity).

%% @doc Read the top `top' addresses (default 100), highest `sort_by' first
%% (default `total'), while the collection runs or after it stopped.
-spec collect(listener_ref(), collect_opts()) ->
    {ok, result()} | {error, not_found | {invalid_opts, term()}}.
collect(ListenerRef, Opts) when is_map(Opts) ->
    Top = maps:get(top, Opts, ?DEFAULT_TOP),
    SortBy = maps:get(sort_by, Opts, total),
    if
        not (is_integer(Top) andalso Top > 0) ->
            {error, {invalid_opts, #{top => Top}}};
        not is_atom(SortBy) ->
            {error, {invalid_opts, #{sort_by => SortBy}}};
        true ->
            collect(ListenerRef, Top, SortBy, undefined)
    end.

%% A stop or the expiry replaces the table while a read can be scanning it
%% (see freeze/1), and a restart or clear deletes it. The scan then fails
%% with badarg. Read again when the collection has another table now, which
%% is the frozen copy after a stop. Each retry needs a new table, so a read
%% retries more than once only when the collection is also restarted while
%% it reads.
collect(ListenerRef, Top, SortBy, FailedTab) ->
    case gen_server:call(?SERVER, {info, ListenerRef}, infinity) of
        {ok, Tab, _Info} when Tab =:= FailedTab ->
            %% Not expected: the server deletes a table only after it
            %% replaced or removed it.
            {error, not_found};
        {ok, Tab, Info} ->
            try scan(Tab, Top, SortBy) of
                Scan -> {ok, maps:merge(Info, Scan)}
            catch
                error:badarg ->
                    collect(ListenerRef, Top, SortBy, Tab)
            end;
        {error, not_found} ->
            {error, not_found}
    end.

%% @doc Count one event with `Tag' for a peer address, when a collection runs
%% for the listener. Does nothing otherwise. For callers above esockd, for
%% example a protocol layer that rejects the client after the socket was
%% accepted, or that knows the real address from a proxy protocol header.
%% Costs one ets lookup when no collection runs.
-spec inc(listener_ref(), inet:ip_address(), tag()) -> ok.
inc(ListenerRef, PeerIp, Tag) when is_atom(Tag) ->
    case lookup(ListenerRef) of
        undefined -> ok;
        Tab -> inc_tab(Tab, PeerIp, Tag)
    end.

%% @doc The table of the running collection for a listener, or `undefined'.
%% An acceptor calls this once when it starts.
-spec lookup(listener_ref()) -> tab() | undefined.
lookup(ListenerRef) ->
    try ets:lookup(?REG, ListenerRef) of
        [{_, Tab}] -> Tab;
        [] -> undefined
    catch
        error:badarg ->
            %% The server is not running.
            undefined
    end.

-spec inc_tab(tab(), peer(), tag()) -> ok.
inc_tab(Tab, Peer, Tag) ->
    Key = {Peer, Tag},
    try
        _ = ets:update_counter(Tab, Key, 1, {Key, 0}),
        ok
    catch
        error:badarg ->
            %% The collection was cleared or restarted.
            ok
    end.

%% @doc Count an accepted socket after its upgrades (proxy protocol, TLS),
%% in the connection process: `accepted' under the peer address of the
%% upgraded socket, which is the source address from a proxy protocol
%% header, or `closed_upgrade_error' under the address read before the
%% upgrades when one failed.
-spec inc_upgraded(tab(), peer(), {ok, Sock} | {error, term()}, fun((Sock) -> peer())) -> ok.
inc_upgraded(Tab, _RawPeer, {ok, Sock}, PeerFun) ->
    inc_tab(Tab, PeerFun(Sock), accepted);
inc_upgraded(Tab, RawPeer, {error, _}, _PeerFun) ->
    inc_tab(Tab, RawPeer, closed_upgrade_error).

%%--------------------------------------------------------------------
%% gen_server callbacks
%%--------------------------------------------------------------------

init([]) ->
    _ = ets:new(?REG, [named_table, protected, set, {read_concurrency, true}]),
    %% ListenerRef => #{tab, timer, state, started_at, stopped_at}
    {ok, #{}}.

handle_call({start, Ref, Duration}, _From, State) ->
    case State of
        #{Ref := #{state := running}} ->
            {reply, {error, already_running}, State};
        _ ->
            State1 = delete_collection(Ref, State),
            Tab = ets:new(?MODULE, [public, ordered_set, {write_concurrency, true}]),
            %% Insert first: an acceptor that starts after this reads it.
            true = ets:insert(?REG, {Ref, Tab}),
            ok = notify_acceptors(Ref, Tab),
            TRef = erlang:start_timer(Duration, self(), {stop, Ref}),
            C = #{
                tab => Tab,
                timer => TRef,
                state => running,
                started_at => erlang:system_time(millisecond),
                stopped_at => undefined
            },
            {reply, ok, State1#{Ref => C}}
    end;
handle_call({stop, Ref}, _From, State) ->
    {reply, ok, stop_collection(Ref, State)};
handle_call({clear, Ref}, _From, State) ->
    {reply, ok, delete_collection(Ref, State)};
handle_call({info, Ref}, _From, State) ->
    case State of
        #{Ref := C = #{tab := Tab}} ->
            Info = maps:with([state, started_at, stopped_at], C),
            {reply, {ok, Tab, Info}, State};
        _ ->
            {reply, {error, not_found}, State}
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({timeout, TRef, {stop, Ref}}, State) ->
    case State of
        #{Ref := #{timer := TRef}} ->
            {noreply, stop_collection(Ref, State)};
        _ ->
            {noreply, State}
    end;
handle_info(_Info, State) ->
    {noreply, State}.

%%--------------------------------------------------------------------
%% Internal funcs
%%--------------------------------------------------------------------

stop_collection(Ref, State) ->
    case State of
        #{Ref := C = #{state := running, timer := TRef, tab := Tab}} ->
            _ = erlang:cancel_timer(TRef),
            true = ets:delete(?REG, Ref),
            ok = notify_acceptors(Ref, undefined),
            StoppedAt = erlang:system_time(millisecond),
            State#{Ref := C#{state := stopped,
                             timer := undefined,
                             stopped_at := StoppedAt,
                             tab := freeze(Tab)}};
        _ ->
            State
    end.

%% A connection process can still hold the public table, for example while
%% it waits for a proxy protocol header. Copy the rows to a protected table
%% and delete the public one, so the result does not change after the stop:
%% a late write fails, and inc_tab/3 ignores it. A read that was scanning
%% the public table reads the frozen one again, see collect/4.
freeze(Tab) ->
    Frozen = ets:new(?MODULE, [protected, ordered_set]),
    ok = copy_rows(ets:select(Tab, [{'_', [], ['$_']}], 1000), Frozen),
    true = ets:delete(Tab),
    Frozen.

copy_rows('$end_of_table', _To) ->
    ok;
copy_rows({Rows, Cont}, To) ->
    true = ets:insert(To, Rows),
    copy_rows(ets:select(Cont), To).

delete_collection(Ref, State0) ->
    State = stop_collection(Ref, State0),
    case maps:take(Ref, State) of
        {#{tab := Tab}, State1} ->
            true = ets:delete(Tab),
            State1;
        error ->
            State
    end.

%% Only tcp (also ssl) and tcpsocket listeners have esockd_acceptor_fsm
%% acceptors. For any other reference, inc/3 still counts.
notify_acceptors(Ref, Tab) ->
    lists:foreach(fun(Pid) -> esockd_acceptor_fsm:set_peer_stats(Pid, Tab) end,
                  listener_acceptors(Ref)).

listener_acceptors(Ref) ->
    try
        Type = esockd_server:get_listener_prop(Ref, type),
        Sup = esockd_server:get_listener_prop(Ref, acceptor_sup),
        case (Type =:= tcp orelse Type =:= tcpsocket) andalso is_pid(Sup) of
            true -> esockd_acceptor_sup:acceptors(Sup);
            false -> []
        end
    catch
        exit:_ ->
            %% The listener or its acceptor supervisor is stopping.
            []
    end.

%% One pass over the table. The rows of an address are next to each other,
%% because the key is {Peer, Tag}. The top list is a gb_tree of at most `Top'
%% entries, keyed by {Score, Peer}; the address breaks ties.
scan(Tab, Top, SortBy) ->
    Acc0 = #{max => Top, sort_by => SortBy, cur => none,
             peer_count => 0, totals => #{}, size => 0, tree => gb_trees:empty()},
    #{peer_count := PeerCount, totals := Totals, tree := Tree} =
        flush_peer(ets:foldl(fun scan_row/2, Acc0, Tab)),
    #{
        peer_count => PeerCount,
        totals => Totals,
        top => [V || {_Key, V} <- lists:reverse(gb_trees:to_list(Tree))]
    }.

scan_row({{Peer, Tag}, N}, Acc = #{cur := {Peer, Counts}, totals := Totals}) ->
    Acc#{cur := {Peer, Counts#{Tag => N}}, totals := add(Tag, N, Totals)};
scan_row({{Peer, Tag}, N}, Acc0) ->
    Acc = #{totals := Totals} = flush_peer(Acc0),
    Acc#{cur := {Peer, #{Tag => N}}, totals := add(Tag, N, Totals)}.

flush_peer(Acc = #{cur := none}) ->
    Acc;
flush_peer(Acc = #{cur := {Peer, Counts}, peer_count := PC, max := Max,
                   sort_by := SortBy, size := Size, tree := Tree}) ->
    Key = {score(SortBy, Counts), Peer},
    Acc1 = Acc#{cur := none, peer_count := PC + 1},
    case Size < Max of
        true ->
            Acc1#{size := Size + 1, tree := gb_trees:insert(Key, {Peer, Counts}, Tree)};
        false ->
            case Key > element(1, gb_trees:smallest(Tree)) of
                true ->
                    {_, _, Tree1} = gb_trees:take_smallest(Tree),
                    Acc1#{tree := gb_trees:insert(Key, {Peer, Counts}, Tree1)};
                false ->
                    Acc1
            end
    end.

score(total, Counts) ->
    lists:sum(maps:values(Counts));
score(Tag, Counts) ->
    maps:get(Tag, Counts, 0).

add(Tag, N, Map) ->
    Map#{Tag => maps:get(Tag, Map, 0) + N}.
