-module(iec60870_client_group).
-moduledoc """
Keeps a client connected (`docs/DESIGN.md` section 14).

Opens the connection, sends STARTDT once it is open, and opens it again when it
is lost, waiting longer after each failure (`iec60870_endpoint:backoff/3`). It
owns the connection and passes on what it says to `m:iec60870_client_ctl`. For
now there is one endpoint; choosing among several belongs here too.

States:

- `detached` — no control process yet. Nothing is opened, so nothing received
  can get lost.
- `connecting` — waiting for the connection to open.
- `connected` — open, STARTDT sent but not confirmed.
- `active` — data transfer started.
- `waiting` — until the next attempt.
""".
-behaviour(gen_statem).

-export([start_link/2, attach/1, info/1]).
-export([init/1, callback_mode/0, handle_event/4]).

-record(data, {
    conn_sup           :: pid(),
    endpoint           :: iec60870_client_config:endpoint(),
    conn_opts          :: map(),
    limits             :: #{min := pos_integer(), max := pos_integer()},
    %% wait before the next attempt if this one fails
    delay              :: pos_integer(),
    ctl                :: pid() | undefined,
    conn               :: {pid(), reference()} | undefined,
    peer               :: iec60870_104_conn:peer() | undefined,
    %% monotonic ms
    active_since       :: integer() | undefined
}).

%%%===================================================================
%%% API
%%%===================================================================

-spec start_link(term(), iec60870_client_config:config()) -> gen_statem:start_ret().
start_link(Name, Config) ->
    gen_statem:start_link(?MODULE, {Name, Config}, []).

-doc """
Make the caller the control process, which gets the messages of the connection
through `iec60870_client_ctl:conn_event/4`. The first call opens the connection.
A later one, by a restarted control process, repeats the `connected` and
`activated` it has missed.
""".
-spec attach(pid()) -> ok.
attach(Group) ->
    gen_statem:call(Group, attach).

-doc "See `iec60870_client:info/1`.".
-spec info(pid()) -> iec60870_client:info().
info(Group) ->
    gen_statem:call(Group, info, 5000).

%%%===================================================================
%%% gen_statem
%%%===================================================================

-spec callback_mode() -> gen_statem:callback_mode_result().
callback_mode() ->
    [handle_event_function, state_enter].

-spec init({term(), iec60870_client_config:config()}) ->
          {ok, detached, #data{}} | {stop, term()}.
init({Name, #{endpoint := Endpoint, transport_opts := TOpts, params := Params,
              reconnect := #{min := Min} = Limits}}) ->
    yes = iec60870_registry:register_name({client_group, Name}, self()),
    case iec60870_registry:whereis_name({client_conn_sup, Name}) of
        ConnSup when is_pid(ConnSup) ->
            %% Left over from a crashed predecessor; they close by themselves,
            %% but maybe only after the new one has sent STARTDT.
            ok = iec60870_client_conn_sup:stop_all(ConnSup),
            ConnOpts = Endpoint#{owner => self(), transport_opts => TOpts,
                                 params => maps:remove(orig_addr, Params)},
            {ok, detached, #data{conn_sup = ConnSup, endpoint = Endpoint,
                                 conn_opts = ConnOpts, limits = Limits, delay = Min}};
        undefined ->
            {stop, {conn_sup_not_registered, Name}}
    end.

-spec handle_event(gen_statem:event_type() | enter, term(), atom(), #data{}) ->
          gen_statem:event_handler_result(atom(), #data{})
              | gen_statem:state_enter_result(atom(), #data{}).
handle_event(enter, _Old, connecting, #data{conn_sup = Sup, conn_opts = Opts} = Data) ->
    {ok, Conn} = iec60870_client_conn_sup:start_conn(Sup, Opts),
    {keep_state, Data#data{conn = {Conn, monitor(process, Conn)}}};
handle_event(enter, _Old, connected, #data{conn = {Conn, _}}) ->
    ok = iec60870_104_conn:startdt(Conn),
    keep_state_and_data;
handle_event(enter, _Old, active, Data) ->
    {keep_state, Data#data{active_since = now_ms()}};
handle_event(enter, _Old, waiting, #data{delay = Delay0, limits = Limits} = Data) ->
    {Wait, Delay} = iec60870_endpoint:backoff(Delay0, active_ms(Data), Limits),
    {keep_state, Data#data{delay = Delay, conn = undefined, peer = undefined,
                           active_since = undefined},
     [{state_timeout, Wait, reconnect}]};
handle_event(enter, _Old, detached, _Data) ->
    keep_state_and_data;

handle_event(state_timeout, reconnect, waiting, Data) ->
    {next_state, connecting, Data};

handle_event({call, {Ctl, _} = From}, attach, State, Data0) ->
    Data = Data0#data{ctl = Ctl},
    case State of
        detached ->
            {next_state, connecting, Data, [{reply, From, ok}]};
        connected ->
            relay({connected, Data#data.peer}, Data),
            {keep_state, Data, [{reply, From, ok}]};
        active ->
            relay({connected, Data#data.peer}, Data),
            relay(activated, Data),
            {keep_state, Data, [{reply, From, ok}]};
        _ ->
            {keep_state, Data, [{reply, From, ok}]}
    end;
handle_event({call, From}, info, State, #data{endpoint = Endpoint, peer = Peer}) ->
    Info = #{endpoint => Endpoint, state => State},
    Reply = case Peer of
                undefined -> Info;
                _ -> Info#{peer => Peer}
            end,
    {keep_state_and_data, [{reply, From, [Reply]}]};

handle_event(info, {iec60870, Conn, Payload}, State, #data{conn = {Conn, Mon}} = Data) ->
    relay(Payload, Data),
    case Payload of
        {connected, Peer} when State =:= connecting ->
            {next_state, connected, Data#data{peer = Peer}};
        activated when State =:= connected ->
            {next_state, active, Data};
        {closed, _} ->
            true = demonitor(Mon, [flush]),
            {next_state, waiting, Data};
        _ ->
            keep_state_and_data
    end;
handle_event(info, {'DOWN', Mon, process, Conn, Reason}, _State,
             #data{conn = {Conn, Mon}} = Data) ->
    %% it always says `closed' first unless it crashes
    relay({closed, {connection_crashed, Reason}}, Data),
    {next_state, waiting, Data};
handle_event(info, _Other, _State, _Data) ->
    keep_state_and_data.

%%%===================================================================
%%% Internal
%%%===================================================================

relay(Payload, #data{ctl = Ctl, conn = {Conn, _}, endpoint = Endpoint}) ->
    iec60870_client_ctl:conn_event(Ctl, Endpoint, Conn, Payload).

active_ms(#data{active_since = undefined}) -> 0;
active_ms(#data{active_since = Since}) -> now_ms() - Since.

now_ms() ->
    erlang:monotonic_time(millisecond).
