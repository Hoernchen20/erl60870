-module(iec60870_client_config).
-moduledoc """
Checks a client's configuration and fills in the defaults (`docs/DESIGN.md`
section 14). Pure. Everything is checked before the client starts: a mistake
found only while connecting would look like a station that cannot be reached,
retried for ever.
""".

-export([new/1, endpoint/1, is_station_address/2]).

-export_type([config/0, endpoint/0, reason/0]).

-doc """
Where to connect: `host` is an IP address or a host name, `port` defaults to
2404, and `local_ip` is the source address. A station that assigns redundancy
groups by peer address identifies the client by it.
""".
-type endpoint() :: #{host := inet:ip_address() | inet:hostname(),
                      port := inet:port_number(),
                      local_ip => inet:ip_address()}.

-doc "A checked configuration. The keys are explained in `m:iec60870_client`.".
-type config() :: #{endpoints := [endpoint(), ...],
                    transport_opts := [term()],
                    params := map(),
                    common_addresses := [0..65534, ...],
                    on_activated := [interrogation],
                    interrogation_timeout := pos_integer(),
                    command_timeout := pos_integer(),
                    reconnect := #{min := pos_integer(), max := pos_integer()},
                    callback := {module(), term()}}.

-type reason() :: {missing, Key :: atom()}
                | {unknown_key, Key :: term()}
                | {bad_value, Key :: atom(), Value :: term()}.

-define(KEYS, [name, endpoints, transport, params, common_addresses, on_activated,
               interrogation_timeout, command_timeout, reconnect, callback]).
-define(PARAMS, [k, w, t0, t1, t2, t3, max_outbox, cot_size, coa_size, ioa_size,
                 orig_addr]).
-define(IS_POS(N), (is_integer(N) andalso N > 0)).

-spec new(map()) -> {ok, config()} | {error, reason()}.
new(Config) when is_map(Config) ->
    maybe
        ok ?= known(maps:keys(Config)),
        {ok, Endpoints} ?= required(endpoints, Config),
        {ok, Checked} ?= check(endpoints, Endpoints, fun endpoints/1),
        {ok, TransportOpts} ?= check(transport, maps:get(transport, Config, tcp),
                                     fun transport/1),
        {ok, Params} ?= check(params, maps:get(params, Config, #{}), fun params/1),
        {ok, Coas0} ?= required(common_addresses, Config),
        CoaSize = maps:get(coa_size, Params, 2),
        {ok, Coas} ?= check(common_addresses, Coas0, fun(V) -> addresses(V, CoaSize) end),
        {ok, OnActivated} ?= check(on_activated,
                                   maps:get(on_activated, Config, [interrogation]),
                                   fun on_activated/1),
        {ok, Timeout} ?= check(interrogation_timeout,
                               maps:get(interrogation_timeout, Config, 30000),
                               fun timeout/1),
        {ok, CommandTimeout} ?= check(command_timeout,
                                      maps:get(command_timeout, Config, 10000),
                                      fun timeout/1),
        {ok, Reconnect} ?= check(reconnect, maps:get(reconnect, Config, #{}),
                                 fun reconnect/1),
        {ok, Callback0} ?= required(callback, Config),
        {ok, Callback} ?= check(callback, Callback0,
                                fun({M, _} = V) when is_atom(M) -> {ok, V};
                                   (_) -> error end),
        {ok, #{endpoints => Checked, transport_opts => TransportOpts,
               params => Params, common_addresses => Coas,
               on_activated => OnActivated, interrogation_timeout => Timeout,
               command_timeout => CommandTimeout,
               reconnect => Reconnect, callback => Callback}}
    end.

-doc "Check one endpoint and fill in its default port.".
-spec endpoint(term()) -> {ok, endpoint()} | error.
endpoint(#{host := Host} = Endpoint0) ->
    Endpoint = maps:merge(#{port => 2404}, Endpoint0),
    Port = maps:get(port, Endpoint),
    ok_if(maps:keys(Endpoint) -- [host, port, local_ip] =:= []
          andalso is_host(Host)
          andalso ?IS_POS(Port) andalso Port =< 65535
          andalso inet:is_ip_address(maps:get(local_ip, Endpoint, {0, 0, 0, 0})),
          Endpoint);
endpoint(_) ->
    error.

-doc """
Whether `Coa` can be the address of a single station: it fits the width of the
common address and is not the global address, which is all ones.
""".
-spec is_station_address(term(), iec60870_asdu:coa_size()) -> boolean().
is_station_address(Coa, Size) ->
    is_integer(Coa) andalso Coa >= 0 andalso Coa < (1 bsl (8 * Size)) - 1.

%%%===================================================================
%%% Internal
%%%===================================================================

known(Keys) ->
    case Keys -- ?KEYS of
        [] -> ok;
        [Key | _] -> {error, {unknown_key, Key}}
    end.

required(Key, Config) ->
    case Config of
        #{Key := Value} -> {ok, Value};
        _ -> {error, {missing, Key}}
    end.

check(Key, Value, Fun) ->
    case Fun(Value) of
        {ok, _} = Ok -> Ok;
        error -> {error, {bad_value, Key, Value}}
    end.

%% Each only once: they are told apart by nothing but their contents.
endpoints([_ | _] = Endpoints) ->
    Checked = [E || {ok, E} <- lists:map(fun endpoint/1, Endpoints)],
    ok_if(length(lists:usort(Checked)) =:= length(Endpoints), Checked);
endpoints(_) ->
    error.

is_host([_ | _] = Name) -> io_lib:latin1_char_list(Name);
is_host(Name) when is_atom(Name) -> Name =/= undefined;
is_host(Ip) -> inet:is_ip_address(Ip).

transport(tcp) -> {ok, []};
transport({tcp, Opts}) when is_list(Opts) -> {ok, Opts};
transport(_) -> error.

params(Params) when is_map(Params) ->
    ok_if(maps:keys(Params) -- ?PARAMS =:= []
          andalso lists:member(maps:get(cot_size, Params, 2), [1, 2])
          andalso lists:member(maps:get(coa_size, Params, 2), [1, 2])
          andalso lists:member(maps:get(ioa_size, Params, 3), [1, 2, 3])
          andalso lists:member(maps:get(orig_addr, Params, 0), lists:seq(0, 255))
          andalso iec60870_104_conn:check_params(Params) =:= ok,
          Params);
params(_) ->
    error.

addresses([_ | _] = Coas, Size) ->
    ok_if(lists:all(fun(Coa) -> is_station_address(Coa, Size) end, Coas)
          andalso length(lists:usort(Coas)) =:= length(Coas),
          Coas);
addresses(_, _) ->
    error.

on_activated([]) -> {ok, []};
on_activated([interrogation]) -> {ok, [interrogation]};
on_activated(_) -> error.

timeout(V) when ?IS_POS(V) -> {ok, V};
timeout(_) -> error.

reconnect(Limits0) when is_map(Limits0) ->
    #{min := Min, max := Max} = Limits = maps:merge(#{min => 1000, max => 30000}, Limits0),
    ok_if(map_size(Limits) =:= 2 andalso ?IS_POS(Min) andalso ?IS_POS(Max)
          andalso Min =< Max,
          Limits);
reconnect(_) ->
    error.

ok_if(true, Value) -> {ok, Value};
ok_if(false, _Value) -> error.
