%%% A redundant control centre: a client on each of two Erlang nodes, one started
%%% and one standing by (`iec60870_client:set_role/2', docs/DESIGN.md section 14).
%%% Each has its own address, both in one redundancy group of this library's
%%% server, which runs on the test node. The test plays the application that
%%% decides who leads.
%%%
%%% The nodes are controlled over standard I/O, not Erlang distribution: the
%%% client needs none, and so the suite needs no epmd.
-module(iec60870_client_nodes_SUITE).

-include_lib("common_test/include/ct.hrl").

-export([suite/0, all/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([hands_over/1, node_dies/1, both_active/1]).
%% called on the other nodes
-export([start_inbox/0, in_inbox/1, start_client/2, next/0, quiet/0]).

-define(IP1, {127, 0, 0, 1}).
-define(IP2, {127, 0, 0, 2}).
-define(CLIENT, scada).
-define(INBOX, iec60870_client_nodes_inbox).

suite() ->
    [{timetrap, {seconds, 60}}].

all() ->
    [hands_over, node_dies, both_active].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(iec60870),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(TC, Config) ->
    {ok, _} = iec60870:start_server(TC, server_config()),
    Port = iec60870_server:listener_port(TC),
    [{server, TC}, {nodes, [start_node(Port, Ip) || Ip <- [?IP1, ?IP2]]} | Config].

end_per_testcase(_TC, Config) ->
    _ = [catch peer:stop(Node) || Node <- ?config(nodes, Config)],
    iec60870:stop_server(?config(server, Config)).

server_config() ->
    #{transport => {tcp, [{ip, ?IP1}, {port, 0}]},
      common_addresses => [1],
      redundancy => #{mode => multiple,
                      groups => [#{name => centre,
                                   match => [{ip, ?IP1, 32}, {ip, ?IP2, 32}]}]},
      data_model => {iec60870_dm_ets,
                     #{points => [{{1, 100}, #{type => m_sp_na_1, value => true}}]}},
      callback => {iec60870_client_test_station, self()}}.

%%%===================================================================
%%% Cases
%%%===================================================================

%% There and back. What happens while nobody leads goes to the new leader, and
%% nothing is repeated that the old one has received.
hands_over(Config) ->
    [A, B] = ?config(nodes, Config),
    [] = lead(A),
    lists:foreach(
      fun({From, To, Ioa}) ->
              ok = event(Config, Ioa),
              Ioa = received(From),
              {error, not_active} = client(To, test, [1]),
              ok = client(From, set_role, [standby]),
              {deactivated, _} = call(From, next),
              ok = event(Config, Ioa + 1),
              [Missed] = lead(To),
              Missed = Ioa + 1,
              ok = client(To, test, [1]),
              {error, not_active} = client(From, test, [1]),
              [#{state := connected}] = client(From, info, []),
              ok = call(From, quiet)
      end, [{A, B, 300}, {B, A, 310}]).

%% Without any goodbye: the runtime ends while its client leads.
node_dies(Config) ->
    [A, B] = ?config(nodes, Config),
    [] = lead(A),
    Monitor = monitor(process, A),
    ok = peer:cast(A, erlang, halt, [1, [{flush, false}]]),
    receive {'DOWN', Monitor, _, _, _} -> ok end,
    ok = event(Config, 300),
    [300] = lead(B),
    ok = event(Config, 301),
    301 = received(B).

%% The new leader starts before the old one has stepped down, for example because
%% they do not see each other. Our server feeds the newer one and keeps both
%% connections. The old one stepping down late does no harm.
both_active(Config) ->
    [A, B] = ?config(nodes, Config),
    [] = lead(A),
    [] = lead(B),
    ok = event(Config, 300),
    300 = received(B),
    %% the event would have come before this answer
    ok = client(A, test, [1]),
    ok = call(A, quiet),
    ok = client(A, set_role, [standby]),
    ok = event(Config, 301),
    301 = received(B).

%%%===================================================================
%%% Helpers
%%%===================================================================

%% A node with a client standing by.
start_node(Port, Ip) ->
    Paths = [filename:absname(P) || P <- code:get_path(), filelib:is_dir(P)],
    {ok, Node, _} = peer:start(#{connection => standard_io, wait_boot => 30000,
                                 args => ["-pa" | Paths]}),
    {ok, _} = peer:call(Node, application, ensure_all_started, [iec60870]),
    ok = peer:call(Node, ?MODULE, start_inbox, []),
    ok = call(Node, start_client, [Port, Ip]),
    {connected, _, {?IP1, Port}} = call(Node, next),
    Node.

%% Make a node the leader. Returns the addresses of the events that came until the
%% station was interrogated.
lead(Node) ->
    ok = client(Node, set_role, [active]),
    {activated, _} = call(Node, next),
    until_interrogated(Node).

until_interrogated(Node) ->
    case call(Node, next) of
        {interrogation, 1, 20, ok} -> [];
        {points, [{{1, Ioa}, _}], #{cot := spontaneous}} -> [Ioa | until_interrogated(Node)];
        {points, _, #{cot := interrogated_station}} -> until_interrogated(Node);
        {end_of_init, 1, _} -> until_interrogated(Node)
    end.

received(Node) ->
    {points, [{{1, Ioa}, #{value := true}}], #{cot := spontaneous}} = call(Node, next),
    Ioa.

event(Config, Ioa) ->
    iec60870_server:update(?config(server, Config), {1, Ioa},
                           #{type => m_sp_na_1, value => true}).

client(Node, Function, Args) ->
    peer:call(Node, iec60870_client, Function, [?CLIENT | Args], 20000).

call(Node, Function) -> call(Node, Function, []).

call(Node, Function, Args) ->
    peer:call(Node, ?MODULE, in_inbox, [{Function, Args}], 20000).

%%%===================================================================
%%% On the other nodes
%%%===================================================================

%% A process that lives as long as the node and gets the reports of the callback
%% module. It runs what needs its mailbox.
start_inbox() ->
    Caller = self(),
    Pid = spawn(fun() ->
                        true = register(?INBOX, self()),
                        Caller ! {self(), ready},
                        inbox()
                end),
    receive {Pid, ready} -> ok end.

inbox() ->
    receive
        {run, From, Ref, {Function, Args}} ->
            From ! {Ref, apply(?MODULE, Function, Args)},
            inbox()
    end.

in_inbox(Call) ->
    Ref = monitor(process, ?INBOX),
    ?INBOX ! {run, self(), Ref, Call},
    receive
        {Ref, Result} -> demonitor(Ref, [flush]), Result;
        {'DOWN', Ref, _, _, Reason} -> error(Reason)
    end.

start_client(Port, Ip) ->
    {ok, _} = iec60870:start_client(
                ?CLIENT, #{endpoints => [#{host => ?IP1, port => Port, local_ip => Ip}],
                           common_addresses => [1],
                           role => standby,
                           callback => {iec60870_client_test_cb, {endpoints, self()}}}),
    init = next(),
    ok.

next() -> iec60870_client_test_cb:next().
quiet() -> iec60870_client_test_cb:quiet().
