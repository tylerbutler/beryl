-module(beryl_work_queue_race_test_ffi).
-export([registry_races/0, recovery_races/0, operation_evidence/0,
         selective_traversal_evidence/0, parse_transform/2,
         before_cas/0, after_commit/0, queue_filter/2, map_filter/2, map_fold/3,
         queue_join/2, queue_out/1, queue_to_list/1]).

-define(QUEUE, beryl_work_queue_race_fixture).

%% Compile the actual queue source into an isolated test module, in memory.
%% Add barriers and operation counters to an isolated copy of the real source.
%% This leaves the released module and its hot path free of test hooks.
parse_transform(Forms, _) ->
    [instrument(case Form of
        {attribute, Line, module, beryl_work_queue_ffi} ->
            {attribute, Line, module, ?QUEUE};
        {function, Line, replace, 2, [{clause, At, Args, Guards, Body}]} ->
            Hook = {call, At, {remote, At,
                {atom, At, ?MODULE}, {atom, At, before_cas}}, []},
            {function, Line, replace, 2, [{clause, At, Args, Guards, [Hook | Body]}]};
        {function, Line, finish, 3, Clauses} ->
            {function, Line, finish, 3,
             [begin
                 Hook = {call, At, {remote, At,
                     {atom, At, ?MODULE}, {atom, At, after_commit}}, []},
                 {clause, At, Args, Guards, [Hook | Body]}
              end || {clause, At, Args, Guards, Body} <- Clauses]};
        _ -> Form
    end) || Form <- Forms].

instrument({call, At, {remote, RemoteAt, {atom, ModuleAt, queue},
                       {atom, FunctionAt, join}}, Args}) ->
    {call, At, {remote, RemoteAt, {atom, ModuleAt, ?MODULE},
               {atom, FunctionAt, queue_join}}, instrument(Args)};
instrument({call, At, {remote, RemoteAt, {atom, ModuleAt, queue},
                       {atom, FunctionAt, out}}, Args}) ->
    {call, At, {remote, RemoteAt, {atom, ModuleAt, ?MODULE},
               {atom, FunctionAt, queue_out}}, instrument(Args)};
instrument({call, At, {remote, RemoteAt, {atom, ModuleAt, queue},
                       {atom, FunctionAt, to_list}}, Args}) ->
    {call, At, {remote, RemoteAt, {atom, ModuleAt, ?MODULE},
               {atom, FunctionAt, queue_to_list}}, instrument(Args)};
instrument({call, At, {remote, RemoteAt, {atom, ModuleAt, queue},
                       {atom, FunctionAt, filter}}, Args}) ->
    {call, At, {remote, RemoteAt, {atom, ModuleAt, ?MODULE},
               {atom, FunctionAt, queue_filter}}, instrument(Args)};
instrument({call, At, {remote, RemoteAt, {atom, ModuleAt, maps},
                       {atom, FunctionAt, filter}}, Args}) ->
    {call, At, {remote, RemoteAt, {atom, ModuleAt, ?MODULE},
               {atom, FunctionAt, map_filter}}, instrument(Args)};
instrument({call, At, {remote, RemoteAt, {atom, ModuleAt, maps},
                       {atom, FunctionAt, fold}}, Args}) ->
    {call, At, {remote, RemoteAt, {atom, ModuleAt, ?MODULE},
               {atom, FunctionAt, map_fold}}, instrument(Args)};
instrument(Tuple) when is_tuple(Tuple) ->
    list_to_tuple([instrument(Item) || Item <- tuple_to_list(Tuple)]);
instrument(List) when is_list(List) -> [instrument(Item) || Item <- List];
instrument(Other) -> Other.

queue_filter(Predicate, Queue) ->
    bump(queue_bulk_count),
    bump(queue_filter_count),
    queue:filter(Predicate, Queue).

queue_join(Prefix, Tail) ->
    bump(queue_bulk_count),
    %% Count the actual prefix supplied to join, not eligibility callbacks.
    case get(queue_join_items) of
        undefined -> ok;
        Count -> put(queue_join_items, Count + queue:len(Prefix))
    end,
    queue:join(Prefix, Tail).

queue_out(Queue) ->
    bump(queue_out_count),
    queue:out(Queue).

queue_to_list(Queue) ->
    bump(queue_bulk_count),
    queue:to_list(Queue).

map_filter(Predicate, Map) ->
    bump(map_filter_count),
    maps:filter(Predicate, Map).

map_fold(Function, Accumulator, Map) ->
    bump(map_filter_count),
    maps:fold(Function, Accumulator, Map).

