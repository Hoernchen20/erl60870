-module(iec60870_client_sup).
-moduledoc """
Per-client supervision subtree (`docs/DESIGN.md` section 14).

`rest_for_one`, children in start order:

1. `m:iec60870_client_conn_sup` — the open connections.
2. `m:iec60870_client_group` — opens connections and starts data transfer.
3. `m:iec60870_client_ctl` — callback module, interrogation. If it crashes
   alone the connection survives, and it interrogates the station again.

The supervisor owns a table with the present role (`iec60870_client:set_role/2`),
so that a restarted group does not fall back to the configured one: a node that
has handed over would start data transfer again.
""".
-behaviour(supervisor).

-export([start_link/2, child/2]).
-export([init/1]).

-doc "Fails with `iec60870_client_config`'s reason if the configuration is bad.".
-spec start_link(term(), map()) ->
          {ok, pid()} | {error, iec60870_client_config:reason() | term()}.
start_link(Name, Config0) ->
    case iec60870_client_config:new(Config0) of
        {ok, Config} ->
            case supervisor:start_link(?MODULE, {Name, Config}) of
                {ok, Pid} -> {ok, Pid};
                {error, Reason} -> {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

-doc "The pid of a child of a running subtree, or `undefined`.".
-spec child(pid(), module()) -> pid() | undefined.
child(Sup, Id) ->
    case lists:keyfind(Id, 1, supervisor:which_children(Sup)) of
        {_, Pid, _, _} when is_pid(Pid) -> Pid;
        _ -> undefined
    end.

-spec init({term(), iec60870_client_config:config()}) ->
        {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({Name, Config}) ->
    Role = ets:new(iec60870_client_role, [public]),
    true = ets:insert(Role, {role, maps:get(role, Config)}),
    SupFlags = #{strategy => rest_for_one, intensity => 4, period => 30},
    Children =
        [#{id => iec60870_client_conn_sup,
           start => {iec60870_client_conn_sup, start_link, [Name]},
           type => supervisor,
           shutdown => infinity},
         #{id => iec60870_client_group,
           start => {iec60870_client_group, start_link, [Name, Config, Role]},
           shutdown => 5000},
         #{id => iec60870_client_ctl,
           start => {iec60870_client_ctl, start_link, [Name, Config]},
           shutdown => 5000}],
    {ok, {SupFlags, Children}}.
