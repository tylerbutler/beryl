#!/usr/bin/env escript
%% #749: run from the repository root AFTER a dev/test build of beryl:
%% ERL_FLAGS='+S 4:4' escript scripts/presence-scaling.escript
%% Optional argument: an existing build/dev/erlang directory (never rebuilt here).
%% Uses public actor APIs and the existing native sync fixture's barriers.
%% No new FFI: gleam_json and lattice_presence already supply the required APIs;
%% native process reductions and VM-local call_count tracing are the measurement.
%% Each row is one sample, not a latency guarantee. Setup, JSON construction,
%% GC and list/count/diff assertions are excluded; driver/queue/callback costs,
%% actor GC and call_count instrumentation are included. No full-scan guard:
%% the same script must also run on the original baseline.
-mode(compile).

-define(P, 'beryl@presence').
-define(L, 'lattice_presence@presence_state').
-define(J, 'gleam@json').
-define(F, beryl_presence_distributed_test).
-define(HOT, <<"room:hot">>).
-define(REPS, 12).

main(Arguments) ->
    Build = case Arguments of
        [] -> "packages/beryl/build/dev/erlang";
        [Directory] -> Directory
    end,
    Paths = filelib:wildcard(filename:join([Build, "*", "ebin"])),
    true = Paths =/= [],
    ok = code:add_paths(Paths),
    {module, ?L} = code:ensure_loaded(?L),
    {module, ?F} = code:ensure_loaded(?F),
    {ok, _} = application:ensure_all_started(crypto),
    io:format("presence #749 OTP=~s schedulers=~p beam=~s md5=~s~n",
        [erlang:system_info(otp_release), erlang:system_info(schedulers_online),
         code:which(?P), binary:encode_hex(?P:module_info(md5))]),
    io:format("one sample/row; reductions=self+named actors; us=monotonic; "
              "calls=[online_list/1,get_by_topic/2]; setup/checks excluded~n"),
    lists:foreach(fun hot_topic/1, [0, 500, 2000]),
    lists:foreach(fun batch/1, [250, 500, 1000]),
    lists:foreach(fun metadata/1, [small, nested, large]),
    lists:foreach(fun identical_sync/1, [0, 500, 2000]),
    io:format("PASS: list/count/CRDT/diff replay, metadata and identical-sync assertions~n").

start(Replica, Replicate) ->
    Caller = self(),
    Tag = make_ref(),
    Config0 = ?P:default_config(Replica),
    Config1 = ?P:with_on_diff(Config0, fun(Diff) ->
        Caller ! {Tag, Diff},
        nil
    end),
    Config = case Replicate of
        false -> Config1;
        true ->
            ?P:with_broadcast_interval(?P:with_pubsub(Config1,
                'beryl@pubsub':config_with_scope(<<"presence_scaling">>)), 0)
    end,
    {ok, Handle} = ?P:start(Config),
    {ok, Pid} = 'gleam@erlang@process':subject_owner(?P:subject(Handle)),
    unlink(Pid),
    #{handle => Handle, pid => Pid, tag => Tag}.