bump(Key) ->
    case get(Key) of undefined -> ok; Count -> put(Key, Count + 1), ok end.

before_cas() ->
    bump(queue_cas_count),
    case erase(queue_cas_action) of undefined -> ok; Action -> Action() end,
    case erase(queue_cas_barrier) of
        undefined -> ok;
        {Parent, Tag, skip_first} ->
            put(queue_cas_barrier, {Parent, Tag}),
            ok;
        {Parent, Tag} ->
            Parent ! {Tag, before_cas},
            receive {Tag, continue} -> ok
            after 5000 -> error(cas_barrier_timeout)
            end
    end.

after_commit() ->
    case erase(queue_commit_barrier) of
        undefined -> ok;
        {Parent, Tag} ->
            Parent ! {Tag, after_commit},
            receive {Tag, continue} -> ok
            after 5000 -> error(commit_barrier_timeout)
            end
    end.

registry_races() ->
    with_fixture(fun() ->
        admission_before_close(),
        close_before_admission(),
        lists:foreach(fun stale_close/1, [remove, replace, complete]),
        bounded_controls(),
        yielded_registry_changes(),
        odd_epoch_allows_data(),
        telemetry_only_at_even_epoch(),
        idle_take_has_no_telemetry(),
        recovery_checks()
    end).

%% Also runnable without Gleam or telemetry dependencies in an isolated VM.
recovery_races() ->
    with_fixture(fun recovery_checks/0).

recovery_checks() ->
    recovery_after_commit_death(),
    expired_prearm_is_fenced(),
    retained_recovery_is_active_only(),
    rejection_does_not_arm(),
    surplus_ticks_share_continuation(),
    concurrent_prearms_have_one_continuation(),
    nil.

concurrent_prearms_have_one_continuation() ->
    with_recovery_queue(fun(Queue, Tag) ->
        {First, FirstMonitor, FirstTag} =
            paused(fun() -> ?QUEUE:publish(Queue, first, 1) end),
        try
            {Second, SecondMonitor, SecondTag} =
                paused(fun() -> ?QUEUE:publish(Queue, second, 1) end),
            try
                %% Both saw an unarmed snapshot and scheduled before CAS.
                receive {Tag, timer, _} -> ok after 0 -> error(missing_prearm) end,
                receive {Tag, timer, _} -> ok after 0 -> error(missing_prearm) end,
                {ok, One} = resume(First, FirstMonitor, FirstTag, any),
                {ok, Two} = resume(Second, SecondMonitor, SecondTag, any),
                tick(Tag),
                nil = ?QUEUE:recover_active(Queue),
                [{recovery_timer, Timer}] = ets:lookup(element(1, Queue), recovery_timer),
                receive {Tag, timer, Timer} -> ok
                after 0 -> error(missing_continuation) end,
                tick(Tag),
                nil = ?QUEUE:recover_active(Queue),
                [{recovery_timer, Timer}] = ets:lookup(element(1, Queue), recovery_timer),
                receive {Tag, timer, _} -> error(prearm_started_second_chain)
                after 0 -> ok end,
                %% Keep the queue active through multiple periods. Every
                %% period creates exactly one continuation, never two chains.
                lists:foreach(fun(_) ->
                    tick(Tag),
                    nil = ?QUEUE:recover_active(Queue),
                    [{recovery_timer, Next}] = ets:lookup(element(1, Queue), recovery_timer),
                    receive {Tag, timer, Next} -> ok
                    after 0 -> error(missing_continuation) end,
                    receive {Tag, timer, _} -> error(recurring_duplicate_chain)
                    after 0 -> ok end
                end, lists:seq(1, 3)),
                {ok, {One, first}} = ?QUEUE:take(Queue),
                {ok, {Two, second}} = ?QUEUE:take(Queue),
                nil = ?QUEUE:release(Queue, One),
                nil = ?QUEUE:release(Queue, Two),
                {error, empty} = ?QUEUE:take(Queue),
                nil = ?QUEUE:recover_active(Queue),
                [] = ets:lookup(element(1, Queue), recovery_timer),
                assert_no_tick(Tag)
            after cleanup(Second, SecondMonitor, []) end
        after cleanup(First, FirstMonitor, []) end
    end).

