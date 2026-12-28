-module(iec60870_client_group).
-moduledoc """
Keeps a client connected (`docs/DESIGN.md` section 14).

Holds a connection to every endpoint and sends STARTDT on one of them. A lost
connection is opened again, waiting longer after each failure
(`iec60870_endpoint:backoff/3`); if it was the started one, another open one is
started at once (`iec60870_endpoint:choose/3`). This process owns the
connections and passes on what they say to `m:iec60870_client_ctl`.

States, about the group as a whole:

- `detached` — no control process yet. Nothing is opened, so nothing received
  can get lost.
- `idle` — nothing is started. In the role `active` no connection is open then,
  and the first one that opens is started; in the role `standby` this is how it
  stays.
- `{starting, Endpoint}` — STARTDT sent but not confirmed.
- `{active, Endpoint}` — data transfer started.
- `{stopping, Endpoint}` — STOPDT sent but not confirmed, on the way to another
  endpoint (`switch/2`) or to the role `standby` (`set_role/2`).

So there is never more than one endpoint started or about to be. The state of
each connection is kept in its `#link{}`.
""".
-behaviour(gen_statem).

-export([start_link/3, attach/1, switch/2, set_role/2, info/1]).
-export([init/1, callback_mode/0, handle_event/4]).

-type endpoint() :: iec60870_client_config:endpoint().

-type state() :: detached | idle
               | {starting | active | stopping, endpoint()}.

-record(link, {
    state = waiting    :: connecting | connected | active | waiting,
    conn               :: {pid(), reference()} | undefined,
    peer               :: iec60870_104_conn:peer() | undefined,
    %% wait before the next attempt if this one fails
    delay              :: pos_integer(),
    %% monotonic ms when it became standby or active; undefined otherwise, also
    %% while its STARTDT is unconfirmed
    since              :: integer() | undefined
}).

-record(data, {
    role               :: iec60870_client_config:role(),
    %% keeps `role' if this process crashes
    role_table         :: ets:table(),
    %% callers of set_role/2 waiting for data transfer to stop
    stoppers = []      :: [gen_statem:from()],
    conn_sup           :: pid(),
    %% all endpoints as configured
    order              :: [endpoint(), ...],
    links              :: #{endpoint() => #link{}},
    protocol           :: tcp | tls,
    conn_opts          :: map(),
    limits             :: #{min := pos_integer(), max := pos_integer()},
    ctl                :: pid() | undefined,
    %% the endpoint STARTDT was last sent on; forgotten when it is stopped for the
    %% role `standby', as nothing was wrong with it
    last               :: endpoint() | undefined,
    %% where a switch is going, until it is confirmed there. The connection of
    %% this endpoint is open.
    switch             :: {endpoint(), gen_statem:from()} | undefined
}).

%%%===================================================================
%%% API
%%%===================================================================

-doc "`RoleTable` holds the present role as `{role, Role}`.".
-spec start_link(term(), iec60870_client_config:config(), ets:table()) ->
          gen_statem:start_ret().
start_link(Name, Config, RoleTable) ->
    gen_statem:start_link(?MODULE, {Name, Config, RoleTable}, []).

-doc """
Make the caller the control process, which gets the messages of the connections
through `iec60870_client_ctl:conn_event/4`. The first call opens the connections.
A later one, by a restarted control process, repeats the `connected` and
`activated` it has missed.
""".
-spec attach(pid()) -> ok.
attach(Group) ->
    gen_statem:call(Group, attach).

-doc """
See `iec60870_client:switch/2`. There is no timeout here: the connections give up
after t1.
""".
-spec switch(pid(), map()) -> ok | {error, iec60870_client:switch_error()}.
switch(Group, Endpoint) ->
    try
        gen_statem:call(Group, {switch, Endpoint}, infinity)
    catch
        %% the client stopped, or this process crashed
        exit:_ -> {error, failed}
    end.

-doc "See `iec60870_client:set_role/2`. No timeout, as for `switch/2`.".
-spec set_role(pid(), iec60870_client_config:role()) ->
          ok | {error, iec60870_client:role_error()}.
