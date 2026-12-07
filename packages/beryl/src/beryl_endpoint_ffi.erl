-module(beryl_endpoint_ffi).
-export([publish/2, lookup/1]).

%% The subject is opaque here. Gleam checks that the publisher owns it.
%% This key cannot collide with the queue key or binary presence topics.
publish(Name, Subject) ->
    Index = case ets:info(Name, owner) of
        undefined -> ets:new(Name, [named_table, protected, set]);
        Owner when Owner =:= self() -> Name;
        _ -> erlang:error(endpoint_name_owned_by_another_process)
    end,
    case {ets:info(Index, type), ets:info(Index, protection),
          ets:info(Index, heir)} of
        {set, protected, none} ->
            true = ets:insert(Index, {?MODULE, Subject, self()}),
            nil;
        _ -> erlang:error(invalid_endpoint_index)
    end.

%% Read the subject and publisher together. A concurrent exit can remove the
%% table, but cannot pair an old subject with a replacement actor's PID.
lookup(Name) ->
    try ets:lookup(Name, ?MODULE) of
        [{?MODULE, Subject, Owner}] -> {ok, {Subject, Owner}};
        [] -> {error, nil}
    catch
        error:badarg -> {error, nil}
    end.
