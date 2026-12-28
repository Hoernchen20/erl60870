-module(iec60870_client_ctl).
-moduledoc """
Client control process — callback state, interrogation, commands and system
functions (`docs/DESIGN.md` section 14).

One `gen_server` per client. `m:iec60870_client_group` passes it the messages of
the connection; it calls the callback module and sends requests straight to the
connection that is started.

One interrogation runs per common address at a time, as the replies to two of
them could not be told apart reliably. Further ones for that address wait;
other addresses are not held up by a station that does not answer.

Commands and the like (`m:iec60870_client_request`) never wait: a second one
that could not be told apart from one still running is refused. The caller is
blocked until the outcome is known, this process is not.
""".
-behaviour(gen_server).

-include_lib("iec60870/include/iec60870_asdu.hrl").

-export([start_link/2, conn_event/4, interrogate/3, request/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    name                  :: term(),
    coas                  :: [0..65535],
    coa_size              :: iec60870_asdu:coa_size(),
    orig_addr             :: 0..255,
    on_activated          :: [interrogation],
    timeout               :: pos_integer(),
    command_timeout       :: pos_integer(),
    params                :: map(),
    cb_mod                :: module(),
    cb_state              :: term(),
    %% the connection with data transfer started
    active = undefined    :: pid() | undefined,
    %% tag for the next ASDU sent; `not_sent' brings it back
    tag = 0               :: non_neg_integer(),
    running = #{}         :: #{0..65535 => running()},
    %% oldest first; only for addresses with one running
    waiting = []          :: [{0..65535, 20..36}],
    requests = #{}        :: #{iec60870_client_request:key() => pending()}
}).

-type pending() :: #{request := iec60870_client_request:request(),
                     from := gen_server:from(),
                     tag := non_neg_integer(), timer := reference()}.

-type running() :: #{request := #asdu{}, qoi := 20..36, confirmed := boolean(),
                     tag := non_neg_integer(), timer := reference()}.

%%%===================================================================
%%% API
%%%===================================================================

-spec start_link(term(), iec60870_client_config:config()) -> gen_server:start_ret().
start_link(Name, Config) ->
    gen_server:start_link(?MODULE, {Name, Config}, []).

-doc "Called by `m:iec60870_client_group` for each `t:iec60870_104_conn:owner_msg/0`.".
-spec conn_event(pid(), iec60870_client_config:endpoint(), pid(), term()) -> ok.
conn_event(Ctl, Endpoint, Conn, Payload) ->
    gen_server:cast(Ctl, {conn_event, Endpoint, Conn, Payload}).

-doc "See `iec60870_client:interrogate/3`.".
-spec interrogate(pid(), 0..65535, 20..36) -> ok.
interrogate(Ctl, Coa, Qoi) ->
    gen_server:cast(Ctl, {interrogate, Coa, Qoi}).

-doc """
Send a command or system function and wait for its outcome. There is no timeout
here, the control process keeps it.
""".
-spec request(pid(), iec60870_client_request:operation(), map()) ->
          ok | {ok, iec60870_point:received()} | {error, iec60870_client:request_error()}.
request(Ctl, Function, Spec) ->
    gen_server:call(Ctl, {request, Function, Spec, now_ms()}, infinity).

%%%===================================================================
%%% gen_server
%%%===================================================================

-spec init({term(), iec60870_client_config:config()}) -> {ok, #state{}} | {stop, term()}.
init({Name, #{callback := {CbMod, CbArgs}, params := Params} = Config}) ->
    yes = iec60870_registry:register_name({client_ctl, Name}, self()),
    case start_callback(CbMod, CbArgs) of
        {ok, CbState} ->
            Group = iec60870_registry:whereis_name({client_group, Name}),
            ok = iec60870_client_group:attach(Group),
            {ok, #state{name = Name,
                        coas = maps:get(common_addresses, Config),
                        coa_size = maps:get(coa_size, Params, 2),
                        orig_addr = maps:get(orig_addr, Params, 0),
                        on_activated = maps:get(on_activated, Config),
                        timeout = maps:get(interrogation_timeout, Config),
                        command_timeout = maps:get(command_timeout, Config),
                        params = Params,
                        cb_mod = CbMod, cb_state = CbState}};
        {error, Reason} ->
            {stop, {callback_failed, Reason}}
    end.

-spec handle_call(term(), gen_server:from(), #state{}) ->
          {reply, term(), #state{}} | {noreply, #state{}}.
handle_call({request, Function, Spec, Since}, From, State) ->
    case new_request(Function, Spec, Since, State) of
        {ok, Request} -> {noreply, send_request(Request, From, State)};
        {error, _} = Error -> {reply, Error, State}
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

-spec handle_cast(term(), #state{}) -> {noreply, #state{}}.
handle_cast({conn_event, Endpoint, Conn, Payload}, State) ->
    {noreply, handle_conn(Payload, Endpoint, Conn, State)};
handle_cast({interrogate, Coa, Qoi}, #state{coa_size = Size} = State) ->
    case iec60870_client_config:is_station_address(Coa, Size) of
        true -> {noreply, request_interrogation(Coa, Qoi, State)};
        false -> {noreply, cb_interrogation(Coa, Qoi, {error, bad_address}, State)}
    end;
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec handle_info(term(), #state{}) -> {noreply, #state{}}.
handle_info({timeout, Timer, {interrogation, Coa}}, #state{running = Running} = State) ->
    case Running of
        #{Coa := #{timer := Timer}} -> {noreply, finish(Coa, {error, timeout}, State)};
        _ -> {noreply, State}
    end;
handle_info({timeout, Timer, {request, Key}}, #state{requests = Requests} = State) ->
    case Requests of
        #{Key := #{timer := Timer}} -> {noreply, end_request(Key, timeout, State)};
        _ -> {noreply, State}
    end;
handle_info(_Msg, State) ->
    {noreply, State}.

%%%===================================================================
%%% Messages of the connection
%%%===================================================================

handle_conn({connected, Peer}, Endpoint, _Conn, State) ->
    cb_event({connected, Endpoint, Peer}, State);
handle_conn(activated, Endpoint, Conn, State0) ->
    State = cb_event({activated, Endpoint}, State0#state{active = Conn}),
    case State#state.on_activated of
        [interrogation] ->
            lists:foldl(fun(Coa, Acc) -> request_interrogation(Coa, 20, Acc) end,
                        State, State#state.coas);
        [] ->
            State
    end;
%% The planned end of data transfer. No answer can come any more, on this
%% connection or on another.
handle_conn(deactivated, Endpoint, Conn, #state{active = Conn} = State) ->
    cb_event({deactivated, Endpoint}, interrupt(State#state{active = undefined}));
handle_conn({asdu, Asdu}, _Endpoint, _Conn, State) ->
    handle_asdu(Asdu, State);
handle_conn({not_sent, Tag}, _Endpoint, _Conn,
            #state{running = Running, requests = Requests} = State) ->
    case {[Coa || Coa := #{tag := T} <- Running, T =:= Tag],
          [Key || Key := #{tag := T} <- Requests, T =:= Tag]} of
        {[Coa], []} -> finish(Coa, {error, not_sent}, State);
        {[], [Key]} -> end_request(Key, not_sent, State);
        {[], []} -> State
    end;
handle_conn({closed, Reason}, Endpoint, Conn, #state{active = Conn} = State) ->
    cb_event({down, Endpoint, Reason}, interrupt(State#state{active = undefined}));
handle_conn({closed, Reason}, Endpoint, _Conn, State) ->
    cb_event({down, Endpoint, Reason}, State);
handle_conn({decode_error, Reason}, _Endpoint, _Conn, #state{name = Name} = State) ->
    logger:warning("iec60870 client ~p: incoming ASDU decode error: ~p",
                   [Name, Reason]),
    State;
handle_conn(_Other, _Endpoint, _Conn, State) ->
    State.

handle_asdu(#asdu{type = c_ic_na_1, coa = Coa} = Asdu, #state{running = Running} = State) ->
    case Running of
        #{Coa := #{request := Request, confirmed := Confirmed} = Entry} ->
            case iec60870_command:reply(Request, Asdu) of
                confirmed ->
                    restart_timer(Coa, State#state{
                        running = Running#{Coa := Entry#{confirmed := true}}});
                %% Unconfirmed, it ends an earlier interrogation: one that timed
                %% out, or that was running when this process was restarted.
                terminated when Confirmed -> finish(Coa, ok, State);
                failed when Confirmed -> finish(Coa, {error, failed}, State);
                {rejected, Cot} -> finish(Coa, {error, {rejected, Cot}}, State);
                _ -> State
            end;
        _ ->
            State
    end;
handle_asdu(#asdu{type = m_ei_na_1, coa = Coa,
                  objects = [#object{value = Coi, qualifier = Qualifier}]}, State) ->
    cb_optional(end_of_init, [Coa, Qualifier#{cause => Coi}], State);
handle_asdu(#asdu{type = Type, objects = [_ | _] = Objects, coa = Coa, cot = Cot,
                  test = Test} = Asdu, State0) ->
    case iec60870_point:interrogable(Type) orelse iec60870_point:is_counter(Type) of
        true ->
            State = extend_request(Coa, Cot, extend(Coa, Cot, State0)),
            Points = [{{Coa, O#object.ioa}, iec60870_point:from_object(Type, O)}
                      || O <- Objects],
            State1 = cb(points, [Points, #{cot => Cot, test => Test}], State),
            case {Cot, Objects} of
                {request, [#object{ioa = Ioa}]} ->
                    answer({c_rd_na_1, Coa, Ioa}, Asdu, State1);
                _ ->
                    State1
            end;
        false ->
            case Objects of
                [#object{ioa = Ioa}] -> answer({Type, Coa, Ioa}, Asdu, State0);
                _ -> State0
            end
    end;
handle_asdu(#asdu{}, State) ->
    State.

%%%===================================================================
%%% Interrogation
%%%===================================================================

request_interrogation(Coa, Qoi, #state{active = undefined} = State) ->
    cb_interrogation(Coa, Qoi, {error, not_active}, State);
request_interrogation(Coa, Qoi, #state{running = Running, waiting = Waiting} = State)
  when is_map_key(Coa, Running) ->
    State#state{waiting = Waiting ++ [{Coa, Qoi}]};
request_interrogation(Coa, Qoi, #state{active = Conn, running = Running, tag = Tag} = State) ->
    Request = #asdu{type = c_ic_na_1, cot = act, coa = Coa,
                    orig_addr = State#state.orig_addr,
                    objects = [#object{ioa = 0, value = Qoi}]},
    ok = iec60870_104_conn:send_asdu(Conn, Request, Tag),
    State#state{tag = Tag + 1,
                running = Running#{Coa => #{request => Request, qoi => Qoi, tag => Tag,
                                            confirmed => false,
                                            timer => start_timer(Coa, State)}}}.

finish(Coa, Result, #state{running = Running0, waiting = Waiting0} = State0) ->
    {#{qoi := Qoi, timer := Timer}, Running} = maps:take(Coa, Running0),
    _ = erlang:cancel_timer(Timer),
    State = cb_interrogation(Coa, Qoi, Result, State0#state{running = Running}),
    case lists:keytake(Coa, 1, Waiting0) of
        {value, {Coa, Next}, Waiting} ->
            request_interrogation(Coa, Next, State#state{waiting = Waiting});
        false ->
            State
    end.

%% Data transfer ended: nothing is carried over to the next connection.
interrupt(#state{running = Running, waiting = Waiting, requests = Requests} = State00) ->
    State0 = lists:foldl(fun(Key, Acc) -> end_request(Key, outcome_unknown, Acc) end,
                         State00, maps:keys(Requests)),
    State = maps:fold(fun(Coa, #{qoi := Qoi, timer := Timer}, Acc) ->
                              _ = erlang:cancel_timer(Timer),
                              cb_interrogation(Coa, Qoi, {error, interrupted}, Acc)
                      end, State0#state{running = #{}, waiting = []}, Running),
    lists:foldl(fun({Coa, Qoi}, Acc) ->
                        cb_interrogation(Coa, Qoi, {error, not_active}, Acc)
                end, State, Waiting).

%% The causes for interrogated data have the same numbers as the qualifiers of
%% the interrogation (20 = station, 21..36 = groups).
extend(Coa, Cot, #state{running = Running} = State) ->
    case Running of
        #{Coa := #{qoi := Qoi}} ->
            case iec60870_cot:to_int(Cot) of
                Qoi -> restart_timer(Coa, State);
                _ -> State
            end;
        _ ->
            State
    end.

restart_timer(Coa, #state{running = Running} = State) ->
    #{Coa := #{timer := Old} = Entry} = Running,
    _ = erlang:cancel_timer(Old),
    State#state{running = Running#{Coa := Entry#{timer := start_timer(Coa, State)}}}.

start_timer(Coa, #state{timeout = Timeout}) ->
    erlang:start_timer(Timeout, self(), {interrogation, Coa}).

%%%===================================================================
%%% Commands and system functions
%%%===================================================================

new_request(Function, Spec, Since, #state{params = Params, tag = Tag} = State) ->
    Env = #{params => Params, timeout => State#state.command_timeout,
            now => erlang:system_time(millisecond), tsc => Tag band 16#FFFF},
    maybe
        {ok, Request} ?= iec60870_client_request:new(Function, Spec, Env),
        true ?= State#state.active =/= undefined orelse {error, not_active},
        false ?= is_map_key(iec60870_client_request:key(Request), State#state.requests)
            andalso {error, busy},
        %% This process was held up by a callback. What was asked for that long
        %% ago may not be wanted any more.
        true ?= now_ms() - Since < iec60870_client_request:timeout(Request)
            orelse {error, not_sent},
        {ok, Request}
    end.

%% The first ASDU of a request, or the execute after its select.
send_request(Request, From, #state{active = Conn, tag = Tag, requests = Requests} = State) ->
    Key = iec60870_client_request:key(Request),
    ok = iec60870_104_conn:send_asdu(Conn, iec60870_client_request:asdu(Request), Tag),
    State#state{tag = Tag + 1,
                requests = Requests#{Key => #{request => Request, from => From, tag => Tag,
                                              timer => start_request_timer(Key, Request)}}}.

answer(Key, Asdu, #state{requests = Requests} = State) ->
    case Requests of
        #{Key := #{request := Request, from := From, timer := Timer} = Entry} ->
            case iec60870_client_request:reply(Request, Asdu) of
                nomatch ->
                    State;
                {wait, Next} ->
                    _ = erlang:cancel_timer(Timer),
                    New = Entry#{request := Next, timer := start_request_timer(Key, Next)},
                    State#state{requests = Requests#{Key := New}};
                {send, Next} ->
                    _ = erlang:cancel_timer(Timer),
                    send_request(Next, From, State);
                {done, Result} ->
                    reply(Key, Result, State)
            end;
        _ ->
            State
    end.

end_request(Key, Reason, #state{requests = Requests} = State) ->
    #{Key := #{request := Request}} = Requests,
    reply(Key, iec60870_client_request:result(Request, Reason), State).

reply(Key, Result, #state{requests = Requests0} = State) ->
    {#{from := From, timer := Timer}, Requests} = maps:take(Key, Requests0),
    _ = erlang:cancel_timer(Timer),
    ok = gen_server:reply(From, Result),
    State#state{requests = Requests}.

%% Counters that arrive show that their interrogation is still going on.
extend_request(Coa, Cot, #state{requests = Requests} = State) ->
    Key = {c_ci_na_1, Coa, 0},
    case Requests of
        #{Key := #{request := Request, timer := Timer} = Entry} ->
            case iec60870_client_request:data_cot(Request) of
                Cot ->
                    _ = erlang:cancel_timer(Timer),
                    New = Entry#{timer := start_request_timer(Key, Request)},
                    State#state{requests = Requests#{Key := New}};
                _ ->
                    State
            end;
        _ ->
            State
    end.

start_request_timer(Key, Request) ->
    erlang:start_timer(iec60870_client_request:timeout(Request), self(), {request, Key}).

now_ms() ->
    erlang:monotonic_time(millisecond).

%%%===================================================================
%%% Callback module
%%%===================================================================

start_callback(Mod, Args) ->
    _ = code:ensure_loaded(Mod),
    try Mod:init(Args) of
        {ok, CbState} -> {ok, CbState};
        Other -> {error, {bad_return, Other}}
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.

cb_event(Event, State) ->
    cb_optional(connection_event, [Event], State).

cb_interrogation(Coa, Qoi, Result, State) ->
    cb_optional(interrogation, [Coa, Qoi, Result], State).

cb_optional(Function, Args, #state{cb_mod = Mod} = State) ->
    case erlang:function_exported(Mod, Function, length(Args) + 1) of
        true -> cb(Function, Args, State);
        false -> State
    end.

cb(Function, Args, #state{cb_mod = Mod, cb_state = CbState0} = State) ->
    {ok, CbState} = apply(Mod, Function, Args ++ [CbState0]),
    State#state{cb_state = CbState}.