set_role(Group, Role) ->
    try
        gen_statem:call(Group, {set_role, Role}, infinity)
    catch
        exit:_ -> {error, failed}
    end.

-doc "See `iec60870_client:info/1`.".
-spec info(pid()) -> iec60870_client:info().
info(Group) ->
    gen_statem:call(Group, info, 5000).

%%%===================================================================
%%% gen_statem
%%%===================================================================

-spec callback_mode() -> gen_statem:callback_mode_result().
callback_mode() ->
    handle_event_function.

-spec init({term(), iec60870_client_config:config(), ets:table()}) ->
          {ok, detached, #data{}} | {stop, term()}.
init({Name, #{endpoints := Endpoints, transport := {Protocol, TOpts}, params := Params,
              reconnect := #{min := Min} = Limits}, RoleTable}) ->
    [{role, Role}] = ets:lookup(RoleTable, role),
    yes = iec60870_registry:register_name({client_group, Name}, self()),
    case iec60870_registry:whereis_name({client_conn_sup, Name}) of
        ConnSup when is_pid(ConnSup) ->
            %% Left over from a crashed predecessor; they close by themselves,
            %% but maybe only after the new one has sent STARTDT.
            ok = iec60870_client_conn_sup:stop_all(ConnSup),
            ConnOpts = #{owner => self(), transport => ranch_transport(Protocol),
                         transport_opts => TOpts,
                         params => maps:remove(orig_addr, Params)},
            {ok, detached, #data{role = Role, role_table = RoleTable,
                                 conn_sup = ConnSup, order = Endpoints,
                                 links = #{E => #link{delay = Min} || E <- Endpoints},
                                 protocol = Protocol, conn_opts = ConnOpts, limits = Limits}};
        undefined ->
            {stop, {conn_sup_not_registered, Name}}
    end.

-spec handle_event(gen_statem:event_type(), term(), state(), #data{}) ->
          gen_statem:event_handler_result(state(), #data{}).
handle_event({call, {Ctl, _} = From}, attach, detached, #data{order = Order} = Data) ->
    {next_state, idle, lists:foldl(fun open/2, Data#data{ctl = Ctl}, Order),
     [{reply, From, ok}]};
handle_event({call, {Ctl, _} = From}, attach, _State, Data0) ->
    Data = Data0#data{ctl = Ctl},
    ok = repeat_events(Data),
    {keep_state, Data, [{reply, From, ok}]};

handle_event({call, From}, {switch, Endpoint0}, State,
             #data{role = Role, links = Links, protocol = Protocol} = Data) ->
    Endpoint = case iec60870_client_config:endpoint(Endpoint0, Protocol) of
                   {ok, Checked} -> Checked;
                   error -> undefined
               end,
    case {Links, State} of
        {_, _} when not is_map_key(Endpoint, Links) ->
            {keep_state_and_data, [{reply, From, {error, unknown_endpoint}}]};
        _ when Role =:= standby ->
            {keep_state_and_data, [{reply, From, {error, standby}}]};
        {_, {Busy, _}} when Busy =:= starting; Busy =:= stopping ->
            {keep_state_and_data, [postpone]};
        {_, {active, Endpoint}} ->
            {keep_state_and_data, [{reply, From, ok}]};
        {#{Endpoint := #link{state = connected}}, {active, Old}} ->
            #{Old := #link{conn = {Conn, _}}} = Links,
            ok = iec60870_104_conn:stopdt(Conn),
            {next_state, {stopping, Old}, Data#data{switch = {Endpoint, From}}};
        _ ->
            {keep_state_and_data, [{reply, From, {error, not_connected}}]}
    end;

handle_event({call, From}, {set_role, Role}, State, #data{role_table = Table} = Data) ->
    %% before anything else, so that it holds even if this process crashes
    true = ets:insert(Table, {role, Role}),
    set_role(Role, From, State, Data);

handle_event({call, From}, info, State, #data{order = Order, links = Links}) ->
    Info = [link_info(E, maps:get(E, Links), State) || E <- Order],
    {keep_state_and_data, [{reply, From, Info}]};

handle_event({timeout, {reconnect, Endpoint}}, open, _State, Data) ->
    {keep_state, open(Endpoint, Data)};

handle_event(info, {iec60870, Conn, Payload}, State, Data) ->
    conn_message(Conn, Payload, State, Data);
handle_event(info, {'DOWN', _Mon, process, Conn, Reason}, State, Data) ->
    %% it always says `closed' first unless it crashes
    conn_message(Conn, {closed, {connection_crashed, Reason}}, State, Data);
handle_event(info, _Other, _State, _Data) ->
    keep_state_and_data.

%%%===================================================================
%%% Role
%%%===================================================================

%% Never postponed: with stations that do not confirm STARTDT, `starting' can
%% follow `starting' without end.
set_role(active, From, _State, #data{role = active}) ->
    {keep_state_and_data, [{reply, From, ok}]};
set_role(active, From, State, #data{stoppers = Stoppers} = Data0) ->
    Data = Data0#data{role = active, stoppers = []},
    Replies = [{reply, From, ok} | [{reply, S, {error, superseded}} || S <- Stoppers]],
    case State of
        idle -> start_next(Data, Replies);
        _ -> {keep_state, Data, Replies}
    end;
set_role(standby, From, State, #data{stoppers = Stoppers, switch = Switch} = Data0) ->
    Data = Data0#data{role = standby, stoppers = [From | Stoppers]},
    case State of
        {active, Endpoint} ->
            stop_for_standby(Endpoint, Data, []);
        {starting, _} ->
            %% goes on when that has succeeded or failed
            {keep_state, Data};
        {stopping, _} ->
            Replies = [{reply, Caller, {error, standby}} || {_, Caller} <- [Switch],
                                                           Switch =/= undefined],
            {keep_state, Data#data{switch = undefined, last = undefined}, Replies};
        _ ->
            {keep_state, Data#data{stoppers = Stoppers}, [{reply, From, ok}]}
    end.

stop_for_standby(Endpoint, #data{links = Links} = Data, Actions) ->
    #{Endpoint := #link{conn = {Conn, _}}} = Links,
    ok = iec60870_104_conn:stopdt(Conn),
    {next_state, {stopping, Endpoint}, Data#data{last = undefined}, Actions}.

%%%===================================================================
%%% Messages of the connections
%%%===================================================================

conn_message(Conn, Payload, State, #data{links = Links} = Data) ->
    case [Found || {_, #link{conn = {Pid, _}}} = Found <- maps:to_list(Links),
                   Pid =:= Conn] of
        [{Endpoint, Link}] ->
            ok = relay(Payload, Endpoint, Link, Data),
            link_event(Payload, Endpoint, Link, State, Data);
        [] ->
            keep_state_and_data
    end.

link_event({connected, Peer}, Endpoint, Link, State, Data0) ->
    Data = put_link(Endpoint, Link#link{state = connected, peer = Peer, since = now_ms()},
                    Data0),
    case State of
        idle -> start_next(Data, []);
        _ -> {keep_state, Data}
    end;
link_event(activated, Endpoint, Link, {starting, Endpoint}, Data0) ->
    Data = put_link(Endpoint, Link#link{state = active, since = now_ms()}, Data0),
    {Replies, Data1} = end_switch(Endpoint, ok, Data),
    case Data1#data.role of
        active -> {next_state, {active, Endpoint}, Data1, Replies};
        standby -> stop_for_standby(Endpoint, Data1, Replies)
    end;
link_event(deactivated, Endpoint, Link, {stopping, Endpoint}, Data) ->
    start_next(put_link(Endpoint, Link#link{state = connected, since = now_ms()}, Data), []);
link_event({closed, _}, Endpoint, #link{conn = {_, Mon}, delay = Delay0} = Link, State,
           #data{limits = Limits} = Data0) ->
    true = demonitor(Mon, [flush]),
    {Wait, Delay} = iec60870_endpoint:backoff(Delay0, stable_ms(Link), Limits),
    {Replies, Data} = end_switch(Endpoint, {error, failed},
                                 put_link(Endpoint, #link{delay = Delay}, Data0)),
    Actions = [{{timeout, {reconnect, Endpoint}}, Wait, open} | Replies],
    case State of
        %% it was the one started, or being started or stopped
        {_, Endpoint} -> start_next(Data, Actions);
        _ -> {keep_state, Data, Actions}
    end;
link_event(_Payload, _Endpoint, _Link, _State, _Data) ->
    keep_state_and_data.

%% Nothing is started: leave it so in the role `standby', or else send STARTDT to
%% where a switch is going or to the next open connection.
start_next(#data{role = standby, stoppers = Stoppers} = Data, Actions) ->
    {next_state, idle, Data#data{stoppers = []},
     [{reply, From, ok} || From <- Stoppers] ++ Actions};
start_next(#data{order = Order, links = Links, last = Last, switch = Switch} = Data,
           Actions) ->
    Choice = case Switch of
                 {Target, _} ->
                     {ok, Target};
                 undefined ->
                     Open = [E || E := #link{state = connected} <- Links],
                     iec60870_endpoint:choose(Order, Open, Last)
             end,
    case Choice of
        {ok, Endpoint} ->
            #{Endpoint := #link{conn = {Conn, _}} = Link} = Links,
            ok = iec60870_104_conn:startdt(Conn),
            {next_state, {starting, Endpoint},
             put_link(Endpoint, Link#link{since = undefined}, Data#data{last = Endpoint}),
             Actions};
        none ->
            {next_state, idle, Data, Actions}
    end.

%% The outcome of the switch to `Endpoint', if there is one.
end_switch(Endpoint, Result, #data{switch = {Endpoint, From}} = Data) ->
    {[{reply, From, Result}], Data#data{switch = undefined}};
end_switch(_Endpoint, _Result, Data) ->
    {[], Data}.

%%%===================================================================
%%% Internal
%%%===================================================================

ranch_transport(tcp) -> ranch_tcp;
ranch_transport(tls) -> ranch_ssl.

open(Endpoint, #data{conn_sup = Sup, conn_opts = Opts, links = Links} = Data) ->
    #{Endpoint := Link} = Links,
    {ok, Conn} = iec60870_client_conn_sup:start_conn(Sup, maps:merge(Opts, Endpoint)),
    put_link(Endpoint, Link#link{state = connecting, conn = {Conn, monitor(process, Conn)}},
             Data).

put_link(Endpoint, Link, #data{links = Links} = Data) ->
    Data#data{links = Links#{Endpoint := Link}}.

%% Tell a new control process what the old one knew.
repeat_events(#data{order = Order, links = Links} = Data) ->
    Open = [{E, L} || E <- Order, #link{peer = Peer} = L <- [maps:get(E, Links)],
                      Peer =/= undefined],
    lists:foreach(fun({E, #link{peer = Peer} = L}) ->
                          relay({connected, Peer}, E, L, Data)
                  end, Open),
    lists:foreach(fun({E, L}) -> relay(activated, E, L, Data) end,
                  [Found || {_, #link{state = active}} = Found <- Open]).

relay(Payload, Endpoint, #link{conn = {Conn, _}}, #data{ctl = Ctl}) ->
    iec60870_client_ctl:conn_event(Ctl, Endpoint, Conn, Payload).

link_info(Endpoint, _Link, detached) ->
    #{endpoint => Endpoint, state => detached};
link_info(Endpoint, #link{state = State, peer = undefined}, _) ->
    #{endpoint => Endpoint, state => State};
link_info(Endpoint, #link{state = State, peer = Peer}, _) ->
    #{endpoint => Endpoint, state => State, peer => Peer}.

stable_ms(#link{since = undefined}) -> 0;
stable_ms(#link{since = Since}) -> now_ms() - Since.

now_ms() ->
    erlang:monotonic_time(millisecond).
