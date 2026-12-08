#!/usr/bin/env escript
%% Run from the repository root against already-built beams (no build/install):
%% ERL_FLAGS='+S 2:2 +SDcpu 1 +SDio 1' /path/to/otp/bin/escript scripts/connection-limit-scaling.escript
%% Optional argument: ebin directory with BOTH baseline beryl@connection_limit.beam
%% and beryl_connection_limit_ffi.beam. Other dependencies use the current build.
%% --self-check runs only the deterministic quiescence check.
-mode(compile).

main(Arguments) ->
    Paths = filelib:wildcard("packages/beryl/build/dev/erlang/*/ebin"),
    true = Paths =/= [],
    ok = code:add_paths(Paths),
    case Arguments of
        ["--self-check"] -> barrier_self_check();
        _ -> run(Arguments)
    end.

run(Arguments) ->
    case Arguments of
        [] -> ok;
        [Directory] ->
            lists:foreach(fun(Module) ->
                {module, Module} = code:load_abs(
                    filename:join(Directory, atom_to_list(Module)))
            end, ['beryl@connection_limit', beryl_connection_limit_ffi]);
        _ -> erlang:error(expected_optional_baseline_ebin_directory)
    end,
    ok = barrier_self_check(),
    io:format("~sSchedulers=~p iterations=100 samples=5 rate_limit=disabled~n"
              "limiter=~s~nffi=~s~n"
              "Population = held permits on distinct IPs; acquire adds one temporarily.~n"
              "All timings include queue quiescence; idle measures its overhead.~n"
              "Reductions are limiter-only; elapsed includes caller/owner round trips.~n",
        [erlang:system_info(system_version),
         erlang:system_info(schedulers_online),
         code:which('beryl@connection_limit'), code:which(beryl_connection_limit_ffi)]),
    %% Only two generated names for this bounded benchmark VM; reused after cleanup.
    ManagerName = 'gleam@erlang@process':new_name(<<"scaling_checkpoint">>),
    WorkerName = 'gleam@erlang@process':new_name(<<"scaling_limiter">>),
    lists:foreach(fun(Population) ->
        Samples = [sample(Population, ManagerName, WorkerName)
                   || _ <- lists:seq(1, 5)],
        lists:foreach(fun(Operation) ->
            Values = [maps:get(Operation, Sample) || Sample <- Samples],
            io:format("population=~p operation=~p median_us/op=~.3f "
                      "median_limiter_reductions/op=~.3f samples=~p~n",
                [Population, Operation, median([Us || {Us, _} <- Values]),
                 median([R || {_, R} <- Values]), Values])
        end, [acquire, bind_away, bind_back, release, rejected, idle])
    end, [1, 100, 1000]).

