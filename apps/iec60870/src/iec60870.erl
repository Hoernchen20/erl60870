-module(iec60870).
-moduledoc """
Top-level convenience API for library-managed servers and clients
(`docs/DESIGN.md` sections 9 and 14).

`start_server/2` grafts a server subtree under the library's
`iec60870_instances_sup` and registers its name with `m:iec60870_registry`;
`stop_server/1` tears it back down. To embed a server in your own supervision
tree use `iec60870_server:start_link/1` instead.

`start_client/2`, `stop_client/1` and `iec60870_client:start_link/1` do the same
for a client. A client and a server may have the same name.
""".

-export([start_server/2, stop_server/1, which_servers/0]).
-export([start_client/2, stop_client/1, which_clients/0]).

-doc """
Start a server named `Name` from the `docs/DESIGN.md` section 9 config map.
`Name` is then usable as the first argument to the `m:iec60870_server` API.
""".
-spec start_server(iec60870_registry:name(), map()) ->
        {ok, pid()} | {error, term()}.
start_server(Name, Config) when is_map(Config) ->
    ChildSpec = #{id => Name,
                  start => {iec60870_server_sup, start_link,
                            [Name, Config#{name => Name}]},
                  restart => transient,
                  type => supervisor,
                  shutdown => infinity,
                  modules => [iec60870_server_sup]},
    case supervisor:start_child(iec60870_instances_sup, ChildSpec) of
        {ok, Pid} ->
            case iec60870_registry:register_name(Name, Pid) of
                yes ->
                    {ok, Pid};
                no ->
                    _ = supervisor:terminate_child(iec60870_instances_sup, Name),
                    _ = supervisor:delete_child(iec60870_instances_sup, Name),
                    {error, {already_registered, Name}}
            end;
        {error, already_present} ->
            _ = supervisor:delete_child(iec60870_instances_sup, Name),
            start_server(Name, Config);
        {error, _} = Error ->
            Error
    end.

-doc "Stop and forget a server started with `start_server/2`.".
-spec stop_server(iec60870_registry:name()) -> ok.
stop_server(Name) ->
    _ = supervisor:terminate_child(iec60870_instances_sup, Name),
    _ = supervisor:delete_child(iec60870_instances_sup, Name),
    _ = iec60870_registry:unregister_name(Name),
    ok.

-doc "Every running library-managed server.".
-spec which_servers() -> [{iec60870_registry:name(), pid()}].
which_servers() ->
    [{Name, Pid} || {Name, Pid, _, [iec60870_server_sup]} <- instances(), is_pid(Pid)].

-doc """
Start a client named `Name`; see `m:iec60870_client` for the configuration.
Returns before the connection is open.
""".
-spec start_client(term(), map()) ->
        {ok, pid()} | {error, iec60870_client_config:reason() | term()}.
start_client(Name, Config) when is_map(Config) ->
    Id = {iec60870_client, Name},
    ChildSpec = #{id => Id,
                  start => {iec60870_client_sup, start_link, [Name, Config#{name => Name}]},
                  restart => transient,
                  type => supervisor,
                  shutdown => infinity,
                  modules => [iec60870_client_sup]},
    case supervisor:start_child(iec60870_instances_sup, ChildSpec) of
        {ok, Pid} when is_pid(Pid) ->
            {ok, Pid};
        {error, already_present} ->
            _ = supervisor:delete_child(iec60870_instances_sup, Id),
            start_client(Name, Config);
        {error, {already_started, _}} ->
            {error, {already_registered, Name}};
        {error, {Reason, Spec}} when element(1, Spec) =:= child ->
            {error, Reason};
        {error, Reason} ->
            {error, Reason}
    end.

-doc "Close the connection and forget a client started with `start_client/2`.".
-spec stop_client(term()) -> ok.
stop_client(Name) ->
    Id = {iec60870_client, Name},
    _ = supervisor:terminate_child(iec60870_instances_sup, Id),
    _ = supervisor:delete_child(iec60870_instances_sup, Id),
    ok.

-doc "Every running library-managed client.".
-spec which_clients() -> [{term(), pid()}].
which_clients() ->
    [{Name, Pid} || {{iec60870_client, Name}, Pid, _, [iec60870_client_sup]} <- instances(),
                    is_pid(Pid)].

instances() ->
    supervisor:which_children(iec60870_instances_sup).
