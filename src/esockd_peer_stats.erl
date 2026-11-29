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
%% A collection is started for one listener, runs for `duration' ms (or until
%% stopped), and counts each accepted socket by its peer IP address and by
%% the outcome tag that `esockd:get_stats/1' uses (`accepted',
%% `closed_rate_limited', `closed_rate_limited_tarpit', ...). The caller can
%% add its own tags for the same address with `inc/3', for example when the
%% protocol layer rejects the client later.
%%
%% Cost when no collection runs: one ets lookup per accepted socket.
%% Memory is bounded by `max_entries' rows (one row per address and tag).
%% When the table is full, counts for new addresses go to an `overflow' row
%% per tag, so totals stay correct.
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
    collect/1,
    inc/3
]).

%% Internal, for the acceptor.
-export([
    lookup/1,
    inc_entry/3
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2
]).

-export_type([opts/0, result/0, entry/0]).

-define(SERVER, ?MODULE).
%% Running collections: {ListenerRef, Tab, MaxEntries}.
-define(REG, esockd_peer_stats_reg).
-define(DEFAULT_DURATION, 60000).
-define(DEFAULT_MAX_ENTRIES, 100000).

-type listener_ref() :: esockd:listener_ref().
-type tag() :: atom().

-type opts() :: #{
    duration => pos_integer(),
    max_entries => pos_integer()
}.

-opaque entry() :: {ets:tid(), pos_integer()}.

-type result() :: #{
    state := running | stopped,
    started_at := integer(),
    stopped_at := integer() | undefined,
    max_entries := pos_integer(),
    %% `undefined': the address of the socket could not be read.
    peers := #{inet:ip_address() | undefined => #{tag() => non_neg_integer()}},
    overflow := #{tag() => non_neg_integer()}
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
    case check_opts(Opts) of
        {ok, Duration, MaxEntries} ->
            gen_server:call(?SERVER, {start, ListenerRef, Duration, MaxEntries}, infinity);
        {error, Reason} ->
            {error, {invalid_opts, Reason}}
    end.

%% @doc Stop a running collection. The data is kept for `collect/1'.
-spec stop(listener_ref()) -> ok.
stop(ListenerRef) ->
    gen_server:call(?SERVER, {stop, ListenerRef}, infinity).

%% @doc Stop the collection and delete its data.
-spec clear(listener_ref()) -> ok.
clear(ListenerRef) ->
    gen_server:call(?SERVER, {clear, ListenerRef}, infinity).

%% @doc Read the counts, while the collection runs or after it stopped.
-spec collect(listener_ref()) -> {ok, result()} | {error, not_found}.
collect(ListenerRef) ->
    case gen_server:call(?SERVER, {info, ListenerRef}, infinity) of
        {ok, Tab, Info} ->
            try ets:foldl(fun fold_row/2, Info#{peers => #{}, overflow => #{}}, Tab) of
                Result -> {ok, Result}
            catch
                error:badarg ->
                    %% Cleared or restarted while we read.
                    {error, not_found}
            end;
        {error, not_found} ->
            {error, not_found}
    end.

%% @doc Count one event with `Tag' for a peer address, when a collection runs
%% for the listener. Does nothing otherwise. For callers above esockd, for
%% example a protocol layer that rejects the client after the socket was
%% accepted, or that knows the real address from a proxy protocol header.
-spec inc(listener_ref(), inet:ip_address(), tag()) -> ok.
inc(ListenerRef, PeerIp, Tag) when is_atom(Tag) ->
    case lookup(ListenerRef) of
        undefined -> ok;
        Entry -> inc_entry(Entry, PeerIp, Tag)
    end.

%% @doc The running collection for a listener, or `undefined'.
-spec lookup(listener_ref()) -> entry() | undefined.
lookup(ListenerRef) ->
    try ets:lookup(?REG, ListenerRef) of
        [{_, Tab, MaxEntries}] -> {Tab, MaxEntries};
        [] -> undefined
    catch
        error:badarg ->
            %% The server is not running.
            undefined
    end.

-spec inc_entry(entry(), inet:ip_address() | undefined, tag()) -> ok.
inc_entry({Tab, MaxEntries}, PeerIp, Tag) ->
    Key = {PeerIp, Tag},
    try
        _ = ets:update_counter(Tab, Key, 1),
        ok
    catch
        error:badarg ->
            new_entry(Tab, MaxEntries, Key, Tag)
    end.

%%--------------------------------------------------------------------
%% gen_server callbacks
%%--------------------------------------------------------------------

init([]) ->
    _ = ets:new(?REG, [named_table, protected, set, {read_concurrency, true}]),
    %% ListenerRef => #{tab, timer, state, started_at, stopped_at, max_entries}
    {ok, #{}}.

handle_call({start, Ref, Duration, MaxEntries}, _From, State) ->
    case State of
        #{Ref := #{state := running}} ->
            {reply, {error, already_running}, State};
        _ ->
            State1 = delete_collection(Ref, State),
            Tab = ets:new(?MODULE, [public, set, {write_concurrency, true}]),
            true = ets:insert(?REG, {Ref, Tab, MaxEntries}),
            TRef = erlang:start_timer(Duration, self(), {stop, Ref}),
            C = #{
                tab => Tab,
                timer => TRef,
                state => running,
                started_at => erlang:system_time(millisecond),
                stopped_at => undefined,
                max_entries => MaxEntries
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
            Info = maps:with([state, started_at, stopped_at, max_entries], C),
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

check_opts(Opts) ->
    Duration = maps:get(duration, Opts, ?DEFAULT_DURATION),
    MaxEntries = maps:get(max_entries, Opts, ?DEFAULT_MAX_ENTRIES),
    if
        not (is_integer(Duration) andalso Duration > 0) ->
            {error, #{duration => Duration}};
        not (is_integer(MaxEntries) andalso MaxEntries > 0) ->
            {error, #{max_entries => MaxEntries}};
        true ->
            {ok, Duration, MaxEntries}
    end.

%% The size check is not atomic with the insert, so concurrent acceptors can
%% go a few rows over `max_entries'.
new_entry(Tab, MaxEntries, Key, Tag) ->
    try
        Key1 =
            case ets:info(Tab, size) < MaxEntries of
                true -> Key;
                false -> {overflow, Tag}
            end,
        _ = ets:update_counter(Tab, Key1, 1, {Key1, 0}),
        ok
    catch
        error:badarg ->
            %% The collection was cleared or restarted.
            ok
    end.

stop_collection(Ref, State) ->
    case State of
        #{Ref := C = #{state := running, timer := TRef}} ->
            _ = erlang:cancel_timer(TRef),
            true = ets:delete(?REG, Ref),
            State#{Ref := C#{state := stopped,
                             timer := undefined,
                             stopped_at := erlang:system_time(millisecond)}};
        _ ->
            State
    end.

delete_collection(Ref, State0) ->
    State = stop_collection(Ref, State0),
    case maps:take(Ref, State) of
        {#{tab := Tab}, State1} ->
            true = ets:delete(Tab),
            State1;
        error ->
            State
    end.

fold_row({{overflow, Tag}, N}, Acc = #{overflow := O}) ->
    Acc#{overflow := O#{Tag => N}};
fold_row({{Ip, Tag}, N}, Acc = #{peers := P}) ->
    Counts = maps:get(Ip, P, #{}),
    Acc#{peers := P#{Ip => Counts#{Tag => N}}}.
