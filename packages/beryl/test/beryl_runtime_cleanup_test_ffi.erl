-module(beryl_runtime_cleanup_test_ffi).
-export([reductions/1, target_present/2, router_queue/1, with_root/2,
         with_full_router/2, down_pending/2, metadata/0, assert_monitor_index/2,
         measure_callback/1, owned_table_snapshot/0, router_subject/1,
         assert_stop_phase/3, with_suspended_actors/2]).

%% Return the stored Subject, not a fabricated subject with a fresh tag.
%% State has 25 fields: self_subject is element 8, role is element 25.
-spec router_subject(pid()) ->
    {subject, pid(), reference()} | {named_subject, atom()}.
router_subject(Router) ->
    State = router_state(Router),
    Subject = element(8, State),
    case Subject of
        {subject, Router, Tag} when is_reference(Tag) -> ok;
        {named_subject, Name} when is_atom(Name) ->
            Router = whereis(Name)
    end,
    Subject.

%% Option(Set(Pid)) is {some, {set, Map}} or none. gleam/set's Erlang
%% token is [], and gleam/dict uses native maps. Compare the whole set,
%% including tokens, so missing and unexpected PIDs both fail the test.
-spec assert_stop_phase(pid(), [pid()], boolean()) -> nil.
assert_stop_phase(Router, ExpectedOutstandingPids, PhaseTwoStarted) ->
    State = router_state(Router),
    {router_role, _Actors, _Monitors, _StopReply, Outstanding} =
        element(25, State),
    lists:foreach(fun(Pid) -> true = is_pid(Pid) end, ExpectedOutstandingPids),
    ExpectedSet = {set, maps:from_list([{Pid, []} || Pid <- ExpectedOutstandingPids])},
    case PhaseTwoStarted of
        false ->
            {some, ActualSet} = Outstanding,
            case ActualSet =:= ExpectedSet of
                true -> nil;
                false -> error({stop_outstanding_mismatch, ExpectedSet, ActualSet})
            end;
        true ->
            true = ExpectedSet =:= {set, #{}},
            none = Outstanding,
            nil
    end.

router_state(Router) ->
    State = sys:get_state(Router, 1000),
    true = is_tuple(State) andalso tuple_size(State) =:= 26
        andalso element(1, State) =:= state,
    {router_role, _Actors, _Monitors, _StopReply, _StopOutstanding} =
        element(25, State),
    State.

%% Own only successful suspensions. Nested after blocks unwind earlier
%% actors even if a later suspension, the action, or a resume fails.
%% Actors must be live, local OTP actors and not already sys:suspended.
-spec with_suspended_actors([pid()], fun(() -> T)) -> T.
with_suspended_actors([], Action) ->
    Action();
with_suspended_actors([Pid | Rest], Action) ->
    ok = sys:suspend(Pid, 1000),
    try with_suspended_actors(Rest, Action)
    after
        resume_live_actor(Pid)
    end.

resume_live_actor(Pid) ->
    case is_process_alive(Pid) of
        false -> ok;
        true ->
            try sys:resume(Pid, 1000)
            catch
                exit:{Reason, {sys, resume, [Pid, 1000]}}:Stack
                        when Reason =:= noproc; Reason =:= killed ->
                    %% Killing a suspended actor is deliberate fault injection.
                    %% Handle only its death race, never a timeout or other exit.
                    case is_process_alive(Pid) of
                        false -> ok;
                        true -> erlang:raise(exit, {Reason, {sys, resume, [Pid, 1000]}}, Stack)
                    end
            end
    end.

%% Preserve the callback's exact Gleam value; failures remain test failures.
-spec measure_callback(fun(() -> T)) -> {T, non_neg_integer()}.
measure_callback(Callback) ->
    {reductions, Before} = process_info(self(), reductions),
    Result = Callback(),
    {reductions, After} = process_info(self(), reductions),
    {Result, After - Before}.

%% Read-only caller-owned ETS totals; memory is in native words, not bytes.
-spec owned_table_snapshot() ->
    {non_neg_integer(), non_neg_integer(), non_neg_integer()}.
owned_table_snapshot() ->
    Owner = self(),
    Tables = [Table || Table <- ets:all(), ets:info(Table, owner) =:= Owner],
    lists:foldl(fun(Table, {Count, TotalEntries, MemoryWords}) ->
        {Count + 1,
         TotalEntries + ets:info(Table, size),
         MemoryWords + ets:info(Table, memory)}
    end, {0, 0, 0}, Tables).

%% Regression-only full-state inspection, NEVER a measurement barrier.
%% Match the private State's exact tag/arity (25 fields), role at element 25
%% (timer_subject is appended after it),
%% RouterRole's four fields, and SocketActorRef's nine fields. No state or
%% invented custom type crosses back to Gleam: success is exactly nil.
-spec assert_monitor_index(pid(), [{binary(), pid()}]) -> nil.
assert_monitor_index(Router, ExpectedActors) ->
    State = sys:get_state(Router, 1000),
    true = is_tuple(State) andalso tuple_size(State) =:= 26
        andalso element(1, State) =:= state,
    {router_role, Actors, Monitors, _StopReply, _StopOutstanding} = element(25, State),
    true = is_map(Actors) andalso is_map(Monitors),
    Expected = maps:from_list(ExpectedActors),
    true = map_size(Expected) =:= length(ExpectedActors),
    true = map_size(Actors) =:= map_size(Expected),
    RequiredMonitors = maps:fold(fun(Id, ActorRef, Acc) ->
        {socket_actor_ref, _Subject, Pid, ActorMonitor, AdmissionMonitor,
         _Admission, _Close, _Queue, _Topics, _ConnectedAt} = ActorRef,
        true = is_binary(Id) andalso is_pid(Pid)
            andalso is_reference(ActorMonitor) andalso is_reference(AdmissionMonitor)
            andalso ActorMonitor =/= AdmissionMonitor,
        {ok, Pid} = maps:find(Id, Expected),
        Acc#{ActorMonitor => Id, AdmissionMonitor => Id}
    end, #{}, Actors),
    %% Cardinality also detects references accidentally shared across actors.
    true = map_size(RequiredMonitors) =:= 2 * map_size(Actors),
    case Monitors =:= RequiredMonitors of
        true -> nil;
        false -> error({socket_monitor_index_mismatch, RequiredMonitors, Monitors})
    end.

%% These are test failures, not recoverable application errors. A dead router
%% must never be represented as a successful zero-reduction sample.
-spec reductions(pid()) -> non_neg_integer().
reductions(Pid) ->
    {reductions, Count} = process_info(Pid, reductions),
    Count.

%% Read ONE target row, not the queue ledger or the router's global state.
%% The caller captures this queue before the measured interval.
-spec target_present(tuple(), binary()) -> boolean().
target_present({Table, _, _, _, _, _, _}, Id) ->
    ets:member(Table, {target, Id}).

-spec router_queue(pid()) -> tuple().
router_queue(Router) ->
    {registered_name, Name} = process_info(Router, registered_name),
    {ok, Queue = {_, Router, _, _, _, _, _}} =
        beryl_work_queue_ffi:lookup(Name),
    Queue.

%% Gleam owns the fixture model and drives all lifecycle operations. The root
%% remains linked to the isolated caller, including if that caller is killed.
-spec with_root(pid(), fun(() -> T)) -> T.
with_root(Root, Action) ->
    try Action()
    after
        ok = gen_server:stop(Root, normal, 10000)
    end.

%% Fault injection is ONLY admission pressure: no router/topic/reverse-index
%% corruption. Retained values fill the real queue's item budget. The test
%% publishes a real leave to the socket queue while this router is suspended.
%% The rejected IndexLeave increments the real queue's rejection counter.
-spec with_full_router(tuple(), fun(() -> T)) -> T.
with_full_router(Queue = {_, Router, Items, _, _, _, _}, Action) ->
    beryl_router_ownership_test_ffi:with_suspended(Router, fun() ->
        Reservations = reserve_all(Queue, Items, []),
        try Action()
        after
            lists:foreach(fun(Id) ->
                nil = beryl_work_queue_ffi:release(Queue, Id)
            end, Reservations)
        end
    end).

reserve_all(_, 0, Acc) -> Acc;
reserve_all(Queue, Remaining, Acc) ->
    case beryl_work_queue_ffi:retain(Queue, nil) of
        {ok, Id} -> reserve_all(Queue, Remaining - 1, [Id | Acc]);
        Failure ->
            lists:foreach(fun(Id) ->
                nil = beryl_work_queue_ffi:release(Queue, Id)
            end, Acc),
            error({cleanup_fixture_queue_not_idle, Failure})
    end.

%% Bounded regression-only mailbox inspection, never used for measurements.
%% Match the actual OTP signal, not a subject or an arbitrary queued message.
-spec down_pending(pid(), pid()) -> boolean().
down_pending(Router, Actor) ->
    {messages, Messages} = process_info(Router, messages),
    lists:any(fun
        ({'DOWN', Ref, process, Pid, _}) when is_reference(Ref), Pid =:= Actor ->
            true;
        (_) -> false
    end, Messages).

%% Return primitive tuples, not an identity conversion into a Gleam record.
%% CPU model/hardware notes and actual compiler version are supplied in the
%% typed fixture config: BEAM cannot discover the invoking Gleam executable.
-spec metadata() -> {binary(), binary(), binary(), binary(), integer(), integer(),
                     integer(), integer()}.
metadata() ->
    {Family, OS} = os:type(),
    %% Keep the OS variant in the architecture field without shelling out.
    {VM, OTP, Architecture, OSFamily, Schedulers, Online, Logical, WordBytes} =
        {list_to_binary(erlang:system_info(system_version)),
         list_to_binary(erlang:system_info(otp_release)),
         list_to_binary(erlang:system_info(system_architecture)),
         atom_to_binary(Family, utf8),
         erlang:system_info(schedulers),
         erlang:system_info(schedulers_online),
         logical_processors(),
         erlang:system_info(wordsize)},
    {VM, OTP, <<Architecture/binary, " / ", (atom_to_binary(OS, utf8))/binary>>,
     OSFamily, Schedulers, Online, Logical, WordBytes}.

logical_processors() ->
    case erlang:system_info(logical_processors_available) of
        Count when is_integer(Count), Count >= 0 -> Count;
        unknown -> -1
    end.