selective_traversal_evidence() ->
    with_fixture(fun() ->
        Queue = ?QUEUE:new(1024, 4096, worker_queue, false, fun() -> nil end),
        try
            Prefix = [begin {ok, Id} = ?QUEUE:publish(Queue, {skip, N}, 1),
                            {Id, {skip, N}} end || N <- lists:seq(1, 200)],
            Matches = [begin {ok, Id} = ?QUEUE:publish(Queue, {match, N}, 1),
                             {Id, {match, N}} end || N <- lists:seq(1, 100)],
            {ok, Sentinel} = ?QUEUE:publish(Queue, sentinel, 1),
            put(queue_out_count, 0),
            put(queue_bulk_count, 0),
            put(queue_join_items, 0),
            lists:foreach(fun(Expected) ->
                {ok, Expected} = ?QUEUE:take_matching_for(Queue, stable,
                    fun({match, _}) -> true; (_) -> false end)
            end, Matches),
            Evidence = {erase(queue_out_count), erase(queue_bulk_count),
                        erase(queue_join_items)},
            %% Invalidate with an actual pending removal, then check full FIFO.
            [{Removed, _} | Rest] = Prefix,
            nil = ?QUEUE:release(Queue, Removed),
            lists:foreach(fun(Expected = {Id, _}) ->
                {ok, Expected} = ?QUEUE:take(Queue),
                nil = ?QUEUE:release(Queue, Id)
            end, Rest ++ [{Sentinel, sentinel}]),
            lists:foreach(fun({Id, _}) -> nil = ?QUEUE:release(Queue, Id) end, Matches),
            {error, empty} = ?QUEUE:take(Queue),
            Evidence
        after
            lists:foreach(fun erlang:erase/1,
                          [queue_out_count, queue_bulk_count, queue_join_items]),
            true = ets:delete(element(1, Queue))
        end
    end).

surplus_ticks_share_continuation() ->
    with_recovery_queue(fun(Queue, Tag) ->
        %% Local pending work needs no foreign prearm.
        {ok, _} = ?QUEUE:publish(Queue, held, 1),
        nil = ?QUEUE:recover_active(Queue),
        [{recovery_timer, First}] = ets:lookup(element(1, Queue), recovery_timer),
        receive {Tag, timer, First} -> ok after 0 -> error(missing_continuation) end,
        %% Force the recovery CAS to retry after scheduling, with a foreign
        %% admission winning its first CAS. The retry must reuse First.
        Parent = self(),
        put(queue_cas_action, fun() ->
            Ref = make_ref(),
            {Pid, Monitor} = spawn_monitor(fun() ->
                Parent ! {Ref, ?QUEUE:publish(Queue, conflict, 1)}
            end),
            receive {Ref, {ok, _}} -> ok after 5000 -> error(conflict_timeout) end,
            receive {'DOWN', Monitor, process, Pid, normal} -> ok
            after 5000 -> error(conflict_exit_timeout) end
        end),
        nil = ?QUEUE:recover_active(Queue),
        lists:foreach(fun(_) -> nil = ?QUEUE:recover_active(Queue) end, lists:seq(1, 20)),
        [{recovery_timer, First}] = ets:lookup(element(1, Queue), recovery_timer),
        receive {Tag, timer, _} -> error(duplicate_continuation) after 0 -> ok end,
        %% Leave First's expired tick queued while another surplus turn runs.
        wait_expired(First, erlang:monotonic_time(millisecond) + 5000),
        nil = ?QUEUE:recover_active(Queue),
        [{recovery_timer, Second}] = ets:lookup(element(1, Queue), recovery_timer),
        true = First =/= Second,
        receive {Tag, timer, Second} -> ok after 0 -> error(missing_replacement) end,
        tick(Tag),
        nil = ?QUEUE:recover_active(Queue),
        [{recovery_timer, Second}] = ets:lookup(element(1, Queue), recovery_timer),
        receive {Tag, timer, _} -> error(stale_tick_started_chain) after 0 -> ok end,
        {ok, {One, held}} = ?QUEUE:take(Queue),
        {ok, {Two, conflict}} = ?QUEUE:take(Queue),
        nil = ?QUEUE:release(Queue, One),
        nil = ?QUEUE:release(Queue, Two),
        {error, empty} = ?QUEUE:take(Queue),
        nil = ?QUEUE:recover_active(Queue),
        [] = ets:lookup(element(1, Queue), recovery_timer),
        false = erlang:read_timer(Second),
        assert_no_tick(Tag)
    end).

wait_expired(Timer, Deadline) ->
    case erlang:read_timer(Timer) of
        false -> ok;
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> receive after 1 -> wait_expired(Timer, Deadline) end;
                false -> error(timer_expiry_timeout)
            end
    end.

