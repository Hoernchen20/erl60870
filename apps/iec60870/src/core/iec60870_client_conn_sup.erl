-module(iec60870_client_conn_sup).
-moduledoc """
Supervisor for a client's connections (`docs/DESIGN.md` section 14).

The children are temporary: `m:iec60870_104_conn` ends with its connection, and
opening a new one is up to `m:iec60870_client_group`.
""".
-behaviour(supervisor).

-export([start_link/1, start_conn/2, stop_all/1]).
-export([init/1]).

-spec start_link(term()) -> supervisor:startlink_ret().
start_link(Name) ->
    supervisor:start_link(?MODULE, Name).

-spec start_conn(pid(), iec60870_104_conn:connect_opts()) -> supervisor:startchild_ret().
start_conn(Sup, Opts) ->
    supervisor:start_child(Sup, [Opts]).

-doc "Close every connection. Returns once they are gone.".
-spec stop_all(pid()) -> ok.
stop_all(Sup) ->
    lists:foreach(fun({_, Pid, _, _}) when is_pid(Pid) ->
                          _ = supervisor:terminate_child(Sup, Pid);
                     (_) ->
                          ok
                  end, supervisor:which_children(Sup)).

-spec init(term()) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init(Name) ->
    %% fails if a client of that name is already running
    yes = iec60870_registry:register_name({client_conn_sup, Name}, self()),
    {ok, {#{strategy => simple_one_for_one},
          [#{id => iec60870_104_conn,
             start => {iec60870_104_conn, start_link, []},
             restart => temporary,
             shutdown => 5000}]}}.
