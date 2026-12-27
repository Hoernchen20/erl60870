-module(iec60870_client).
-moduledoc """
User-facing client API and callback behaviour: a controlling station for
IEC 60870-5-104 (`docs/DESIGN.md` section 14).

> #### In development {: .warning}
>
> The client connects to one endpoint over plain TCP, interrogates the station
> and receives its data. Commands, several endpoints and TLS are not there yet.

A client is a supervision subtree. Start it under the library with
`iec60870:start_client/2`, or under your own supervisor with `start_link/1`:

```erlang
{ok, _} = iec60870:start_client(rtu7, #{
    endpoints        => [#{host => {10, 0, 0, 5}}],
    common_addresses => [1],
    callback         => {my_scada, #{}}
}).
```

It connects, starts data transfer and interrogates each common address. When
the connection is lost it does the same again, so after every
`{activated, _}` the values are brought up to date by themselves. A client that
cannot reach its station is not an error: it keeps trying, and
`c:connection_event/2` is told about each attempt.

## Configuration

| Key | Default | |
|---|---|---|
| `endpoints` | required | a list with one `t:iec60870_client_config:endpoint/0`; `port` defaults to 2404 |
| `common_addresses` | required | the stations to interrogate; the global address is not supported |
| `callback` | required | `{Module, Args}`, a module with this behaviour |
| `transport` | `tcp` | or `{tcp, Options}` for `gen_tcp:connect/3` |
| `on_activated` | `[interrogation]` | `[]` to do no interrogation by itself |
| `interrogation_timeout` | 30000 | ms without any answer or data belonging to the interrogation |
| `reconnect` | `#{min => 1000, max => 30000}` | ms before the next attempt, doubled after each failure |
| `params` | `#{}` | `k`, `w`, `t0` to `t3`, `max_outbox`, `cot_size`, `coa_size`, `ioa_size` (see `t:iec60870_104_conn:params/0`), and `orig_addr`, the originator address sent |

Unknown keys and bad values are refused at the start.

## Callbacks

The callbacks run in one process of the client, one after the other and in the
order things were received. Data is acknowledged to the station before the
callback has seen it, so a crash can lose events; the interrogation that follows
brings back current values only. If a callback crashes, the client starts over
with `c:init/1` on the same connection. After repeated crashes it stops for
good, unless your own supervisor restarts it.
""".

-export([start_link/1, interrogate/2, interrogate/3, info/1]).

-export_type([client_ref/0, conn_event/0, interrogation_error/0, point_info/0, info/0]).

-doc "The client's name, or the pid of its supervisor.".
-type client_ref() :: term() | pid().

-doc """
Connection lifecycle, as passed to `c:connection_event/2`: `connected` when the
connection is open, `activated` once the station has confirmed STARTDT, and
`down` when the connection is lost or could not be opened. There is no separate
event for the end of data transfer when an active connection goes `down`.
""".
-type conn_event() ::
        {connected, iec60870_client_config:endpoint(), iec60870_104_conn:peer()}
      | {activated, iec60870_client_config:endpoint()}
      | {down, iec60870_client_config:endpoint(),
         iec60870_104_conn:closed_reason() | {connection_crashed, term()}}.

-doc """
Why an interrogation did not complete:

- `{rejected, Cot}` — refused by the station: `act_con` for a negative
  confirmation, or the reason given, such as `unknown_coa`.
- `failed` — confirmed, but terminated negatively.
- `timeout` — no answer and no data for `interrogation_timeout`.
- `interrupted` — the connection was lost meanwhile.
- `not_active` — data transfer was not started; nothing was sent.
- `not_sent` — too many ASDUs were waiting to be sent.
- `bad_address` — the global address, or one too large for `coa_size`.
""".
-type interrogation_error() :: {rejected, iec60870_cot:cot()} | failed | timeout
                             | interrupted | not_active | not_sent | bad_address.

-doc """
What the points of one `c:points/3` call have in common. `cot` tells why they
were sent: `spontaneous`, `interrogated_station`, `{interrogated_group, N}`,
`background`, `periodic`, and so on. With `test` true the station marked them as
test data, which must not be taken for the state of the process.
""".
-type point_info() :: #{cot := iec60870_cot:cot(), test := boolean()}.

