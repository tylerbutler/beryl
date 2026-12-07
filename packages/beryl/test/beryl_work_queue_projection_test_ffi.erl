-module(beryl_work_queue_projection_test_ffi).
-export([run/0, measure/1, parse_transform/2, before_cas/0,
         observed_lookup/2, observed_select/2]).

-define(Q, beryl_work_queue_ffi).
-define(RACE, beryl_queue_age_fixture).
-define(BASE, beryl_queue_baseline_measure).
-define(BASE_COPY, beryl_queue_baseline_copies).
-define(PATCH_COPY, beryl_queue_patched_copies).

%% The Gleam entry point returns Nil, not Erlang's ok. Every fixture runs in a
%% private process so its tables and mailbox disappear even on assertion failure.
run() ->
    isolated(fun() ->
        scalar_contract(),
        lease_lifecycle(),
        cleanup_age(),
        selective_lifecycle(),
        skipped_timeout_cancels(),
        timeout_cancels(),
        producer_failures(),
        concurrent_snapshots(),
        independent_rejections(),
        rejection_telemetry(),
        projection_payload_independence(),
        delayed_publication()
    end),
    nil.

new(Items) -> ?Q:new(Items, 1048576, worker_queue, false, fun() -> nil end).

projection_payload_independence() ->
    load("src/beryl_work_queue_ffi.erl", ?PATCH_COPY, copies),
    try
        Small = filled(?PATCH_COPY, 4, payload(small)),
        Large = filled(?PATCH_COPY, 4, payload(large)),
        lists:foreach(fun(Function) ->
            SmallWords = copied(?PATCH_COPY, Function, Small),
            LargeWords = copied(?PATCH_COPY, Function, Large),
            %% Check actual ETS return structure, not hard-coded word counts.
            %% A whole-state lookup grows with payload shape and fails here.
            true = SmallWords > 0,
            SmallWords = LargeWords
        end, [is_open, close_reason, snapshot])
    after
        unload(?PATCH_COPY)
    end.

scalar_contract() ->
    Queue = new(8),
    true = ?Q:is_open(Queue),
    none = ?Q:close_reason(Queue),
    check(Queue),
    nil = ?Q:close(Queue),
    false = ?Q:is_open(Queue),
    false = ?Q:close_with_error(Queue, closed),
    none = ?Q:close_reason(Queue),
    Error = {overloaded, socket_queue},
    true = ?Q:close_with_error(Queue, Error),
    false = ?Q:close_with_error(Queue, unavailable),
    {some, Error} = ?Q:close_reason(Queue),
    check(Queue),
    true = ets:delete(element(1, Queue)),
    false = ?Q:is_open(Queue),
    none = ?Q:close_reason(Queue),
    {error, unavailable} = ?Q:snapshot(Queue).