with_fixture(Action) ->
    {ok, ?QUEUE, Binary} = compile:file("src/beryl_work_queue_ffi.erl",
        [binary, warnings_as_errors, {parse_transform, ?MODULE}]),
    {module, ?QUEUE} = code:load_binary(?QUEUE, "queue-race-fixture", Binary),
    try
        Action()
    after
        true = code:delete(?QUEUE),
        _ = code:purge(?QUEUE)
    end.

%% Exact operation counts, not wall-clock performance claims. On each append,
%% one more ineligible message is inspected, never the already skipped prefix.
operation_evidence() ->
    with_fixture(fun() ->
        Queue = ?QUEUE:new(1024, 4096, worker_queue, false, fun() -> nil end),
        try
            {ok, Running} = ?QUEUE:publish(Queue, running, 1),
            {ok, {Running, running}} = ?QUEUE:take(Queue),
            {ok, Retained} = ?QUEUE:retain(Queue, nil),
            put(queue_predicate_count, 0),
            Eligible = fun(_) -> bump(queue_predicate_count), false end,
            lists:foreach(fun(N) ->
                {ok, _} = ?QUEUE:publish(Queue, N, 1),
                {error, nil} = ?QUEUE:take_matching_for(Queue, stable, Eligible)
            end, lists:seq(1, 1000)),
            Inspections = erase(queue_predicate_count),
            put(queue_filter_count, 0),
            put(map_filter_count, 0),
            nil = ?QUEUE:release(Queue, Running),
            nil = ?QUEUE:release(Queue, Retained),
            QueueFilters = erase(queue_filter_count),
            MapFilters = erase(map_filter_count),
            Before = ledger(Queue),
            put(queue_cas_count, 0),
            lists:foreach(fun(_) ->
                {error, {item_too_large, worker_queue}} =
                    ?QUEUE:publish(Queue, rejected, 4097)
            end, lists:seq(1, 100)),
            RejectionCAS = erase(queue_cas_count),
            Before = ledger(Queue),
            [{rejected, 100}] = ets:lookup(element(1, Queue), rejected),
            {ok, {occupancy, worker_queue, 1000, 1000, 1024, 4096,
                  _, _, 100, _, _}} = ?QUEUE:snapshot(Queue),
            Empty = new_queue(),
            try
                EmptyBefore = ledger(Empty),
                put(queue_cas_count, 0),
                lists:foreach(fun(_) ->
                    {error, empty} = ?QUEUE:take(Empty)
                end, lists:seq(1, 100)),
                EmptyCAS = erase(queue_cas_count),
                EmptyBefore = ledger(Empty),
                {RejectionCAS, EmptyCAS, QueueFilters, MapFilters, Inspections}
            after true = ets:delete(element(1, Empty)) end
        after
            lists:foreach(fun erlang:erase/1, [queue_cas_count, queue_filter_count,
                                        map_filter_count, queue_predicate_count]),
            true = ets:delete(element(1, Queue))
        end
    end).

ledger(Queue) ->
    [{state, State}] = ets:lookup(element(1, Queue), state),
    State.

with_recovery_queue(Action) ->
    Owner = self(),
    Tag = make_ref(),
    Queue = ?QUEUE:new_with_recovery(8, 1024, worker_queue, false,
        fun() -> Owner ! {Tag, wake}, nil end,
        fun() ->
            Timer = erlang:send_after(100, Owner, {Tag, tick}),
            Owner ! {Tag, timer, Timer},
            Timer
        end),
    try Action(Queue, Tag)
    after
        true = ets:delete(element(1, Queue)),
        flush_recovery(Tag)
    end.

flush_recovery(Tag) ->
    receive
        {Tag, timer, Timer} ->
            _ = erlang:cancel_timer(Timer),
            flush_recovery(Tag);
        {Tag, tick} -> flush_recovery(Tag);
        {Tag, wake} -> flush_recovery(Tag);
        {Tag, cleaned} -> flush_recovery(Tag)
    after 0 -> ok
    end.

tick(Tag) ->
    receive {Tag, tick} -> ok after 5000 -> error(recovery_tick_timeout) end.

assert_no_tick(Tag) ->
    receive {Tag, tick} -> error(unexpected_idle_tick) after 150 -> ok end.