-doc """
One entry per endpoint. `state` is `connecting`, `connected` (open, but data
transfer not started), `active`, or `waiting` for the next attempt. `detached`
exists only for a moment while the client starts. `peer` is there while a
connection is open.
""".
-type info() :: [#{endpoint := iec60870_client_config:endpoint(),
                   state := detached | connecting | connected | active | waiting,
                   peer => iec60870_104_conn:peer()}].

%%%===================================================================
%%% Callback behaviour
%%%===================================================================

-callback init(Args :: term()) -> {ok, CbState :: term()}.

-doc """
Data from the station, one call per ASDU: monitored values and counters, in the
order they were sent. The address `{Coa, Ioa}` is the one used with
`iec60870_server:update/3`. After a reconnect the station may repeat events.
""".
-callback points(Points :: [{{Coa :: 0..65535, Ioa :: non_neg_integer()},
                             iec60870_point:received()}, ...],
                 Info :: point_info(), CbState :: term()) ->
    {ok, CbState :: term()}.

-callback connection_event(conn_event(), CbState :: term()) ->
    {ok, CbState :: term()}.

-doc """
The end of an interrogation, whether asked for by `interrogate/3` or started by
the client itself. On `ok` all its values have been passed to `c:points/3`.
`Qoi` is 20 for the station, 21 to 36 for group 1 to 16.
""".
-callback interrogation(Coa :: 0..65535, Qoi :: 20..36,
                        Result :: ok | {error, interrogation_error()},
                        CbState :: term()) ->
    {ok, CbState :: term()}.

-doc """
A station has reported the end of its initialization (M_EI_NA_1). `cause` is
0 for local power on, 1 for local manual reset, 2 for remote reset;
`local_change` tells that local parameters were changed.

Its values may be outdated then. The client does not interrogate because of
this, as many stations send it on every STARTDT, where it does so anyway. If
yours can restart without the connection being lost, for example behind a
concentrator, call `interrogate/2` here.
""".
-callback end_of_init(Coa :: 0..65535,
                      Info :: #{cause := 0..127, local_change := boolean()},
                      CbState :: term()) ->
    {ok, CbState :: term()}.

-optional_callbacks([connection_event/2, interrogation/4, end_of_init/3]).

%%%===================================================================
%%% API
%%%===================================================================

-doc """
Start a client under the caller's supervisor. `Config` is described above and
must contain a `name`, unique among the clients on this node. Returns before the
connection is open. The application `iec60870` must be running.
""".
-spec start_link(map()) ->
          {ok, pid()} | {error, iec60870_client_config:reason() | term()}.
start_link(#{name := Name} = Config) ->
    iec60870_client_sup:start_link(Name, Config);
start_link(Config) when is_map(Config) ->
    {error, {missing, name}}.

-doc "Interrogate a station: `interrogate(Client, Coa, 20)`.".
-spec interrogate(client_ref(), 0..65535) -> ok.
interrogate(Client, Coa) ->
    interrogate(Client, Coa, 20).

-doc """
Interrogate the station (`Qoi` 20) or a group (21 to 36 for group 1 to 16) at a
common address. Returns at once; `c:interrogation/4` tells the outcome, also if
nothing could be sent. If one is running for the same address, this one is sent
after it.

May be called from a callback, then with the client's name rather than its pid.
""".
-spec interrogate(client_ref(), 0..65535, 20..36) -> ok.
interrogate(Client, Coa, Qoi)
  when is_integer(Coa), Coa >= 0, Coa =< 65535, is_integer(Qoi), Qoi >= 20, Qoi =< 36 ->
    iec60870_client_ctl:interrogate(process(Client, client_ctl, iec60870_client_ctl),
                                    Coa, Qoi).

-doc "A snapshot of the client's connection, for monitoring.".
-spec info(client_ref()) -> info().
info(Client) ->
    iec60870_client_group:info(process(Client, client_group, iec60870_client_group)).

%%%===================================================================
%%% Internal
%%%===================================================================

process(Sup, _Key, Module) when is_pid(Sup) ->
    require(iec60870_client_sup:child(Sup, Module));
process(Name, Key, _Module) ->
    require(iec60870_registry:whereis_name({Key, Name})).

require(undefined) -> error(unknown_client);
require(Pid) -> Pid.
