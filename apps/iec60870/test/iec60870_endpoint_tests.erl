%%% Unit tests for the choice of the connection to start (docs/DESIGN.md
%%% section 14).
-module(iec60870_endpoint_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ORDER, [a, b, c]).

choose_test_() ->
    [{Title, ?_assertEqual(Expected, iec60870_endpoint:choose(?ORDER, Healthy, Last))}
     || {Title, Expected, Healthy, Last} <-
            [{"first start: configured order", {ok, a}, [c, a, b], undefined},
             {"first start: skips what is down", {ok, b}, [c, b], undefined},
             {"nothing healthy", none, [], a},
             {"failover goes to the next one", {ok, b}, [b, c], a},
             {"and wraps around", {ok, a}, [a, b], c},
             {"skipping what is down", {ok, a}, [a], b},
             %% a server that refuses STARTDT but accepts the reconnect must
             %% not be tried for ever while another one is healthy
             {"the last one is healthy again", {ok, b}, [a, b, c], a},
             {"the last one is the only one", {ok, a}, [a], a},
             {"the last one is no longer configured", {ok, b}, [b, c], z},
             {"healthy but not configured", none, [z], a}]].

single_endpoint_test() ->
    ?assertEqual({ok, a}, iec60870_endpoint:choose([a], [a], undefined)),
    ?assertEqual({ok, a}, iec60870_endpoint:choose([a], [a], a)),
    ?assertEqual(none, iec60870_endpoint:choose([a], [], a)).

%% {wait before the next attempt, delay to pass in next time}
backoff_test_() ->
    Limits = #{min => 1000, max => 5000},
    [{Title, ?_assertEqual(Expected, iec60870_endpoint:backoff(Delay, Active, Limits))}
     || {Title, Expected, Delay, Active} <-
            [{"first failure", {1000, 2000}, 1000, 0},
             {"doubles", {2000, 4000}, 2000, 0},
             {"up to the limit", {4000, 5000}, 4000, 0},
             {"and stays there", {5000, 5000}, 5000, 0},
             {"a lasting connection starts over", {1000, 2000}, 5000, 5000},
             %% two controlling stations closing each other's connection
             {"a short one does not", {5000, 5000}, 5000, 4999}]].