%% The producer dies after the durable CAS, before finish can call Wake.
%% Its prearmed timer must recover the item without any wake message.
recovery_after_commit_death() ->
    with_recovery_queue(fun(Queue, TickTag) ->
        Parent = self(),
        Tag = make_ref(),
        {Publisher, Monitor} = spawn_monitor(fun() ->
            put(queue_commit_barrier, {Parent, Tag}),
            ?QUEUE:publish(Queue, published, 1)
        end),
        try
            receive {Tag, after_commit} -> ok
            after 5000 -> error(commit_barrier_timeout)
            end,
            exit(Publisher, kill),
            receive {'DOWN', Monitor, process, Publisher, killed} -> ok
            after 5000 -> error(publisher_exit_timeout)
            end,
            tick(TickTag),
            nil = ?QUEUE:recover_active(Queue),
            {ok, {Id, published}} = ?QUEUE:take(Queue),
            nil = ?QUEUE:release(Queue, Id),
            {error, empty} = ?QUEUE:take(Queue),
            receive {TickTag, wake} -> error(wake_ran_before_commit_barrier)
            after 0 -> ok end,
            %% One trailing timer was armed while recovery still saw pending.
            tick(TickTag),
            nil = ?QUEUE:recover_active(Queue),
            false = maps:get(recovery_armed, ledger(Queue)),
            assert_no_tick(TickTag)
        after cleanup(Publisher, Monitor, []) end
    end).

%% The first timer expires while the producer is still before its CAS. Even
%% though recovery_armed is false, this empty tick MUST increment the version.
%% The stale CAS then fails, and retry prearms a fresh timer.
expired_prearm_is_fenced() ->
    with_recovery_queue(fun(Queue, TickTag) ->
        {Publisher, Monitor, Tag} =
            paused(fun() -> ?QUEUE:publish(Queue, after_expiry, 1) end),
        try
            tick(TickTag),
            Before = maps:get(version, ledger(Queue)),
            false = maps:get(recovery_armed, ledger(Queue)),
            nil = ?QUEUE:recover_active(Queue),
            After = maps:get(version, ledger(Queue)),
            true = After > Before,
            false = maps:get(recovery_armed, ledger(Queue)),
            {ok, Id} = resume(Publisher, Monitor, Tag, any),
            true = maps:get(recovery_armed, ledger(Queue)),
            {ok, {Id, after_expiry}} = ?QUEUE:take(Queue),
            nil = ?QUEUE:release(Queue, Id),
            {error, empty} = ?QUEUE:take(Queue),
            tick(TickTag),
            nil = ?QUEUE:recover_active(Queue),
            assert_no_tick(TickTag)
        after cleanup(Publisher, Monitor, []) end
    end).

retained_recovery_is_active_only() ->
    with_recovery_queue(fun(Queue, Tag) ->
        Parent = self(),
        {Publisher, Monitor} = spawn_monitor(fun() ->
            {ok, Id} = ?QUEUE:retain(Queue, provisional),
            {ok, nil} = ?QUEUE:attach_cleanup(Queue, Id,
                fun() -> Parent ! {Tag, cleaned}, nil end),
            Parent ! {Tag, ready, Id},
            receive {Tag, stop} -> ok end
        end),
        try
            Id = receive {Tag, ready, Value} -> Value
                 after 5000 -> error(retained_setup_timeout) end,
            tick(Tag),
            nil = ?QUEUE:recover_active(Queue),
            true = maps:get(recovery_armed, ledger(Queue)),
            1 = maps:get(foreign_retained, ledger(Queue)),
            exit(Publisher, kill),
            receive {'DOWN', Monitor, process, Publisher, killed} -> ok
            after 5000 -> error(publisher_exit_timeout)
            end,
            tick(Tag),
            nil = ?QUEUE:recover_active(Queue),
            receive {Tag, cleaned} -> ok after 0 -> error(cleanup_not_run) end,
            false = maps:get(recovery_armed, ledger(Queue)),
            0 = maps:get(foreign_retained, ledger(Queue)),
            nil = ?QUEUE:release(Queue, Id),
            nil = ?QUEUE:recover_active(Queue),
            receive {Tag, cleaned} -> error(cleanup_ran_twice) after 0 -> ok end,
            %% Owner-held reservations stay charged but do not require a timer.
            {ok, Local} = ?QUEUE:retain(Queue, owner_held),
            nil = ?QUEUE:recover_active(Queue),
            false = maps:get(recovery_armed, ledger(Queue)),
            1 = maps:get(items, ledger(Queue)),
            nil = ?QUEUE:release(Queue, Local),
            assert_no_tick(Tag)
        after cleanup(Publisher, Monitor, []) end
    end).

