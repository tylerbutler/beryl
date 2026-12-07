-module(beryl_pubsub_test_ffi).
-export([is_scoped_wire_message/5, drain_messages/5,
         kill_scope/1, recovered/4, unmanaged_scope_rejected/1,
         during_outage/2, kill_registry/1, scope_pid/1,
         healthy_ready_reductions/2, timeout_call_cleans_up/1,
         with_malformed_messages/2, with_suspended_registry/2,
         membership_intent_size/1, nonlocal_leave_preserves_registry/1,
         call_target/1, operation_failure/1, with_unmanaged_scope/2,
         with_unreconciled_scope/2, registered_name/1, with_name_aliases/3,
         owner_down_prunes_pending_leaves/1,
         pending_leaves_survive_empty_sync/1,
         pending_fixture_caller_exit_cleans_up/1,
         membership_burst_coalesces/1, membership_reconciliation_wakes_again/1,
         membership_nonowner_unchanged/1, membership_dead_table_unavailable/1,
         subject_owner_rejection/1, local_subject_owners/0,
         registry_subject/1, ready_request/1, ready_after_registry_exit/2,
         with_exact_call_state/1, with_unpublished_endpoint/3,
         expired_registry/1]).

%% Match the concrete Ready constructor and Result reply declared in Gleam.
ready_request(Reply) ->
    {ready, Reply}.

ready_after_registry_exit(Registry, Reply) ->
    stop_fixture_process('beryl@pubsub_membership':pid(Registry)),
    ready_request(Reply).

%% Keep an unrelated live monitor and an unrelated DOWN queued across the
%% call. Equality checks identity and contents, not merely mailbox lengths.
with_exact_call_state(Action) ->
    Owner = spawn_link(fun owner_loop/0),
    Monitor = monitor(process, Owner),
    Unrelated = {'DOWN', make_ref(), process, Owner, unrelated},
    self() ! Unrelated,
    try
        Before = exact_call_state(),
        Action(),
        Before = exact_call_state(),
        nil
    after
        receive Unrelated -> ok after 0 -> ok end,
        erlang:demonitor(Monitor, [flush]),
        stop_fixture_process(Owner)
    end.

exact_call_state() ->
    {monitors, Monitors} = process_info(self(), monitors),
    {messages, Messages} = process_info(self(), messages),
    {lists:sort(Monitors), Messages}.

