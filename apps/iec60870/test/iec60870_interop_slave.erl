%%% Runs `interop/slave_driver.c' (lib60870's CS104 slave) as an Erlang port
%%% owned by the calling process. See the C file for the line protocol.
-module(iec60870_interop_slave).

-export([start/2, port/1, spontaneous/3, expect/2, stop/1]).

-define(TIMEOUT, 5000).

%% Start the slave on 127.0.0.1. `Groups' is one list of client IP strings per
%% redundancy group. Returns once the slave is listening.
start(Driver, Groups) ->
    TcpPort = free_port(),
    Args = ["127.0.0.1", integer_to_list(TcpPort)]
        ++ [lists:flatten(lists:join(",", Ips)) || Ips <- Groups],
    Port = open_port({spawn_executable, Driver},
                     [{args, Args}, {line, 256}, binary, exit_status, use_stdio]),
    Slave = {Port, TcpPort},
    _ = expect(Slave, "READY"),
    Slave.

port({_Port, TcpPort}) ->
    TcpPort.

%% Queue a spontaneous single point; returns once it is in the slave's queue.
spontaneous({Port, _} = Slave, Ioa, Value) ->
    Bit = case Value of true -> 1; false -> 0 end,
    true = port_command(Port, io_lib:format("spont ~b ~b~n", [Ioa, Bit])),
    _ = expect(Slave, io_lib:format("QUEUED ~b", [Ioa])),
    ok.

%% Wait for an output line starting with `Prefix' and return it. Other lines
%% stay in the mailbox, so events of different connections may be awaited in
%% any order.
expect({Port, _}, Prefix0) ->
    Prefix = iolist_to_binary(Prefix0),
    expect(Port, Prefix, byte_size(Prefix),
           erlang:monotonic_time(millisecond) + ?TIMEOUT, []).

expect(Port, Prefix, Size, Deadline, Skipped) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, {eol, <<Prefix:Size/binary, _/binary>> = Line}}} ->
            requeue(Skipped),
            Line;
        {Port, {data, _}} = Msg ->
            expect(Port, Prefix, Size, Deadline, [Msg | Skipped]);
        {Port, {exit_status, Status}} ->
            error({slave_exited, Status, lists:reverse(Skipped)})
    after Left ->
        error({slave_timeout, Prefix, lists:reverse(Skipped)})
    end.

requeue(Skipped) ->
    lists:foreach(fun(Msg) -> self() ! Msg end, lists:reverse(Skipped)).

%% Closing the port closes the slave's stdin, which makes it exit.
stop({Port, _}) ->
    _ = catch port_close(Port),
    ok.

%% lib60870 cannot report an ephemeral port, so reserve one and release it.
free_port() ->
    {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    ok = gen_tcp:close(L),
    Port.