rejection_does_not_arm() ->
    with_recovery_queue(fun(Queue, Tag) ->
        nil = ?QUEUE:close(Queue),
        Before = ledger(Queue),
        Parent = self(),
        {Publisher, Monitor} = spawn_monitor(fun() ->
            %% Closed takes precedence over oversized, including on the
            %% independent counter path. No scheduler or ledger CAS is needed.
            Result = ?QUEUE:publish(Queue, oversized, 1025),
            Parent ! {Tag, rejected, Result}
        end),
        try
            receive {Tag, rejected, {error, closed}} -> ok
            after 5000 -> error(rejection_timeout)
            end,
            receive {'DOWN', Monitor, process, Publisher, normal} -> ok
            after 5000 -> error(publisher_exit_timeout)
            end,
            Before = ledger(Queue),
            [{rejected, 1}] = ets:lookup(element(1, Queue), rejected),
            receive {Tag, timer, _} -> error(rejection_scheduled_recovery)
            after 0 -> ok end,
            assert_no_tick(Tag)
        after cleanup(Publisher, Monitor, []) end
    end).

new_queue() ->
    ?QUEUE:new(1, 8, router_queue, false, fun() -> nil end).

fixture() ->
    Queue = new_queue(),
    Target = new_queue(),
    nil = ?QUEUE:register_target(Queue, <<"socket">>, Target),
    {Queue, Target}.

%% Close has read an open row and prepared its CAS. Data wins the CAS first.
%% Retrying the close must put its control AFTER that data.
admission_before_close() ->
    {Queue, Target} = fixture(),
    {Publisher, Monitor, Tag} = paused(fun() -> ?QUEUE:close_target(Queue, <<"socket">>) end),
    try
        {ok, Id} = ?QUEUE:publish(Queue, <<"data">>, 8),
        resume(Publisher, Monitor, Tag, nil),
        {ok, {Id, <<"data">>}} = ?QUEUE:take(Queue),
        true = ?QUEUE:is_open(Target),
        nil = ?QUEUE:release(Queue, Id),
        {error, empty} = ?QUEUE:take(Queue),
        false = ?QUEUE:is_open(Target),
        assert_empty_controls(Queue)
    after cleanup(Publisher, Monitor, [Queue, Target]) end.

%% Data has prepared its CAS. Close wins first. The data retry must append
%% AFTER the control, so take closes the target before returning that data.
close_before_admission() ->
    {Queue, Target} = fixture(),
    {Publisher, Monitor, Tag} = paused(fun() -> ?QUEUE:publish(Queue, <<"data">>, 8) end),
    try
        nil = ?QUEUE:close_target(Queue, <<"socket">>),
        {ok, Id} = resume(Publisher, Monitor, Tag, any),
        {ok, {Id, <<"data">>}} = ?QUEUE:take(Queue),
        false = ?QUEUE:is_open(Target),
        nil = ?QUEUE:release(Queue, Id),
        assert_empty_controls(Queue)
    after cleanup(Publisher, Monitor, [Queue, Target]) end.

%% The publisher is paused AFTER reading the open row and preparing the CAS.
%% Removal, reincarnation, or completing a competing close invalidates it.
stale_close(Transition) ->
    {Queue, Target} = fixture(),
    Replacement = new_queue(),
    {Publisher, Monitor, Tag} = paused(fun() -> ?QUEUE:close_target(Queue, <<"socket">>) end),
    try
        case Transition of
            remove -> nil = ?QUEUE:remove_target(Queue, <<"socket">>);
            replace -> nil = ?QUEUE:register_target(Queue, <<"socket">>, Replacement);
            complete ->
                nil = ?QUEUE:close_target(Queue, <<"socket">>),
                {error, empty} = ?QUEUE:take(Queue)
        end,
        resume(Publisher, Monitor, Tag, nil),
        assert_empty_controls(Queue),
        {error, empty} = ?QUEUE:take(Queue),
        true = ?QUEUE:is_open(Replacement),
        case Transition of
            complete -> false = ?QUEUE:is_open(Target);
            _ -> true = ?QUEUE:is_open(Target)
        end,
        %% A new incarnation must still be independently closeable.
        nil = ?QUEUE:register_target(Queue, <<"socket">>, Replacement),
        nil = ?QUEUE:close_target(Queue, <<"socket">>),
        {error, empty} = ?QUEUE:take(Queue),
        false = ?QUEUE:is_open(Replacement),
        assert_empty_controls(Queue)
    after cleanup(Publisher, Monitor, [Queue, Target, Replacement]) end.