lease_lifecycle() ->
    Queue = new(8),
    {ok, First} = ?Q:publish(Queue, #{payload => lists:seq(1, 128)}, 11),
    check(Queue),
    FirstAt = oldest(Queue),
    tick(FirstAt),
    {ok, Retained} = ?Q:retain(Queue, nil),
    {ok, nil} = ?Q:resize(Queue, Retained, {nil, nil}),
    {ok, {First, _}} = ?Q:take(Queue),
    FirstAt = oldest(Queue),
    {ok, {occupancy, worker_queue, 2, 35, 8, 1048576, 2, 35, 0, 0, _}} =
        ?Q:snapshot(Queue),
    check(Queue),
    {ok, Retained} = ?Q:publish_reserved(Queue, Retained, <<"reserved">>),
    check(Queue),
    nil = ?Q:release(Queue, First),
    check(Queue),
    nil = ?Q:release(Queue, Retained),
    nil = ?Q:release(Queue, Retained),
    check(Queue),
    none = oldest(Queue),
    nil = ?Q:close(Queue),
    {ok, Output} = ?Q:retain_output(Queue, <<"output">>),
    check(Queue),
    nil = ?Q:release(Queue, Output),
    check(Queue),
    %% Rejections and registry-only transitions must leave timestamps unchanged.
    {error, closed} = ?Q:publish(Queue, ignored, 0),
    nil = ?Q:register_target(Queue, <<"target">>, new(1)),
    nil = ?Q:close_target(Queue, <<"target">>),
    check(Queue),
    {error, empty} = ?Q:take(Queue),
    nil = ?Q:remove_target(Queue, <<"target">>),
    check(Queue).

cleanup_age() ->
    Queue = new(4),
    RequestMessage = <<"request">>,
    CleanupMessage = <<"cleanup">>,
    %% Literal binary backing allocation differs between supported OTP versions.
    CleanupBytes = binary:referenced_byte_size(CleanupMessage),
    TotalBytes = CleanupBytes + binary:referenced_byte_size(RequestMessage),
    {ok, Id} = ?Q:publish_with_cleanup(Queue, key, RequestMessage, CleanupMessage),
    check(Queue),
    {ok, {Id, <<"request">>}} = ?Q:take(Queue),
    nil = ?Q:release(Queue, Id),
    check(Queue),
    none = oldest(Queue),
    {ok, {occupancy, worker_queue, 1, CleanupBytes, 4, 1048576,
          2, TotalBytes, 0, 0, 0}} =
        ?Q:snapshot(Queue),
    Before = erlang:monotonic_time(millisecond),
    tick(Before),
    {ok, nil} = ?Q:activate_cleanup(Queue, key),
    true = oldest(Queue) > Before,
    check(Queue),
    {ok, {Cleanup, <<"cleanup">>}} = ?Q:take(Queue),
    check(Queue),
    nil = ?Q:release(Queue, Cleanup),
    check(Queue).

%% Timestamp metadata follows leases, not either segment of the selective FIFO.
selective_lifecycle() ->
    Queue = new(16),
    {ok, First} = ?Q:publish(Queue, first, 1),
    {ok, Second} = ?Q:publish(Queue, second, 2),
    {ok, Third} = ?Q:publish(Queue, third, 3),
    {ok, {Second, second}} =
        ?Q:take_matching_for(Queue, stable, fun(M) -> M =:= second end),
    check(Queue),
    nil = ?Q:release(Queue, Second),
    check(Queue),
    %% Append reserved work and activate a cleanup behind a cached prefix.
    {ok, Held} = ?Q:retain(Queue, nil),
    {ok, Held} = ?Q:publish_reserved(Queue, Held, reserved),
    {ok, Request} = ?Q:publish_with_cleanup(Queue, key, request, cleanup),
    Eligible = fun(M) -> M =:= request orelse M =:= cleanup end,
    {ok, {Request, request}} =
        ?Q:take_matching_for(Queue, request, Eligible),
    nil = ?Q:release(Queue, Request),
    check(Queue),
    {ok, nil} = ?Q:activate_cleanup(Queue, key),
    check(Queue),
    {ok, {Cleanup, cleanup}} =
        ?Q:take_matching_for(Queue, request, Eligible),
    nil = ?Q:release(Queue, Cleanup),
    check(Queue),
    %% A pending release normalizes both segments and removes its timestamp.
    nil = ?Q:release(Queue, First),
    check(Queue),
    {ok, {Held, reserved}} =
        ?Q:take_matching(Queue, fun(M) -> M =:= reserved end),
    check(Queue),
    nil = ?Q:release(Queue, Held),
    {ok, {Third, third}} = ?Q:take(Queue),
    nil = ?Q:release(Queue, Third),
    check(Queue),
    none = oldest(Queue),
    %% Releasing dormant cleanup removes its reverse index without adding age.
    {ok, Again} = ?Q:publish_with_cleanup(Queue, key, again, cleanup),
    {ok, {Again, again}} = ?Q:take(Queue),
    nil = ?Q:release(Queue, Again),
    [{state, #{cleanups := #{key := Dormant}}}] = ets:lookup(element(1, Queue), state),
    nil = ?Q:release(Queue, Dormant),
    [{state, #{cleanup_keys := Keys, cleanups := Cleanups}}] =
        ets:lookup(element(1, Queue), state),
    0 = map_size(Keys),
    0 = map_size(Cleanups),
    check(Queue).

skipped_timeout_cancels() ->
    %% Wake runs synchronously after publication. As owner, move the request
    %% into the skipped segment before bounded_call reaches its zero timeout.
    Queue = ?Q:new(4, 1048576, worker_queue, false, fun() ->
        {error, nil} = ?Q:take_matching_for(get(timeout_queue), stable, fun(_) -> false end),
        nil
    end),
    put(timeout_queue, Queue),
    try
        {error, request_timed_out} =
            ?Q:call(Queue, 0, fun(Reply) -> {request, Reply} end),
        check(Queue),
        none = oldest(Queue),
        {error, empty} = ?Q:take(Queue)
    after erase(timeout_queue) end.

timeout_cancels() ->
    Queue = new(2),
    {error, request_timed_out} = ?Q:call(Queue, 0, fun(Reply) -> {request, Reply} end),
    {ok, {occupancy, worker_queue, 0, 0, 2, 1048576, 1, _, 0, 1, 0}} =
        ?Q:snapshot(Queue),
    check(Queue),
    {error, empty} = ?Q:take(Queue).

producer_failures() ->
    Parent = self(),
    Tag = make_ref(),
    Queue = ?Q:new(4, 1048576, worker_queue, false, fun() ->
        Parent ! {Tag, durable},
        receive {Tag, never} -> nil end
    end),
    {Publisher, PublishedMonitor} = spawn_monitor(fun() ->
        ?Q:publish(Queue, <<"durable">>, 7)
    end),
    try
        receive {Tag, durable} -> ok after 5000 -> error(publication_timeout) end,
        check(Queue),
        stop(Publisher, PublishedMonitor),
        nil = ?Q:recover(Queue),
        {ok, {Id, <<"durable">>}} = ?Q:take(Queue),
        check(Queue),
        nil = ?Q:release(Queue, Id),
        check(Queue)
    after stop(Publisher, PublishedMonitor) end,
    {Producer, Monitor} = spawn_monitor(fun() ->
        {ok, Held} = ?Q:retain(Queue, nil),
        {ok, nil} = ?Q:attach_cleanup(Queue, Held, fun() -> Parent ! {Tag, cleaned}, nil end),
        Parent ! {Tag, retained},
        receive {Tag, never} -> ok end
    end),
    try
        receive {Tag, retained} -> ok after 5000 -> error(retain_timeout) end,
        check(Queue),
        stop(Producer, Monitor),
        nil = ?Q:recover(Queue),
        nil = ?Q:recover(Queue),
        receive {Tag, cleaned} -> ok after 0 -> error(missing_cleanup) end,
        receive {Tag, cleaned} -> error(duplicate_cleanup) after 0 -> ok end,
        check(Queue),
        none = oldest(Queue)
    after stop(Producer, Monitor) end,
    %% The owner, rather than a registered name, owns the table's lifetime.
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        Parent ! {Tag, owned, new(1)},
        receive {Tag, never} -> ok end
    end),
    try
        Owned = receive {Tag, owned, Value} -> Value after 5000 -> error(owner_timeout) end,
        stop(Owner, OwnerMonitor),
        false = ?Q:is_open(Owned),
        none = ?Q:close_reason(Owned),
        {error, unavailable} = ?Q:snapshot(Owned)
    after stop(Owner, OwnerMonitor) end.

concurrent_snapshots() ->
    Queue = new(8),
    Parent = self(),
    Tag = make_ref(),
    Producers = [spawn_monitor(fun() ->
        lists:foreach(fun(_) ->
            {ok, Id} = ?Q:publish(Queue, {structured, [1, 2, 3]}, 3),
            nil = ?Q:release(Queue, Id)
        end, lists:seq(1, 50)),
        Parent ! {Tag, done, self()}
    end) || _ <- lists:seq(1, 4)],
    try
        lists:foreach(fun(_) ->
            {ok, {occupancy, worker_queue, Items, Bytes, 8, 1048576,
                  High, HighBytes, 0, _, Age}} = ?Q:snapshot(Queue),
            Bytes = Items * 3,
            HighBytes = High * 3,
            true = High >= Items,
            true = Age >= 0,
            case Items of 0 -> 0 = Age; _ -> ok end
        end, lists:seq(1, 500)),
        lists:foreach(fun({Pid, Monitor}) ->
            receive
                {Tag, done, Pid} ->
                    receive {'DOWN', Monitor, process, Pid, normal} -> ok
                    after 5000 -> error(producer_exit_timeout) end;
                {'DOWN', Monitor, process, Pid, Why} -> error({producer_failed, Why})
            after 5000 -> error(concurrent_timeout)
            end
        end, Producers),
        check(Queue),
        none = oldest(Queue)
    after lists:foreach(fun({Pid, Monitor}) -> stop(Pid, Monitor) end, Producers) end.

independent_rejections() ->
    Queue = new(1),
    {ok, Id} = ?Q:publish(Queue, payload(large), 1),
    [{state, Before}] = ets:lookup(element(1, Queue), state),
    false = maps:is_key(rejected, Before),
    Producers = [spawn_monitor(fun() ->
        lists:foreach(fun(_) ->
            {error, {overloaded, worker_queue}} = ?Q:publish(Queue, ignored, 1)
        end, lists:seq(1, 50))
    end) || _ <- lists:seq(1, 4)],
    try
        lists:foreach(fun({Pid, Monitor}) ->
            receive {'DOWN', Monitor, process, Pid, normal} -> ok
            after 5000 -> error(rejection_timeout) end
        end, Producers),
        [{state, Before}] = ets:lookup(element(1, Queue), state),
        {ok, {occupancy, worker_queue, 1, 1, 1, 1048576, 1, 1, 200, 0, _}} =
            ?Q:snapshot(Queue),
        check(Queue),
        nil = ?Q:release(Queue, Id),
        check(Queue)
    after lists:foreach(fun({Pid, Monitor}) -> stop(Pid, Monitor) end, Producers) end.

rejection_telemetry() ->
    Parent = self(),
    Tag = make_ref(),
    Queue = ?Q:new(1, 32, worker_queue, true, fun() -> nil end),
    ok = telemetry:attach(Tag, [beryl, queue, occupancy],
        fun(_, Measurements, Metadata, _) ->
            case self() =:= Parent of
                true ->
                    Parent ! {Tag, maps:get(rejected, Measurements),
                              maps:get(outcome, Metadata)};
                false -> ok
            end
        end, nil),
    try
        {ok, Id} = ?Q:publish(Queue, payload(large), 1),
        rejection_event(Tag, 0, changed),
        [{state, Before}] = ets:lookup(element(1, Queue), state),
        {error, {item_too_large, worker_queue}} = ?Q:publish(Queue, ignored, 33),
        rejection_event(Tag, 1, rejected),
        {error, {overloaded, worker_queue}} = ?Q:retain(Queue, nil),
        rejection_event(Tag, 2, rejected),
        [{state, Before}] = ets:lookup(element(1, Queue), state),
        check(Queue),
        nil = ?Q:close(Queue),
        rejection_event(Tag, 2, changed),
        {error, closed} = ?Q:publish(Queue, ignored, 33),
        rejection_event(Tag, 3, rejected),
        nil = ?Q:release(Queue, Id),
        rejection_event(Tag, 3, changed),
        check(Queue)
    after
        ok = telemetry:detach(Tag)
    end.

rejection_event(Tag, Count, Outcome) ->
    receive {Tag, Count, Outcome} -> ok
    after 0 -> error({missing_rejection_telemetry, Count, Outcome}) end.

%% Pause a real publication after its candidate (including timestamp metadata) is
%% computed. A later timestamp commits first, forcing the old producer to retry.
delayed_publication() ->
    load("src/beryl_work_queue_ffi.erl", ?RACE, race),
    try
        Queue = ?RACE:new(4, 1048576, worker_queue, false, fun() -> nil end),
        Parent = self(),
        Tag = make_ref(),
        {Producer, Monitor} = spawn_monitor(fun() ->
            put(queue_age_barrier, {Parent, Tag}),
            Parent ! {Tag, result, ?RACE:publish(Queue, older, 1)}
        end),
        try
            receive {Tag, before_cas} -> ok after 5000 -> error(barrier_timeout) end,
            tick(erlang:monotonic_time(millisecond)),
            {ok, Newer} = ?RACE:publish(Queue, newer, 1),
            NewerAt = oldest(Queue),
            Producer ! {Tag, continue},
            Older = receive {Tag, result, {ok, Value}} -> Value
                    after 5000 -> error(delayed_publish_timeout) end,
            true = oldest(Queue) < NewerAt,
            check(Queue),
            %% FIFO order is publication order; oldest age is timestamp order.
            {ok, {Newer, newer}} = ?RACE:take(Queue),
            nil = ?RACE:release(Queue, Newer),
            {ok, {Older, older}} = ?RACE:take(Queue),
            check(Queue),
            nil = ?RACE:release(Queue, Older),
            check(Queue)
        after stop(Producer, Monitor) end
    after unload(?RACE) end.

%% Compare the actual projected occupancy against the previous fold semantics.
%% Reading the payload-bearing state is deliberate here, in the test oracle only.
check(Queue) ->
    [{state, State}] = ets:lookup(element(1, Queue), state),
    ExpectedTimes = maps:fold(fun
        (_, {cleanup, _, _, _}, Times) -> Times;
        (Id, Entry, Times) -> Times#{Id => element(3, Entry)}
    end, #{}, maps:get(leases, State)),
    ExpectedTimes = maps:get(lease_times, State),
    ExpectedAt = oldest(Queue),
    Before = erlang:monotonic_time(millisecond),
    {ok, {occupancy, worker_queue, Items, Bytes, _, _, High, HighBytes,
          Rejected, Cancelled, Age}} = ?Q:snapshot(Queue),
    After = erlang:monotonic_time(millisecond),
    [{rejected, Rejected}] = ets:lookup(element(1, Queue), rejected),
    false = maps:is_key(rejected, State),
    [Items, Bytes, High, HighBytes, Cancelled] =
        [maps:get(Key, State) || Key <-
            [items, bytes, high_items, high_bytes, cancelled]],
    case ExpectedAt of
        none -> 0 = Age;
        _ ->
            true = Age >= max(0, Before - ExpectedAt),
            true = Age =< max(0, After - ExpectedAt)
    end,
    ok.

oldest(Queue) ->
    [{state, #{lease_times := Times}}] = ets:lookup(element(1, Queue), state),
    maps:fold(fun
        (_, At, none) -> At;
        (_, At, Before) -> min(At, Before)
    end, none, Times).

tick(At) ->
    case erlang:monotonic_time(millisecond) > At of
        true -> ok;
        false -> receive after 1 -> tick(At) end
    end.

isolated(Action) ->
    {Pid, Monitor} = spawn_monitor(Action),
    receive
        {'DOWN', Monitor, process, Pid, normal} -> ok;
        {'DOWN', Monitor, process, Pid, Why} -> error({queue_projection_failed, Why})
    after 120000 ->
        stop(Pid, Monitor),
        error(queue_projection_timeout)
    end.

stop(Pid, Monitor) ->
    Cleanup = erlang:monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Cleanup, process, Pid, _} -> ok
    after 5000 -> error(cleanup_timeout)
    end,
    erlang:demonitor(Monitor, [flush]),
    ok.

%% Only test fixtures are renamed/instrumented. Released code has no test hook.
parse_transform(Forms, Options) ->
    {queue_fixture, Name, Mode} = lists:keyfind(queue_fixture, 1, Options),
    [case Form of
        {attribute, Line, module, _} -> {attribute, Line, module, Name};
        {function, Line, replace, 2, [{clause, At, Args, Guards, Body}]}
                when Mode =:= race ->
            Hook = {call, At, {remote, At,
                {atom, At, ?MODULE}, {atom, At, before_cas}}, []},
            {function, Line, replace, 2, [{clause, At, Args, Guards, [Hook | Body]}]};
        _ when Mode =:= copies -> observe_calls(Form);
        _ -> Form
    end || Form <- Forms].

observe_calls({remote, Line, {atom, At, ets}, {atom, FnAt, lookup}}) ->
    {remote, Line, {atom, At, ?MODULE}, {atom, FnAt, observed_lookup}};
observe_calls({remote, Line, {atom, At, ets}, {atom, FnAt, select}}) ->
    {remote, Line, {atom, At, ?MODULE}, {atom, FnAt, observed_select}};
observe_calls(Term) when is_tuple(Term) ->
    list_to_tuple([observe_calls(Item) || Item <- tuple_to_list(Term)]);
observe_calls(Term) when is_list(Term) -> [observe_calls(Item) || Item <- Term];
observe_calls(Term) -> Term.

before_cas() ->
    case erase(queue_age_barrier) of
        undefined -> ok;
        {Parent, Tag} ->
            Parent ! {Tag, before_cas},
            receive {Tag, continue} -> ok after 5000 -> error(resume_timeout) end
    end.

observed_lookup(Table, Key) -> observed(ets:lookup(Table, Key)).
observed_select(Table, Match) -> observed(ets:select(Table, Match)).

observed(Value) ->
    case get(queue_copied_words) of
        undefined -> ok;
        Words -> put(queue_copied_words, Words + erts_debug:flat_size(Value))
    end,
    Value.

load(Source, Module, Mode) ->
    {ok, Module, Binary} = compile:file(Source,
        [binary, warnings_as_errors, {parse_transform, ?MODULE},
         {queue_fixture, Module, Mode}]),
    {module, Module} = code:load_binary(Module, "queue-projection-fixture", Binary),
    ok.

unload(Module) ->
    true = code:delete(Module),
    _ = code:purge(Module),
    ok.

%% Native-only opt-in measurement, not a timing assertion in the test suite.
%% BaselineSource must be a captured, unmodified pre-change queue implementation.
%% Reductions and elapsed time exclude instrumentation and queue construction.
measure(BaselineSource) ->
    load(BaselineSource, ?BASE, plain),
    load(BaselineSource, ?BASE_COPY, copies),
    load("src/beryl_work_queue_ffi.erl", ?PATCH_COPY, copies),
    try
        io:format("OTP ~s; structural words exclude ref-counted binary bodies.~n",
                  [erlang:system_info(otp_release)]),
        lists:foreach(fun({Shape, Count}) ->
            isolated(fun() -> measure_case(Shape, Count) end)
        end, [{Shape, Count} || Shape <- [small, large, binary],
                                Count <- [1, 32, 128]]),
        nil
    after
        lists:foreach(fun unload/1, [?BASE, ?BASE_COPY, ?PATCH_COPY])
    end.

payload(small) -> [{1, #{value => [1, 2, 3], label => <<"x">>}}];
payload(large) ->
    [{I, #{value => [I, I + 1, I + 2], label => <<"x">>}} || I <- lists:seq(1, 128)];
payload(binary) -> binary:copy(<<42>>, 65536).

filled(Module, Count, Payload) ->
    Queue = Module:new(Count + 1, 1048576, worker_queue, false, fun() -> nil end),
    lists:foreach(fun(_) -> {ok, _} = Module:publish(Queue, Payload, 1) end,
                  lists:seq(1, Count)),
    Queue.

measure_case(Shape, Count) ->
    Payload = payload(Shape),
    Base = filled(?BASE, Count, Payload),
    Patched = filled(?Q, Count, Payload),
    BaseCopy = filled(?BASE_COPY, Count, Payload),
    PatchCopy = filled(?PATCH_COPY, Count, Payload),
    io:format("shape=~p n=~p payload_words=~p~n", [Shape, Count, erts_debug:flat_size(Payload)]),
    io:format("  ledger_words base/patched=~p/~p~n",
        [erts_debug:flat_size(ets:lookup(element(1, Base), state)),
         erts_debug:flat_size(ets:lookup(element(1, Patched), state))]),
    lists:foreach(fun(Function) ->
        OldWords = copied(?BASE_COPY, Function, BaseCopy),
        NewWords = copied(?PATCH_COPY, Function, PatchCopy),
        io:format("  ~p copied_words=~p/~p base/patched(red,us)=~0p/~0p~n",
            [Function, OldWords, NewWords,
             sample(fun() -> ?BASE:Function(Base) end, 100),
             sample(fun() -> ?Q:Function(Patched) end, 100)])
    end, [is_open, close_reason, snapshot]),
    lists:foreach(fun(Operation) ->
        io:format("  ~p base/patched(red,us)=~0p/~0p~n",
            [Operation, mutation_sample(?BASE, Base, Payload, Operation),
                        mutation_sample(?Q, Patched, Payload, Operation)])
    end, [publication, take, release_oldest, release_nonoldest,
          recovery_unchanged, recovery_dead]),
    lists:foreach(fun({Label, Action}) ->
        io:format("  ~p base/patched(red,us)=~0p/~0p~n",
            [Label, sample(fun() -> Action(?BASE, Base) end, 20),
                    sample(fun() -> Action(?Q, Patched) end, 20)])
    end, [
        {publish_release, fun(Module, Queue) ->
            {ok, Id} = Module:publish(Queue, Payload, 1),
            nil = Module:release(Queue, Id)
        end},
        {rejected_cas, fun(Module, Queue) ->
            {error, {item_too_large, worker_queue}} = Module:publish(Queue, ignored, 1048577)
        end},
        {close_cas, fun(Module, Queue) -> nil = Module:close(Queue) end}
    ]).

mutation_sample(Module, Queue, Payload, publication) ->
    prepared_sample(fun() -> nil end,
        fun(_) -> Module:publish(Queue, Payload, 1) end,
        fun({ok, Id}) -> nil = Module:release(Queue, Id) end);
mutation_sample(Module, Queue, Payload, take) ->
    prepared_sample(fun() -> nil end,
        fun(_) -> Module:take(Queue) end,
        fun({ok, {Id, _}}) ->
            nil = Module:release(Queue, Id),
            {ok, _} = Module:publish(Queue, Payload, 1)
        end);
mutation_sample(Module, Queue, Payload, release_oldest) ->
    prepared_sample(fun() -> oldest_id(Queue) end,
        fun(Id) -> Module:release(Queue, Id) end,
        fun(nil) -> {ok, _} = Module:publish(Queue, Payload, 1) end);
mutation_sample(Module, Queue, Payload, release_nonoldest) ->
    prepared_sample(fun() ->
        %% Ensure this extra entry cannot tie for the minimum timestamp.
        tick(erlang:monotonic_time(millisecond)),
        {ok, Id} = Module:publish(Queue, Payload, 1),
        Id
    end, fun(Id) -> Module:release(Queue, Id) end, fun(nil) -> ok end);
mutation_sample(Module, Queue, _, recovery_unchanged) ->
    prepared_sample(fun() -> nil end,
        fun(_) -> Module:recover(Queue) end, fun(nil) -> ok end);
mutation_sample(Module, Queue, _, recovery_dead) ->
    prepared_sample(fun() ->
        {Pid, Monitor} = spawn_monitor(fun() -> {ok, _} = Module:retain(Queue, nil) end),
        receive {'DOWN', Monitor, process, Pid, normal} -> nil
        after 5000 -> stop(Pid, Monitor), error(measure_producer_timeout)
        end
    end, fun(_) -> Module:recover(Queue) end, fun(nil) -> ok end).

oldest_id(Queue) ->
    [{state, #{leases := Leases}}] = ets:lookup(element(1, Queue), state),
    {Id, _} = maps:fold(fun
        (Key, Entry, none) -> {Key, element(3, Entry)};
        (Key, Entry, {_, At}) when element(3, Entry) < At -> {Key, element(3, Entry)};
        (_, _, Acc) -> Acc
    end, none, Leases),
    Id.

prepared_sample(Prepare, Action, Finish) ->
    %% Time only the named FFI operation. Replenishment, oldest-ID discovery,
    %% dead-producer setup and GC are outside the measured interval.
    Samples = [begin
        Results = [begin
            Arg = Prepare(),
            erlang:garbage_collect(),
            {reductions, Before} = process_info(self(), reductions),
            Start = erlang:monotonic_time(),
            Value = Action(Arg),
            Elapsed = erlang:convert_time_unit(
                erlang:monotonic_time() - Start, native, nanosecond),
            {reductions, After} = process_info(self(), reductions),
            Finish(Value),
            {After - Before, Elapsed}
        end || _ <- lists:seq(1, 20)],
        {lists:sum([R || {R, _} <- Results]) / 20,
         lists:sum([T || {_, T} <- Results]) / 20000}
    end || _ <- lists:seq(1, 3)],
    {lists:nth(2, lists:sort([R || {R, _} <- Samples])),
     lists:nth(2, lists:sort([T || {_, T} <- Samples]))}.

copied(Module, Function, Queue) ->
    put(queue_copied_words, 0),
    _ = Module:Function(Queue),
    erase(queue_copied_words).

sample(Action, Count) ->
    %% Three independent GC-started samples; report medians, not best cases.
    Samples = [begin
        erlang:garbage_collect(),
        {reductions, Before} = process_info(self(), reductions),
        Start = erlang:monotonic_time(),
        repeat(Action, Count),
        Elapsed = erlang:convert_time_unit(erlang:monotonic_time() - Start, native, nanosecond),
        {reductions, After} = process_info(self(), reductions),
        {(After - Before) / Count, Elapsed / Count / 1000}
    end || _ <- lists:seq(1, 3)],
    {lists:nth(2, lists:sort([R || {R, _} <- Samples])),
     lists:nth(2, lists:sort([T || {_, T} <- Samples]))}.

repeat(_, 0) -> ok;
repeat(Action, Count) ->
    _ = Action(),
    repeat(Action, Count - 1).