endpoint_table(Supervisor) ->
    {ok, #{start := {beryl_pubsub_ffi, start_memberships, [_, Table]}}} =
        supervisor:get_childspec(Supervisor, memberships),
    Supervisor = ets:info(Table, owner),
    protected = ets:info(Table, protection),
    Table.

with_unpublished_endpoint(Scope, Mode, Action) ->
    Registry = start_ready(Scope),
    {dictionary, Dictionary} = process_info(whereis(Scope), dictionary),
    [Supervisor | _] = proplists:get_value('$ancestors', Dictionary),
    Table = endpoint_table(Supervisor),
    [Published] = ets:lookup(Table, endpoint),
    %% sys executes this callback in the protected table's owning supervisor.
    _ = sys:replace_state(Supervisor, fun(State) ->
        case Mode of
            <<"absent">> -> ets:delete(Table, endpoint);
            <<"stale">> ->
                ets:insert(Table, {endpoint, self(), Registry})
        end,
        State
    end),
    try Action()
    after
        _ = sys:replace_state(Supervisor, fun(State) ->
            true = ets:insert(Table, Published),
            State
        end)
    end.

expired_registry(Scope) ->
    {ok, Supervisor} = beryl_pubsub_supervisor:start_link(Scope),
    try
        Table = endpoint_table(Supervisor),
        [{endpoint, Pid, Registry}] = ets:lookup(Table, endpoint),
        Pid = 'beryl@pubsub_membership':pid(Registry),
        {subject, Pid, Tag} = registry_subject(Registry),
        true = is_reference(Tag),
        {ok, nil} = 'beryl@pubsub_membership':ready(Registry),
        unlink(Supervisor),
        ok = gen_server:stop(Supervisor, normal, 1000),
        undefined = ets:info(Table),
        false = is_process_alive(Pid),
        Registry
    after
        case is_process_alive(Supervisor) of
            true -> stop_fixture_process(Supervisor);
            false -> ok
        end
    end.

%% Invoke from Gleam's with_isolated_caller with a distinct scope per test.
%% Only new_intent constructs Intent; these matches assert its actual runtime
%% layout. rasa 2.1.0 ships {table, Ref}/{atomic, Ref} Erlang representations.
%% Keep table/atomic operations on rasa's public compiled Gleam API.
with_intent_fixture(Scope, Action) ->
    with_pending_fixture(Scope, fun(Registry, RegistryPid, FakePg) ->
        Intent = 'beryl@pubsub_membership':new_intent(),
        {intent, Table, Producer, _Notify} = Intent,
        Producer = self(),
        try Action(Registry, RegistryPid, FakePg, Intent)
        after {ok, nil} = 'rasa@table':drop(Table)
        end
    end).

set_fixture_membership(Registry, Intent, Topic, Joined) ->
    {ok, nil} = 'beryl@pubsub_membership':set_membership(
        Registry, Intent, Topic, Joined).

queued_intent_wakes(Registry, Owner, Intent) ->
    {subject, Pid, Tag} = registry_subject(Registry),
    {messages, Messages} = process_info(Pid, messages),
    [Message || Message = {MessageTag, {sync_owner, P, I}} <- Messages,
        MessageTag =:= Tag, P =:= Owner, I =:= Intent].

assert_intent_wakes(Registry, Owner, Intent, Count) ->
    Count = length(queued_intent_wakes(Registry, Owner, Intent)),
    ok.

assert_fixture_topics(Pid, Owner, Expected) ->
    {Owners, _Pending} = fixture_memberships(sys:get_state(Pid, 1000)),
    Actual = case 'gleam@dict':get(Owners, Owner) of
        {error, nil} -> [];
        {ok, {owner, Owner, _Monitor, Topics}} -> 'gleam@set':to_list(Topics)
    end,
    Sorted = lists:sort(Expected),
    Sorted = lists:sort(Actual),
    ok.

membership_burst_coalesces(Scope) ->
    with_intent_fixture(Scope, fun(Registry, Pid, _Pg, Intent) ->
        {intent, Table, Owner, Notify} = Intent,
        true = erlang:suspend_process(Pid),
        try
            lists:foreach(fun(_) ->
                set_fixture_membership(Registry, Intent, <<"churn">>, true),
                set_fixture_membership(Registry, Intent, <<"churn">>, false)
            end, lists:seq(1, 100)),
            set_fixture_membership(Registry, Intent, <<"final">>, true),
            assert_intent_wakes(Registry, Owner, Intent, 1),
            1 = 'rasa@atomic':get(Notify),
            {ok, [{<<"final">>, nil}]} = 'rasa@table':to_list(Table)
        after erlang:resume_process(Pid)
        end,
        assert_fixture_topics(Pid, Owner, [<<"final">>]),
        0 = 'rasa@atomic':get(Notify),
        assert_intent_wakes(Registry, Owner, Intent, 0),
        nil
    end).

membership_reconciliation_wakes_again(Scope) ->
    with_intent_fixture(Scope, fun(Registry, Pid, Pg, Intent) ->
        {intent, Table, Owner, Notify} = Intent,
        Token = make_ref(),
        configure_fixture_pg(Pg, {hold_join, self(), Token}),
        set_fixture_membership(Registry, Intent, <<"before">>, true),
        %% A join call proves traversal has finished and the actor is still
        %% reconciling its first snapshot. No scheduling guess or sleep.
        receive {Token, Pg, join_blocked} -> ok
        after 1000 -> error(join_did_not_reach_pg)
        end,
        try
            0 = 'rasa@atomic':get(Notify),
            set_fixture_membership(Registry, Intent, <<"before">>, false),
            set_fixture_membership(Registry, Intent, <<"after">>, true),
            assert_intent_wakes(Registry, Owner, Intent, 1),
            1 = 'rasa@atomic':get(Notify),
            {ok, [{<<"after">>, nil}]} = 'rasa@table':to_list(Table)
        after Pg ! {Token, finish_join}
        end,
        %% The snapshot is sent by the producer behind its second SyncOwner.
        assert_fixture_topics(Pid, Owner, [<<"after">>]),
        0 = 'rasa@atomic':get(Notify),
        assert_intent_wakes(Registry, Owner, Intent, 0),
        nil
    end).

membership_nonowner_unchanged(Scope) ->
    with_intent_fixture(Scope, fun(Registry, Pid, _Pg, Intent) ->
        {intent, Table, Owner, Notify} = Intent,
        true = erlang:suspend_process(Pid),
        try
            %% Check both a clear notification and an already-pending wake.
            reject_fixture_nonowner(Registry, Intent),
            {ok, []} = 'rasa@table':to_list(Table),
            0 = 'rasa@atomic':get(Notify),
            assert_intent_wakes(Registry, Owner, Intent, 0),
            set_fixture_membership(Registry, Intent, <<"kept">>, true),
            {messages, Before} = process_info(Pid, messages),
            reject_fixture_nonowner(Registry, Intent),
            {messages, Before} = process_info(Pid, messages),
            {ok, [{<<"kept">>, nil}]} = 'rasa@table':to_list(Table),
            1 = 'rasa@atomic':get(Notify),
            assert_intent_wakes(Registry, Owner, Intent, 1)
        after erlang:resume_process(Pid)
        end,
        assert_fixture_topics(Pid, Owner, [<<"kept">>]),
        nil
    end).

reject_fixture_nonowner(Registry, Intent) ->
    Alias = erlang:alias(),
    Worker = spawn_link(fun() ->
        lists:foreach(fun({Topic, Joined}) ->
            {error, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, Topic, Joined)
        end, [{<<"intruder">>, true}, {<<"kept">>, false}]),
        Alias ! {Alias, self(), rejected}
    end),
    try
        receive {Alias, Worker, rejected} -> ok
        after 1000 -> error(nonowner_mutation_did_not_return)
        end
    after
        erlang:unalias(Alias),
        stop_fixture_process(Worker)
    end.

membership_dead_table_unavailable(Scope) ->
    with_intent_fixture(Scope, fun(Registry, Pid, _Pg, EmptyIntent) ->
        Alias = erlang:alias(),
        Producer = spawn_link(fun() ->
            Intent = 'beryl@pubsub_membership':new_intent(),
            Alias ! {Alias, self(), Intent},
            owner_loop()
        end),
        try
            DeadIntent = receive {Alias, Producer, Value} -> Value
            after 1000 -> error(producer_intent_not_received)
            end,
            {intent, Table, Producer, Notify} = DeadIntent,
            {ok, []} = 'rasa@table':to_list(Table),
            stop_fixture_process(Producer),
            {error, nil} = 'rasa@table':to_list(Table),
            %% Exercise private take_intent through the real actor. An
            %% unavailable snapshot must not be interpreted as empty intent.
            %% Deliberately target our live owner so DOWN cannot mask a clear.
            {ok, nil} = 'beryl@pubsub_membership':join(
                Registry, <<"kept">>, self()),
            registry_send(Registry, {sync_owner, self(), DeadIntent}),
            assert_fixture_topics(Pid, self(), [<<"kept">>]),
            0 = 'rasa@atomic':get(Notify),
            set_fixture_membership(Registry, EmptyIntent, <<"kept">>, false),
            assert_fixture_topics(Pid, self(), []),
            assert_fixture_failed_writes(Registry, Pid),
            nil
        after
            erlang:unalias(Alias),
            stop_fixture_process(Producer)
        end
    end).

assert_fixture_failed_writes(Registry, Pid) ->
    Intent = 'beryl@pubsub_membership':new_intent(),
    {intent, Table, Owner, Notify} = Intent,
    {ok, nil} = 'rasa@table':drop(Table),
    true = erlang:suspend_process(Pid),
    try
        lists:foreach(fun(Joined) ->
            {error, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, <<"unavailable">>, Joined),
            0 = 'rasa@atomic':get(Notify),
            assert_intent_wakes(Registry, Owner, Intent, 0)
        end, [true, false])
    after erlang:resume_process(Pid)
    end,
    ok.

%% Invalid native owners never cross a typed Gleam Subject boundary.
%% Run in with_isolated_caller so exact mailbox and monitor checks are private.
subject_owner_rejection(<<"remote">>) ->
    %% NEW_PID_EXT: a foreign handle without a peer or distribution connection.
    Node = atom_to_binary('beryl_subject_owner_fixture@remote', utf8),
    Owner = binary_to_term(<<131, 88, 119, (byte_size(Node)), Node/binary,
        1:32, 0:32, 1:32>>),
    true = is_pid(Owner),
    false = node(Owner) =:= node(),
    rejected_subject({subject, Owner, make_ref()});
subject_owner_rejection(<<"non_pid">>) ->
    Alias = erlang:alias(),
    try
        lists:foreach(fun(Owner) ->
            rejected_subject({subject, Owner, make_ref()})
        end, [undefined, 42, <<"owner">>, {}, [], make_ref(), Alias]),
        nil
    after erlang:unalias(Alias)
    end;
subject_owner_rejection(<<"dead">>) ->
    Owner = spawn_link(fun owner_loop/0),
    stop_fixture_process(Owner),
    rejected_subject({subject, Owner, make_ref()}).

rejected_subject(Subject) ->
    Before = subject_caller_state(),
    {error, call_unavailable} = beryl_ffi:actor_call(Subject, 1000,
        fun(_) -> error(rejected_request_constructed) end),
    Before = subject_caller_state(),
    nil.

subject_caller_state() ->
    {process_info(self(), monitors), process_info(self(), messages)}.

%% The Gleam test uses the serial lane for this fixed registered name.
%% This fixture owns the name only after register/2 succeeds.
local_subject_owners() ->
    Name = beryl_subject_owner_fixture,
    undefined = whereis(Name),
    rejected_subject({named_subject, Name}),
    Tag = make_ref(),
    Owner = spawn_link(fun() -> subject_owner_loop(Tag, Name) end),
    try
        true = register(Name, Owner),
        accepted_subject({subject, Owner, Tag}),
        accepted_subject({named_subject, Name})
    after stop_fixture_process(Owner)
    end,
    undefined = whereis(Name),
    rejected_subject({named_subject, Name}).

accepted_subject(Subject) ->
    Before = subject_caller_state(),
    {ok, nil} = beryl_ffi:actor_call(Subject, 1000,
        fun(Reply) -> {call, Reply} end),
    Before = subject_caller_state(),
    nil.

subject_owner_loop(DirectTag, Name) ->
    receive
        {Tag, {call, {subject, Alias, ReplyTag}}}
                when Tag =:= DirectTag; Tag =:= Name ->
            Alias ! {ReplyTag, nil},
            subject_owner_loop(DirectTag, Name)
    end.

%% Run from an isolated caller, with a fresh scope atom. These fixtures own
%% their standalone registry and fake scope; no supervised scope is replaced.
owner_down_prunes_pending_leaves(Scope) ->
    with_pending_fixture(Scope, fun(Registry, RegistryPid, FakePg) ->
        Owner = spawn_link(fun owner_loop/0),
        try
            join_fixture_topics(Registry, Owner),
            {Owners, _} = fixture_memberships(sys:get_state(RegistryPid, 1000)),
            {ok, {owner, Owner, OwnerRef, _}} = 'gleam@dict':get(Owners, Owner),
            Token = make_ref(),
            configure_fixture_pg(FakePg, {hold_leave, self(), Token}),
            registry_send(Registry, {leave, <<"room:pending">>, Owner, none}),
            %% pg is now blocked inside this Leave, after checking generation
            %% and liveness but before scheduling any recovery from its failure.
            receive {Token, FakePg, leave_blocked} -> ok
            after 1000 -> error(leave_did_not_reach_pg)
            end,
            stop_fixture_process(Owner),
            await_fixture_down(RegistryPid, OwnerRef, Owner,
                erlang:monotonic_time(millisecond) + 1000),
            Snapshot = queue_fixture_state(RegistryPid),
            try
                FakePg ! {Token, fail_leave},
                {AfterOwners, Pending} =
                    fixture_memberships(receive_fixture_state(Snapshot)),
                {error, nil} = 'gleam@dict':get(AfterOwners, Owner),
                [] = 'gleam@set':to_list(Pending),
                nil
            after erlang:unalias(Snapshot)
            end
        after stop_fixture_process(Owner)
        end
    end).

pending_leaves_survive_empty_sync(Scope) ->
    with_pending_fixture(Scope, fun(Registry, RegistryPid, FakePg) ->
        First = spawn_link(fun owner_loop/0),
        Other = spawn_link(fun owner_loop/0),
        Detached = spawn_link(fun owner_loop/0),
        Intent = 'beryl@pubsub_membership':new_intent(),
        {intent, IntentTable, _, _} = Intent,
        try
            lists:foreach(fun(Owner) -> join_fixture_topics(Registry, Owner) end,
                [First, Other, Detached]),
            {OriginalOwners, _} =
                fixture_memberships(sys:get_state(RegistryPid, 1000)),
            {ok, {owner, First, StaleRef, _}} =
                'gleam@dict':get(OriginalOwners, First),
            lists:foreach(fun(Topic) ->
                {ok, nil} = 'beryl@pubsub_membership':leave(Registry, Topic, First)
            end, [<<"room:pending">>, <<"room:keep">>]),
            join_fixture_topics(Registry, First),
            {Owners, _} = fixture_memberships(sys:get_state(RegistryPid, 1000)),
            {ok, {owner, First, FirstRef, _}} = 'gleam@dict':get(Owners, First),
            true = FirstRef =/= StaleRef,
            {ok, {owner, Detached, DetachedRef, _}} =
                'gleam@dict':get(Owners, Detached),
            configure_fixture_pg(FakePg, fail_leaves),
            true = erlang:suspend_process(RegistryPid),
            Snapshots = try
                %% All operations and snapshots precede every recovery timer
                %% they can create, regardless of scheduler delays.
                lists:foreach(fun(Owner) ->
                    registry_send(Registry,
                        {leave, <<"room:pending">>, Owner, none})
                end, [First, Other, Detached]),
                Before = queue_fixture_state(RegistryPid),
                RegistryPid ! {'DOWN', StaleRef, process, First, normal},
                RegistryPid ! {'DOWN', FirstRef, process, Other, normal},
                Stale = queue_fixture_state(RegistryPid),
                registry_send(Registry, {sync_owner, Detached, Intent}),
                Empty = queue_fixture_state(RegistryPid),
                %% A demonitor'ed owner is not an existing matching owner.
                RegistryPid ! {'DOWN', DetachedRef, process, Detached, normal},
                %% Nor may another empty sync recreate an untracked owner.
                registry_send(Registry, {sync_owner, Detached, Intent}),
                Untracked = queue_fixture_state(RegistryPid),
                RegistryPid ! {'DOWN', FirstRef, process, First, normal},
                Matching = queue_fixture_state(RegistryPid),
                [Before, Stale, Empty, Untracked, Matching]
            after erlang:resume_process(RegistryPid)
            end,
            try
                [BeforeState, StaleState, EmptyState, UntrackedState, FinalState] =
                    [receive_fixture_state(Ref) || Ref <- Snapshots],
                {BeforeOwners, BeforePending} = fixture_memberships(BeforeState),
                ExpectedBefore = lists:sort([
                    {Owner, <<"room:pending">>} || Owner <- [First, Other, Detached]
                ]),
                ExpectedBefore = lists:sort('gleam@set':to_list(BeforePending)),
                %% Both an old generation ref and a current ref with the wrong pid
                %% must preserve all owners and all pending leaves.
                {BeforeOwners, BeforePending} = fixture_memberships(StaleState),
                {EmptyOwners, EmptyPending} = fixture_memberships(EmptyState),
                {error, nil} = 'gleam@dict':get(EmptyOwners, Detached),
                ExpectedEmpty = lists:sort([
                    {Detached, <<"room:keep">>} | ExpectedBefore
                ]),
                ExpectedEmpty = lists:sort('gleam@set':to_list(EmptyPending)),
                {EmptyOwners, EmptyPending} = fixture_memberships(UntrackedState),
                {FinalOwners, FinalPending} = fixture_memberships(FinalState),
                {error, nil} = 'gleam@dict':get(FinalOwners, First),
                {ok, OtherOwner} = 'gleam@dict':get(BeforeOwners, Other),
                {ok, OtherOwner} = 'gleam@dict':get(FinalOwners, Other),
                ExpectedFinal = lists:sort([
                    {Other, <<"room:pending">>},
                    {Detached, <<"room:pending">>},
                    {Detached, <<"room:keep">>}
                ]),
                ExpectedFinal = lists:sort('gleam@set':to_list(FinalPending)),
                {monitors, Monitors} = process_info(RegistryPid, monitors),
                false = lists:member({process, Detached}, Monitors),
                nil
            after
                lists:foreach(fun erlang:unalias/1, Snapshots)
            end
        after
            {ok, nil} = 'rasa@table':drop(IntentTable),
            lists:foreach(fun stop_fixture_process/1, [First, Other, Detached])
        end
    end).

%% Model with_isolated_caller's timeout kill while pg holds a Leave.
%% The caller cannot run its after clauses; links must own the cleanup.
pending_fixture_caller_exit_cleans_up(Scope) ->
    Parent = erlang:alias(),
    Caller = spawn_link(fun() ->
        with_pending_fixture(Scope, fun(Registry, RegistryPid, FakePg) ->
            Owner = spawn_link(fun owner_loop/0),
            try
                join_fixture_topics(Registry, Owner),
                configure_fixture_pg(FakePg, {hold_leave, self(), Parent}),
                registry_send(Registry, {leave, <<"room:pending">>, Owner, none}),
                receive {Parent, FakePg, leave_blocked} -> ok
                after 1000 -> error(leave_did_not_reach_pg)
                end,
                Parent ! {Parent, self(), [RegistryPid, FakePg, Owner]},
                receive {Parent, finish} -> ok
                after 5000 -> error(fixture_caller_was_not_killed)
                end
            after stop_fixture_process(Owner)
            end
        end)
    end),
    try
        Children = receive {Parent, Caller, Pids} -> Pids
        after 2000 -> error(fixture_caller_did_not_block)
        end,
        Monitors = [{Pid, monitor(process, Pid)} || Pid <- Children],
        try
            stop_fixture_process(Caller),
            lists:foreach(fun({Pid, Ref}) ->
                receive {'DOWN', Ref, process, Pid, _Reason} -> ok
                after 1000 -> error(fixture_child_survived_caller)
                end
            end, Monitors),
            undefined = whereis(Scope),
            nil
        after
            lists:foreach(fun({_, Ref}) -> erlang:demonitor(Ref, [flush]) end,
                Monitors),
            lists:foreach(fun stop_fixture_process/1, Children)
        end
    after
        erlang:unalias(Parent),
        stop_fixture_process(Caller)
    end.

join_fixture_topics(Registry, Owner) ->
    lists:foreach(fun(Topic) ->
        {ok, nil} = 'beryl@pubsub_membership':join(Registry, Topic, Owner)
    end, [<<"room:pending">>, <<"room:keep">>]).

registry_send(Registry, Message) ->
    'gleam@erlang@process':send(registry_subject(Registry), Message).

%% Return only a captured actor subject, never a reconstructed pid/tag pair.
registry_subject({registry, _Owner, Subject, _Readiness}) ->
    Subject.

fixture_memberships({state, _Scope, _Registry, Owners, Pending, _Pg, _Retry}) ->
    {Owners, Pending}.

%% gleam_otp 1.3.0 replies to get_state with {ok, UserState}, not its
%% private actor loop record. Aliases prevent late replies on fixture failure.
queue_fixture_state(Pid) ->
    Alias = erlang:alias(),
    Pid ! {system, {self(), [alias | Alias]}, get_state},
    Alias.

receive_fixture_state(Alias) ->
    receive {[alias | Alias], {ok, State}} -> State
    after 1000 -> error(membership_state_barrier_timed_out)
    end.

with_pending_fixture(Scope, Action) ->
    undefined = whereis(Scope),
    undefined = ets:info(Scope),
    FakePg = spawn_link(fun() -> fixture_pg(success) end),
    try
        true = register(Scope, FakePg),
        {ok, {started, RegistryPid, Registry}} =
            'beryl@pubsub_membership':start(Scope),
        try
            {ok, nil} = 'beryl@pubsub_membership':ready(Registry),
            %% Initialisation schedules a Recover even when Ready succeeds.
            %% Observe it finish before testing failure/timer ordering.
            await_fixture_initial_recovery(RegistryPid,
                erlang:monotonic_time(millisecond) + 1000),
            Action(Registry, RegistryPid, FakePg)
        after stop_fixture_process(RegistryPid)
        end
    after stop_fixture_process(FakePg)
    end.

await_fixture_initial_recovery(Pid, Deadline) ->
    case sys:get_state(Pid, 1000) of
        {state, _, _, _, _, _, none} -> ok;
        {state, _, _, _, _, _, {some, _}} ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> await_fixture_initial_recovery(Pid, Deadline);
                false -> error(initial_recovery_did_not_finish)
            end
    end.

configure_fixture_pg(Pid, Mode) ->
    Ref = make_ref(),
    Pid ! {configure_fixture_pg, self(), Ref, Mode},
    receive {Ref, Pid, configured} -> ok
    after 1000 -> error(fake_pg_configuration_timed_out)
    end.

%% OTP 27/28 pg uses an infinite local gen_server call with a monitor ref.
%% Inject its precise call-failure signal without killing the registered
%% generation: the production boundary must retain the real pending Leave.
%% The injected call monitor belongs to the disposable registry, which is
%% always terminated before the fake scope.
fixture_pg(Mode) ->
    receive
        {configure_fixture_pg, Caller, Ref, NextMode} ->
            Caller ! {Ref, self(), configured},
            fixture_pg(NextMode);
        {'$gen_call', From, {join_local, _Topic, _Owner}} ->
            case Mode of
                {hold_join, Caller, Token} ->
                    Caller ! {Token, self(), join_blocked},
                    receive {Token, finish_join} ->
                        gen_server:reply(From, ok)
                    after 5000 -> error(fake_pg_join_release_timed_out)
                    end,
                    fixture_pg(success);
                _ ->
                    gen_server:reply(From, ok),
                    fixture_pg(Mode)
            end;
        {'$gen_call', From, {leave_local, _Topic, _Owner}} ->
            case Mode of
                success -> gen_server:reply(From, ok);
                fail_leaves -> fail_fixture_pg_call(From);
                {hold_leave, Caller, Token} ->
                    Caller ! {Token, self(), leave_blocked},
                    receive {Token, fail_leave} -> fail_fixture_pg_call(From)
                    after 5000 -> error(fake_pg_leave_release_timed_out)
                    end
            end,
            fixture_pg(Mode)
    end.

fail_fixture_pg_call({Caller, Ref}) when is_reference(Ref) ->
    Caller ! {'DOWN', Ref, process, self(), fixture_pg_unavailable},
    ok.

await_fixture_down(RegistryPid, Ref, Owner, Deadline) ->
    {messages, Messages} = process_info(RegistryPid, messages),
    case lists:member({'DOWN', Ref, process, Owner, killed}, Messages) of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> await_fixture_down(RegistryPid, Ref, Owner, Deadline);
                false -> error(owner_down_was_not_queued)
            end
    end.

stop_fixture_process(Pid) ->
    Ref = monitor(process, Pid),
    unlink(Pid),
    exit(Pid, kill),
    receive {'DOWN', Ref, process, Pid, _Reason} -> ok
    after 1000 ->
        erlang:demonitor(Ref, [flush]),
        error(fixture_process_did_not_stop)
    end.

registered_name(Pid) ->
    {registered_name, Name} = process_info(Pid, registered_name),
    Name.

%% Real handles remain untouched. Only the destination node gets aliases:
%% registered relays for actor calls and ETS aliases to its real local queues
%% and read model. Without origin guards a foreign lookup reaches this fixture.
with_name_aliases([], [], Action) ->
    Action();
with_name_aliases([Name | Names], [Name | LocalNames], Action) ->
    with_name_aliases(Names, LocalNames, Action);
with_name_aliases([Name | Names], [LocalName | LocalNames], Action) ->
    undefined = whereis(Name),
    undefined = ets:info(Name),
    LocalPid = whereis(LocalName),
    true = is_pid(LocalPid),
    {Relay, Monitor} = spawn_monitor(fun() -> relay_to(LocalPid) end),
    try
        true = register(Name, Relay),
        case ets:info(LocalName) of
            undefined -> ok;
            _ ->
                Name = ets:new(Name, [named_table, set, protected]),
                true = ets:insert(Name, ets:tab2list(LocalName))
        end,
        with_name_aliases(Names, LocalNames, Action)
    after
        case ets:info(Name, owner) of
            Owner when Owner =:= self() -> ets:delete(Name);
            _ -> ok
        end,
        exit(Relay, kill),
        receive {'DOWN', Monitor, process, Relay, killed} -> ok end
    end.

relay_to(Target) ->
    receive Message ->
        Target ! Message,
        relay_to(Target)
    end.

with_unreconciled_scope(Scope, Action) ->
    with_suspended_registry(Scope, fun(_RegistryPid) ->
        OldPid = kill_scope(Scope),
        Deadline = erlang:monotonic_time(millisecond) + 5000,
        NewPid = await_restarted_scope(Scope, OldPid, Deadline),
        %% The new pg has finished init but cannot have replayed local intent:
        %% the original registry is suspended with its old readiness marker.
        _ = sys:get_state(NewPid, 1000),
        [] = pg:get_local_members(Scope, <<"room:unreconciled">>),
        Action()
    end).

await_restarted_scope(Scope, OldPid, Deadline) ->
    case whereis(Scope) of
        Pid when is_pid(Pid), Pid =/= OldPid -> Pid;
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    receive after 1 -> ok end,
                    await_restarted_scope(Scope, OldPid, Deadline);
                false -> error(scope_did_not_restart)
            end
    end.

%% Test targets speak exactly the Subject(Subject(Nil)) protocol. A crashing
%% target exits only after receiving the request, exercising the DOWN branch.
call_target(<<"down">>) ->
    Pid = spawn(fun() ->
        receive {call_test, _Reply} ->
            exit({test_call_failure, 42, <<"original">>})
        end
    end),
    {subject, Pid, call_test};
call_target(<<"success">>) ->
    Pid = spawn(fun() ->
        receive {call_test, Reply} ->
            'gleam@erlang@process':send(Reply, nil)
        end
    end),
    {subject, Pid, call_test}.

operation_failure(<<"large">>) ->
    {native_failure, lists:duplicate(10000, <<"details">>)};
operation_failure(<<"unicode">>) ->
    %% Printable under both default latin1 and +pc unicode; ~tP legitimately
    %% renders CJK charlists as integer lists under the default printable range.
    {native_failure, [$c, $a, $f, 16#00E9]}.

with_unmanaged_scope(Scope, Action) ->
    {ok, Pid} = pg:start(Scope),
    try Action()
    after gen_server:stop(Pid)
    end.

start_ready(Scope) ->
    {ok, Registry} = beryl_pubsub_ffi:start_pg_scope(Scope),
    {ok, nil} = 'beryl@pubsub_membership':ready(Registry),
    Registry.

with_suspended_registry(Scope, Action) ->
    Registry = start_ready(Scope),
    Pid = 'beryl@pubsub_membership':pid(Registry),
    true = erlang:suspend_process(Pid),
    try Action(Pid)
    after erlang:resume_process(Pid)
    end.

membership_intent_size(Owner) ->
    %% The router owns exactly one rasa protected set (its intent); queues
    %% and read models use other names. Never sum unrelated rasa tables.
    case [Table || Table <- ets:all(),
            ets:info(Table, name) =:= rasa_table,
            ets:info(Table, owner) =:= Owner,
            ets:info(Table, type) =:= set,
            ets:info(Table, protection) =:= protected] of
        [] ->
            false = is_process_alive(Owner),
            0;
        [Table] ->
            Rows = ets:tab2list(Table),
            true = lists:all(fun
                ({Topic, nil}) when is_binary(Topic) -> true;
                (_) -> false
            end, Rows),
            length(Rows);
        _ -> error(ambiguous_membership_intent_table)
    end.

nonlocal_leave_preserves_registry(Scope) ->
    Registry = start_ready(Scope),
    RegistryPid = 'beryl@pubsub_membership':pid(Registry),
    {ok, Peer, _Node} = peer:start_link(#{
        name => peer:random_name("beryl_leave"),
        connection => standard_io,
        args => ["+S", "2:2"]
    }),
    try
        RemoteOwner = peer:call(Peer, erlang, whereis, [init]),
        {error, owner_not_local} = 'beryl@pubsub_membership':leave(
            Registry, <<"room:remote">>, RemoteOwner),
        {ok, nil} = 'beryl@pubsub_membership':ready(Registry),
        {ok, nil} = 'beryl@pubsub_membership':join(
            Registry, <<"room:healthy">>, self()),
        {ok, Instance} = 'beryl@pubsub':start(
            'beryl@pubsub':config_with_scope(atom_to_binary(Scope))),
        {ok, nil} = 'beryl@pubsub':broadcast(
            Instance, <<"room:healthy">>, <<"ok">>, nil),
        receive {Scope, <<"room:healthy">>, <<"ok">>, nil, system} -> ok
        after 1000 -> error(healthy_delivery_failed)
        end,
        RegistryPid = 'beryl@pubsub_membership':pid(
            start_ready(Scope)),
        {ok, nil} = 'beryl@pubsub_membership':leave(
            Registry, <<"room:healthy">>, self()),
        true
    after peer:stop(Peer)
    end.

with_malformed_messages(Scope, Receive) ->
    Messages = [
        {Scope},
        {Scope, <<"scope:malformed">>, <<"short">>, <<"payload">>},
        {Scope, <<"scope:malformed">>, <<"long">>, <<"payload">>, system, extra},
        {message, <<"scope:malformed">>, <<"legacy">>, <<"payload">>, system},
        {test_pubsub_other_ingress_scope, <<"scope:malformed">>,
         <<"wrong_scope">>, 42, system}
    ],
    lists:foreach(fun(Message) -> self() ! Message end, Messages),
    Receive(),
    Remaining = [receive Message -> true after 0 -> false end || Message <- Messages],
    lists:all(fun(Found) -> Found end, Remaining).

scope_pid(Scope) -> whereis(Scope).

healthy_ready_reductions(Scope, OwnerCount) ->
    Registry = start_ready(Scope),
    Owners = [spawn(fun owner_loop/0) || _ <- lists:seq(1, OwnerCount)],
    lists:foreach(fun({Owner, Index}) ->
        {ok, nil} = 'beryl@pubsub_membership':join(
            Registry, integer_to_binary(Index), Owner)
    end, lists:zip(Owners, lists:seq(1, OwnerCount))),
    RegistryPid = 'beryl@pubsub_membership':pid(Registry),
    {reductions, Before} = process_info(RegistryPid, reductions),
    {ok, nil} = 'beryl@pubsub_membership':ready(Registry),
    {reductions, After} = process_info(RegistryPid, reductions),
    OwnerMonitors = [{Owner, monitor(process, Owner)} || Owner <- Owners],
    lists:foreach(fun(Owner) -> Owner ! stop end, Owners),
    lists:foreach(fun({Owner, Monitor}) ->
        receive {'DOWN', Monitor, process, Owner, normal} -> ok end
    end, OwnerMonitors),
    wait_until_idle(RegistryPid),
    After - Before.

timeout_call_cleans_up(Scope) ->
    Registry = start_ready(Scope),
    RegistryPid = 'beryl@pubsub_membership':pid(Registry),
    Parent = self(),
    Worker = spawn(fun() ->
        {monitors, BeforeMonitors} = process_info(self(), monitors),
        true = erlang:suspend_process(RegistryPid),
        try
            {error, {call_failed, call_timed_out}} =
                'beryl@pubsub_membership':ready(Registry)
        after
            erlang:resume_process(RegistryPid)
        end,
        {ok, nil} = 'beryl@pubsub_membership':ready(Registry),
        {monitors, AfterMonitors} = process_info(self(), monitors),
        {messages, Messages} = process_info(self(), messages),
        Parent ! {self(), BeforeMonitors =:= AfterMonitors andalso Messages =:= []}
    end),
    receive
        {Worker, Clean} -> Clean
    after 6000 ->
        false
    end.

owner_loop() ->
    receive stop -> ok end.

wait_until_idle(Pid) ->
    case process_info(Pid, message_queue_len) of
        {message_queue_len, 0} -> ok;
        {message_queue_len, _} ->
            timer:sleep(1),
            wait_until_idle(Pid)
    end.

during_outage(Scope, Operation) ->
    {dictionary, Dictionary} = process_info(whereis(Scope), dictionary),
    [Supervisor | _] = proplists:get_value('$ancestors', Dictionary),
    ok = sys:suspend(Supervisor),
    try
        OldPid = kill_scope(Scope),
        Operation(),
        OldPid
    after
        ok = sys:resume(Supervisor)
    end.

kill_registry(Scope) ->
    Registry = start_ready(Scope),
    Pid = 'beryl@pubsub_membership':pid(Registry),
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Ref, process, Pid, killed} -> nil
    after 5000 -> error(registry_did_not_stop)
    end.

kill_scope(Scope) ->
    Pid = whereis(Scope),
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Ref, process, Pid, killed} -> Pid
    after 5000 -> error(scope_did_not_stop)
    end.