%% A turn completes at most 16 controls, preserving FIFO data and the
%% remaining controls' deduplication entries across yields.
bounded_controls() ->
    Queue = new_queue(),
    Targets = [{N, new_queue()} || N <- lists:seq(1, 33)],
    try
        lists:foreach(fun({Key, Target}) ->
            nil = ?QUEUE:register_target(Queue, Key, Target),
            nil = ?QUEUE:close_target(Queue, Key)
        end, Targets),
        {ok, Id} = ?QUEUE:publish(Queue, <<"data">>, 8),
        {error, yielded} = ?QUEUE:take(Queue),
        assert_closed_prefix(Targets, 16),
        assert_pending_controls(Queue, 17),
        lists:foreach(fun({Key, _}) ->
            nil = ?QUEUE:close_target(Queue, Key)
        end, Targets),
        assert_pending_controls(Queue, 17),
        {error, yielded} = ?QUEUE:take(Queue),
        assert_closed_prefix(Targets, 32),
        assert_pending_controls(Queue, 1),
        {ok, {Id, <<"data">>}} = ?QUEUE:take(Queue),
        assert_closed_prefix(Targets, 33),
        nil = ?QUEUE:release(Queue, Id),
        {error, empty} = ?QUEUE:take(Queue),
        assert_empty_controls(Queue)
    after
        lists:foreach(fun(Q) -> true = ets:delete(element(1, Q)) end,
                      [Queue | [Target || {_, Target} <- Targets]])
    end.

%% Pending controls remain cancellable by removal/reincarnation after a
%% yield. Exactly 16 completed controls followed by empty is Empty, not Yielded.
yielded_registry_changes() ->
    Queue = new_queue(),
    Replacement = new_queue(),
    Targets = [{N, new_queue()} || N <- lists:seq(1, 18)],
    try
        lists:foreach(fun({Key, Target}) ->
            nil = ?QUEUE:register_target(Queue, Key, Target),
            nil = ?QUEUE:close_target(Queue, Key)
        end, Targets),
        {error, yielded} = ?QUEUE:take(Queue),
        assert_pending_controls(Queue, 2),
        nil = ?QUEUE:register_target(Queue, 17, Replacement),
        nil = ?QUEUE:remove_target(Queue, 18),
        {error, empty} = ?QUEUE:take(Queue),
        assert_closed_prefix(Targets, 16),
        true = ?QUEUE:is_open(Replacement),
        assert_empty_controls(Queue),
        nil = ?QUEUE:close_target(Queue, 17),
        {error, empty} = ?QUEUE:take(Queue),
        false = ?QUEUE:is_open(Replacement),
        assert_empty_controls(Queue),
        lists:foreach(fun({Key, Target}) ->
            nil = ?QUEUE:register_target(Queue, Key, Target),
            nil = ?QUEUE:close_target(Queue, Key)
        end, lists:sublist(Targets, 16)),
        {error, empty} = ?QUEUE:take(Queue),
        assert_empty_controls(Queue)
    after
        lists:foreach(fun(Q) -> true = ets:delete(element(1, Q)) end,
                      [Queue, Replacement | [Target || {_, Target} <- Targets]])
    end.

assert_closed_prefix(Targets, Closed) ->
    lists:foreach(fun({Key, Target}) ->
        ExpectedOpen = Key > Closed,
        ExpectedOpen = ?QUEUE:is_open(Target)
    end, Targets).

assert_pending_controls(Queue, Count) ->
    [{state, State}] = ets:lookup(element(1, Queue), state),
    Count = map_size(maps:get(pending_closes, State)),
    Count = length([Control || Control = {target_close, _, _, _} <-
                                  queue:to_list(maps:get(pending, State))]),
    0 = maps:get(registry_epoch, State) rem 2,
    ok.