stop(#{pid := Pid, tag := Tag}) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Monitor, process, Pid, _} -> ok
    after 5000 -> error({stop_timeout, Pid})
    end,
    %% DOWN fences this actor's earlier callback messages.
    _ = diffs(Tag),
    ok.

track(#{handle := Handle}, Topic, Key, Session, Meta) ->
    {ok, Reference} = ?P:track(Handle, Topic, Key, Session, Meta),
    Reference.

seed(Actor, Count) ->
    lists:foreach(fun(N) ->
        Key = integer_to_binary(N),
        _ = track(Actor, <<"unrelated:", Key/binary>>, Key, Key, ?J:null())
    end, lists:seq(1, Count)).

hot_topic(Unrelated) ->
    Actor = start(<<"hot">>, false),
    try
        seed(Actor, Unrelated),
        lists:foreach(fun(N) ->
            Key = integer_to_binary(N),
            _ = track(Actor, ?HOT, Key, <<"fixed">>, ?J:null())
        end, lists:seq(1, 4)),
        Model0 = verify(Actor, #{}),
        %% One warmup cycle before the measured phases.
        Warm = track(Actor, ?HOT, <<"warm">>, <<"warm">>, ?J:null()),
        {ok, Warm2} = ?P:update(maps:get(handle, Actor), Warm, ?J:null()),
        {ok, nil} = ?P:untrack(maps:get(handle, Actor), Warm2),
        Model1 = verify(Actor, Model0),
        Label = io_lib:format("hot unrelated=~p fixed=4 peak=16", [Unrelated]),
        mutation_phases(Actor, Label, ?J:null(), Model1),
        {ok, 4} = ?P:count(maps:get(handle, Actor), ?HOT)
    after stop(Actor)
    end.

mutation_phases(Actor = #{handle := Handle}, Label, Meta, Model0) ->
    Refs = measure([Label, " track"], [Actor], ?REPS, fun() ->
        [track(Actor, ?HOT, integer_to_binary(N), <<"measured">>, Meta)
         || N <- lists:seq(1, ?REPS)]
    end),
    Model1 = verify(Actor, Model0),
    assert_metadata(Handle, Refs, Meta),
    NewRefs = measure([Label, " update"], [Actor], ?REPS, fun() ->
        [begin {ok, New} = ?P:update(Handle, Ref, Meta), New end || Ref <- Refs]
    end),
    Model2 = verify(Actor, Model1),
    true = length(NewRefs) =:= ?REPS,
    assert_metadata(Handle, NewRefs, Meta),
    measure([Label, " untrack"], [Actor], ?REPS, fun() ->
        lists:foreach(fun(Ref) -> {ok, nil} = ?P:untrack(Handle, Ref) end, NewRefs)
    end),
    verify(Actor, Model2).

batch(Count) ->
    Actor = start(<<"batch">>, false),
    try
        lists:foreach(fun(N) ->
            _ = track(Actor, ?HOT, integer_to_binary(N), <<"batch">>, ?J:null())
        end, lists:seq(1, Count)),
        Model = verify(Actor, #{}),
        {ok, Count} = ?P:count(maps:get(handle, Actor), ?HOT),
        measure(io_lib:format("untrack_all same_topic=~p", [Count]), [Actor], 1,
            fun() -> {ok, nil} = ?P:untrack_all(maps:get(handle, Actor), <<"batch">>) end),
        [Diff] = diffs(maps:get(tag, Actor)),
        [] = ?P:diff_joins(Diff, ?HOT),
        Count = length(?P:diff_leaves(Diff, ?HOT)),
        _ = check(Actor, replay(Diff, Model)),
        {ok, 0} = ?P:count(maps:get(handle, Actor), ?HOT)
    after stop(Actor)
    end.

metadata(Kind) ->
    Meta = case Kind of
        small -> ?J:object([{<<"value">>, ?J:int(1)}]);
        nested -> lists:foldl(fun(_, Inner) ->
            ?J:object([{<<"child">>, ?J:preprocessed_array([Inner])}])
        end, ?J:string(<<"leaf">>), lists:seq(1, 12));
        large -> ?J:object([{integer_to_binary(N),
            ?J:string(binary:copy(<<"x">>, 128))} || N <- lists:seq(1, 256)])
    end,
    Actor = start(<<"metadata">>, false),
    try
        Label = io_lib:format("metadata kind=~p bytes=~p", [Kind, byte_size(?J:to_string(Meta))]),
        _ = mutation_phases(Actor, Label, Meta, #{})
    after stop(Actor)
    end.

assert_metadata(Handle, Refs, Meta) ->
    Expected = json:decode(?J:to_string(Meta)),
    {ok, Entries} = ?P:list(Handle, ?HOT),
    Actual = [{maps:get(<<"phx_ref">>, Object), maps:remove(<<"phx_ref">>, Object)}
        || {presence_entry, <<"measured">>, _, Encoded} <- Entries,
           Object <- [json:decode(?J:to_string(Encoded))], is_map(Object)],
    case is_map(Expected) of
        true -> true = lists:sort(Actual) =:= lists:sort([{Ref, Expected} || Ref <- Refs]);
        false -> ok
    end.

identical_sync(Unrelated) ->
    Source = start(<<"source">>, true),
    try
        seed(Source, Unrelated),
        _ = track(Source, ?HOT, <<"sentinel">>, <<"sentinel">>, ?J:null()),
        SourceModel = verify(Source, #{}),
        Receiver = start(<<"receiver">>, true),
        try
            round(Source, Receiver),
            SourceModel = verify(Receiver, #{}),
            SourceModel = verify(Source, SourceModel),
            Before = [?F:crdt(A) || A <- [Source, Receiver]],
            measure(io_lib:format("identical_sync entries=~p pair_round", [Unrelated + 1]),
                [Source, Receiver], ?REPS, fun() ->
                    lists:foreach(fun(_) -> round(Source, Receiver) end,
                        lists:seq(1, ?REPS))
                end),
            Before = [?F:crdt(A) || A <- [Source, Receiver]],
            lists:foreach(fun(A) ->
                [] = diffs(maps:get(tag, A)),
                SourceModel = check(A, SourceModel)
            end, [Source, Receiver])
        after stop(Receiver)
        end
    after stop(Source)
    end.

round(Source, Receiver) ->
    nil = ?F:request_round(Source),
    nil = ?F:request_round(Receiver),
    await_settled([Source, Receiver], erlang:monotonic_time(millisecond) + 5000).

await_settled(Actors, Deadline) ->
    Settled = lists:all(fun(#{pid := Pid}) ->
        {some, Sync} = element(6, sys:get_state(Pid, 5000)),
        map_size(element(3, Sync)) =:= 0
    end, Actors),
    case Settled of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> receive after 1 -> await_settled(Actors, Deadline) end;
                false -> error(sync_timeout)
            end
    end.

measure(Label, Actors, Repetitions, Run) ->
    Pids = [self() | [Pid || #{pid := Pid} <- Actors]],
    lists:foreach(fun erlang:garbage_collect/1, Pids),
    lists:foreach(fun(MFA) ->
        1 = erlang:trace_pattern(MFA, true, [local, call_count])
    end, traced()),
    try
        Before = reductions(Pids),
        Start = erlang:monotonic_time(),
        Result = Run(),
        Elapsed = erlang:convert_time_unit(erlang:monotonic_time() - Start,
            native, nanosecond),
        Used = reductions(Pids) - Before,
        Calls = [begin
            {call_count, N} = erlang:trace_info(MFA, call_count), N
        end || MFA <- traced()],
        io:format("~s reps=~p us/op=~.2f reductions/op=~.2f calls=~w~n",
            [Label, Repetitions, Elapsed / (1000 * Repetitions),
             Used / Repetitions, Calls]),
        Result
    after
        lists:foreach(fun(MFA) ->
            erlang:trace_pattern(MFA, false, [local, call_count])
        end, traced())
    end.

traced() -> [{?L, online_list, 1}, {?L, get_by_topic, 2}].

reductions(Pids) ->
    lists:sum([begin {reductions, N} = process_info(Pid, reductions), N end || Pid <- Pids]).

%% Only consume this fixture's exact callback tag. Synchronous mutation replies
%% and settled sync barriers fence the actor's earlier sends to this process.
diffs(Tag) ->
    receive {Tag, Diff} -> [Diff | diffs(Tag)]
    after 0 -> []
    end.

verify(Actor = #{tag := Tag}, Model) ->
    check(Actor, lists:foldl(fun replay/2, Model, diffs(Tag))).

replay(Diff, Model) ->
    lists:foldl(fun(Topic, Acc) ->
        Old = maps:get(Topic, Acc, []),
        Leaves = [entry(E) || E <- ?P:diff_leaves(Diff, Topic)],
        Joins = [entry(E) || E <- ?P:diff_joins(Diff, Topic)],
        Remaining = lists:foldl(fun(Leave, Entries) ->
            true = lists:member(Leave, Entries),
            lists:delete(Leave, Entries)
        end, Old, Leaves),
        New = Joins ++ Remaining,
        true = length(lists:usort(New)) =:= length(New),
        Acc#{Topic => lists:sort(New)}
    end, Model, ?P:diff_topics(Diff)).

check(Actor = #{handle := Handle}, Model) ->
    Crdt = ?F:crdt(Actor),
    maps:foreach(fun(Topic, Expected) ->
        {ok, Entries} = ?P:list(Handle, Topic),
        Expected = lists:sort([entry(E) || E <- Entries]),
        {ok, Count} = ?P:count(Handle, Topic),
        Count = length(Expected),
        Expected = lists:sort([entry(E) || E <- ?L:get_by_topic(Crdt, Topic)])
    end, Model),
    ExpectedTotal = lists:sum([length(Entries) || Entries <- maps:values(Model)]),
    ExpectedTotal = length(?L:online_list(Crdt)),
    Model.

entry({presence_entry, Session, Key, Meta}) -> entry({Session, Key, Meta});
entry({Session, Key, Meta}) -> {Session, Key, json:decode(?J:to_string(Meta))}.