recovered(Scope, OldPid, Topic, Count) ->
    Pid = whereis(Scope),
    is_pid(Pid) andalso Pid =/= OldPid andalso
        length(pg:get_local_members(Scope, Topic)) =:= Count.

unmanaged_scope_rejected(Scope) ->
    {ok, Pid} = pg:start(Scope),
    Rejected = try
        {error, _Reason} = beryl_pubsub_ffi:start_pg_scope(Scope),
        is_process_alive(Pid)
    after
        gen_server:stop(Pid)
    end,
    Registry = start_ready(Scope),
    Rejected andalso
        is_pid('beryl@pubsub_membership':pid(Registry)).

drain_messages(Scope, Topic, Event, Payload, From) ->
    drain_messages(Scope, Topic, Event, Payload, From, 0).

drain_messages(Scope, Topic, Event, Payload, From, Count) ->
    receive
        {Scope, Topic, Event, Payload, From} ->
            drain_messages(Scope, Topic, Event, Payload, From, Count + 1)
    after 0 ->
        Count
    end.

is_scoped_wire_message(Scope, Topic, Event, Payload, Timeout) ->
    receive
        {Scope, Topic, Event, Payload, system} -> true;
        {message, Topic, Event, Payload, system} -> false
    after Timeout ->
        false
    end.