sample(Population, ManagerName, WorkerName) ->
    {ok, {started, Manager, ManagerSubject}} =
        'beryl@connection_limit':start_checkpoint_manager(ManagerName),
    try
        {ok, {started, Worker, _}} = 'beryl@connection_limit':start_named(
            1, 0, 0, 0, 'beryl@overload':shared_limits(), WorkerName, ManagerSubject),
        try
            Owner = spawn_link(fun owner_loop/0),
            try
                Limiter = {some, 'beryl@connection_limit':from_name(WorkerName)},
                Held = [begin
                    {ok, {some, _} = Permit} =
                        'beryl@connection_limit':acquire_optional(
                            Limiter, integer_to_binary(Index)),
                    Permit
                end || Index <- lists:seq(1, Population)],
                barrier(Worker, Limiter),
                _ = rounds(10, Limiter, Worker, Owner, #{}),
                Totals = rounds(100, Limiter, Worker, Owner, #{}),
                lists:foreach(fun(Permit) ->
                    nil = 'beryl@connection_limit':release_optional(Permit)
                end, Held),
                barrier(Worker, Limiter),
                maps:map(fun(_, {Us, Reductions}) ->
                    {Us / 100, Reductions / 100}
                end, Totals)
            after
                stop(Owner)
            end
        after
            stop(Worker)
        end
    after
        stop(Manager)
    end.

rounds(0, _, _, _, Totals) -> Totals;
rounds(Count, Limiter, Worker, Owner, Totals) ->
    {{ok, {some, _} = Permit}, Acquire} = measure(Worker, Limiter, fun() ->
        'beryl@connection_limit':acquire_optional(Limiter, <<"transient">>)
    end),
    {{ok, nil}, Away} = measure(Worker, Limiter, fun() ->
        Ref = make_ref(),
        Owner ! {bind, self(), Ref, Permit},
        receive
            {bound, Ref, Outcome} -> Outcome
        after 5000 ->
            erlang:error(binding_owner_timeout)
        end
    end),
    {{ok, nil}, Back} = measure(Worker, Limiter, fun() ->
        'beryl@connection_limit':bind_optional(Permit)
    end),
    {nil, Release} = measure(Worker, Limiter, fun() ->
        'beryl@connection_limit':release_optional(Permit)
    end),
    {{error, nil}, Rejected} = measure(Worker, Limiter, fun() ->
        'beryl@connection_limit':acquire_optional(Limiter, <<"1">>)
    end),
    {ok, Idle} = measure(Worker, Limiter, fun() -> ok end),
    Next = lists:foldl(fun({Operation, {Us, Reductions}}, Acc) ->
        {OldUs, OldReductions} = maps:get(Operation, Acc, {0, 0}),
        Acc#{Operation => {OldUs + Us, OldReductions + Reductions}}
    end, Totals, [{acquire, Acquire}, {bind_away, Away}, {bind_back, Back},
                  {release, Release}, {rejected, Rejected}, {idle, Idle}]),
    rounds(Count - 1, Limiter, Worker, Owner, Next).

measure(Worker, Limiter, Action) ->
    {reductions, Before} = process_info(Worker, reductions),
    Start = erlang:monotonic_time(),
    Result = Action(),
    %% Include reserved Complete work and trailing Drain turns in this window,
    %% not in the next operation. Apply the same fence to the idle control.
    barrier(Worker, Limiter),
    Elapsed = erlang:convert_time_unit(
        erlang:monotonic_time() - Start, native, nanosecond),
    {reductions, After} = process_info(Worker, reductions),
    {Result, {Elapsed / 1000, After - Before}}.

barrier(Worker, {some, Limiter}) ->
    barrier(Worker, fun() ->
        'beryl@connection_limit':queue_snapshot(Limiter)
    end, erlang:monotonic_time(millisecond) + 5000).

barrier(Worker, Snapshot, Deadline) ->
    %% gleam_otp 1.3 supports resume but not sys:log/statistics. Resuming this
    %% already-running fixture acknowledges the system request without copying
    %% its state (get_state/get_status would introduce population-sized work).
    resume(Worker, Deadline),
    case Snapshot() of
        {ok, {occupancy, connection_queue, Items, _, _, _, _, _, _, _, _}}
                when Items > 0 ->
            barrier(Worker, Snapshot, Deadline);
        {ok, {occupancy, connection_queue, 0, _, _, _, _, _, _, _, _}} ->
            %% Zero includes reserved cleanup and running leases. It can become
            %% visible before the releasing callback sends its final Drain.
            %% Fence that callback, then the Drain it sent behind the first
            %% fence. No other producers run during this fixture's barrier.
            resume(Worker, Deadline),
            resume(Worker, Deadline);
        {error, Error} ->
            erlang:error({queue_snapshot_failed, Error})
    end.

resume(Worker, Deadline) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Remaining when Remaining > 0 -> ok = sys:resume(Worker, Remaining);
        _ -> erlang:error(queue_quiescence_timeout)
    end.

barrier_self_check() ->
    Caller = self(),
    Ref = make_ref(),
    Worker = spawn_link(fun() -> barrier_fixture(Caller, Ref) end),
    try
        Queue = receive
            {Ref, queue, Value} -> Value
        after 5000 -> erlang:error(self_check_start_timeout)
        end,
        Snapshot = fun() ->
            receive
                {Ref, snapshot_ready} -> beryl_work_queue_ffi:snapshot(Queue)
            after 5000 -> erlang:error(self_check_snapshot_timeout)
            end
        end,
        ok = barrier(Worker, Snapshot, erlang:monotonic_time(millisecond) + 5000),
        receive
            {Ref, drained} -> ok
        after 0 -> erlang:error(barrier_returned_before_cleanup)
        end
    after
        stop(Worker)
    end.

barrier_fixture(Caller, Ref) ->
    Queue = beryl_work_queue_ffi:new(
        4, 4096, connection_queue, false, fun() -> nil end),
    Key = make_ref(),
    {ok, _} = beryl_work_queue_ffi:publish_with_cleanup(Queue, Key, request, complete),
    {ok, {Request, request}} = beryl_work_queue_ffi:take(Queue),
    nil = beryl_work_queue_ffi:release(Queue, Request),
    {ok, nil} = beryl_work_queue_ffi:activate_cleanup(Queue, Key),
    Caller ! {Ref, queue, Queue},
    %% First snapshot must see reserved cleanup, despite an acknowledged fence.
    gen:reply(fixture_resume(), ok),
    Caller ! {Ref, snapshot_ready},
    gen:reply(fixture_resume(), ok),
    {ok, {Cleanup, complete}} = beryl_work_queue_ffi:take(Queue),
    nil = beryl_work_queue_ffi:release(Queue, Cleanup),
    Caller ! {Ref, snapshot_ready},
    %% Force the next fence to arrive between lease release and the self-send.
    %% Gate on request arrival, not a sleep; acknowledge only after the turn.
    Finishing = fixture_resume(),
    self() ! {Ref, drain},
    gen:reply(Finishing, ok),
    receive {Ref, drain} -> ok end,
    %% Force the caller to run before this final Drain finishes, too.
    Final = fixture_resume(),
    Caller ! {Ref, drained},
    gen:reply(Final, ok).

fixture_resume() ->
    receive
        {system, From, resume} -> From
    after 5000 -> erlang:error(self_check_fence_timeout)
    end.

owner_loop() ->
    receive
        {bind, Caller, Ref, Permit} ->
            {ok, nil} = Outcome = 'beryl@connection_limit':bind_optional(Permit),
            Caller ! {bound, Ref, Outcome},
            owner_loop()
    end.

stop(Pid) ->
    Monitor = monitor(process, Pid),
    unlink(Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after 5000 ->
        erlang:error({cleanup_timeout, Pid})
    end.

median(Values) -> lists:nth(3, lists:sort(Values)).