%% Pause the owner between the odd-epoch CAS and the even-epoch cleanup.
%% The data publisher must not wait for the registry transition to finish.
odd_epoch_allows_data() ->
    Parent = self(),
    Tag = make_ref(),
    {Owner, Monitor} = spawn_monitor(fun() ->
        Queue = new_queue(),
        Target = new_queue(),
        nil = ?QUEUE:register_target(Queue, <<"socket">>, Target),
        Parent ! {Tag, queue, Queue},
        %% register/remove each do two CAS operations. The second barrier
        %% observes an odd epoch and the changed registry row.
        put(queue_cas_barrier, {Parent, Tag, skip_first}),
        nil = ?QUEUE:remove_target(Queue, <<"socket">>),
        Parent ! {Tag, removed},
        receive {Tag, stop} -> ok end
    end),
    try
        Queue = receive {Tag, queue, Value} -> Value
                after 5000 -> error(owner_setup_timeout) end,
        receive {Tag, before_cas} -> ok after 5000 -> error(owner_barrier_timeout) end,
        [{state, #{registry_epoch := Epoch}}] = ets:lookup(element(1, Queue), state),
        1 = Epoch rem 2,
        {ok, Id} = ?QUEUE:publish(Queue, <<"data">>, 8),
        nil = ?QUEUE:release(Queue, Id),
        Owner ! {Tag, continue},
        receive {Tag, removed} -> ok after 5000 -> error(remove_timeout) end,
        assert_empty_controls(Queue)
    after
        cleanup(Owner, Monitor, [])
    end.

paused(Action) ->
    Parent = self(),
    Tag = make_ref(),
    {Publisher, Monitor} = spawn_monitor(fun() ->
        put(queue_cas_barrier, {Parent, Tag}),
        Result = Action(),
        Parent ! {Tag, result, Result}
    end),
    receive {Tag, before_cas} -> {Publisher, Monitor, Tag}
    after 5000 ->
        cleanup(Publisher, Monitor, []),
        error(publisher_barrier_timeout)
    end.

resume(Publisher, Monitor, Tag, Expected) ->
    Publisher ! {Tag, continue},
    Result = receive {Tag, result, Value} -> Value
             after 5000 -> error(publisher_result_timeout) end,
    case Expected of any -> ok; Result -> ok end,
    receive {'DOWN', Monitor, process, Publisher, normal} -> ok
    after 5000 -> error(publisher_exit_timeout)
    end,
    Result.

assert_empty_controls(Queue) ->
    [{state, State}] = ets:lookup(element(1, Queue), state),
    0 = map_size(maps:get(pending_closes, State)),
    false = maps:is_key(targets, State),
    0 = maps:get(registry_epoch, State) rem 2,
    [] = [Control || Control = {target_close, _, _, _} <-
                        queue:to_list(maps:get(pending, State))],
    ok.

telemetry_only_at_even_epoch() ->
    Parent = self(),
    Tag = make_ref(),
    Queue = beryl_work_queue_ffi:new(1, 8, router_queue, true, fun() -> nil end),
    Target = beryl_work_queue_ffi:new(1, 8, socket_queue, false, fun() -> nil end),
    Table = element(1, Queue),
    ok = telemetry:attach(Tag, [beryl, queue, occupancy],
        fun(_, _, _, _) ->
            case self() =:= Parent of
                true ->
                    [{state, #{registry_epoch := Epoch}}] = ets:lookup(Table, state),
                    Parent ! {Tag, telemetry_epoch, Epoch};
                false -> ok
            end
        end, nil),
    try
        nil = beryl_work_queue_ffi:register_target(Queue, <<"socket">>, Target),
        nil = beryl_work_queue_ffi:close_target(Queue, <<"socket">>),
        {error, empty} = beryl_work_queue_ffi:take(Queue),
        nil = beryl_work_queue_ffi:remove_target(Queue, <<"socket">>),
        telemetry_epochs(Tag, 5)
    after
        ok = telemetry:detach(Tag),
        true = ets:delete(Table),
        true = ets:delete(element(1, Target))
    end.

idle_take_has_no_telemetry() ->
    Parent = self(),
    Tag = make_ref(),
    Queue = ?QUEUE:new(1, 8, worker_queue, true, fun() -> nil end),
    ok = telemetry:attach(Tag, [beryl, queue, occupancy],
        fun(_, _, _, _) -> Parent ! {Tag, event} end, nil),
    try
        lists:foreach(fun(_) -> {error, empty} = ?QUEUE:take(Queue) end,
                      lists:seq(1, 100)),
        receive {Tag, event} -> error(idle_take_emitted_telemetry)
        after 0 -> ok end
    after
        ok = telemetry:detach(Tag),
        true = ets:delete(element(1, Queue))
    end.

telemetry_epochs(Tag, Remaining) ->
    receive
        {Tag, telemetry_epoch, Epoch} when Remaining > 0, Epoch rem 2 =:= 0 ->
            telemetry_epochs(Tag, Remaining - 1);
        {Tag, telemetry_epoch, Epoch} -> error({unexpected_telemetry_epoch, Epoch})
    after 0 ->
        0 = Remaining,
        ok
    end.

cleanup(Process, Monitor, Queues) ->
    CleanupMonitor = erlang:monitor(process, Process),
    exit(Process, kill),
    receive {'DOWN', CleanupMonitor, process, Process, _} -> ok
    after 5000 -> error(cleanup_exit_timeout)
    end,
    erlang:demonitor(Monitor, [flush]),
    lists:foreach(fun(Queue) -> true = ets:delete(element(1, Queue)) end, Queues).
