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
         steady_intent_operation_counts/1,
         coalesced_intent_updates/1, intent_snapshot_retention/1,
         intent_update_during_pg_drain/1,
         prepublished_intent_update/1, delete_intent_table/2,
         intent_read_concurrency/1, otp28_available/0,
         native_intent_race/2, native_intent_race_on_peer/2]).

otp28_available() ->
    list_to_integer(erlang:system_info(otp_release)) >= 28.

%% Trace:return_trace messages are asynchronous and cannot act as breakpoints.
%% OTP28's native debugger CAN stop at an exact source boundary. Its debugger
%% registration and breakpoints are node-wide, so own a disposable +D peer,
%% never touch the runner's debugger or globally reload production modules.
%% This uses the runner's installed Erlang executable and built code paths.
native_intent_race(FullSnapshot, Prepublication) ->
    {ok, Peer, _} = peer:start_link(#{
        connection => standard_io,
        exec => filename:join([code:root_dir(), "bin", "erl"]),
        args => ["+D", "+S", "2:2", "-pa" | code:get_path()]
    }),
    try
        peer:call(Peer, ?MODULE, native_intent_race_on_peer,
            [FullSnapshot, Prepublication], 5000)
    after peer:stop(Peer)
    end.

native_intent_race_on_peer(FullSnapshot, Prepublication) ->
    true = erl_debugger:supported(),
    {module, beryl_pubsub_ffi} = code:ensure_loaded(beryl_pubsub_ffi),
    load_native_intent_source(),
    {ok, Session} = erl_debugger:register(self()),
    try
        case Prepublication of
            true -> native_prepublication(Session, FullSnapshot);
            false -> native_aba(Session, FullSnapshot)
        end,
        nil
    after erl_debugger:unregister(self(), Session)
    end.

%% Gleam's debug_info stores abstract forms, not native breakpoint instructions.
%% OTP28 beam_debug_info adds debug_line instructions and disables optimizations
%% that obscure source boundaries. Execute the identical built production source
%% on this disposable peer only; never write a BEAM or reload the runner's code.
load_native_intent_source() ->
    Info = beryl_pubsub_ffi:module_info(compile),
    Source = proplists:get_value(source, Info),
    Options = proplists:get_value(options, Info, []),
    {ok, beryl_pubsub_ffi, Binary, []} = compile:noenv_file(Source,
        [binary, return_errors, return_warnings, beam_debug_info | Options]),
    true = byte_size(Binary) < 1048576,
    {module, beryl_pubsub_ffi} =
        code:load_binary(beryl_pubsub_ffi, Source, Binary),
    ok.

native_aba(Session, FullSnapshot) ->
    Intent = beryl_pubsub_ffi:new_membership_intent(),
    {_, _, {Notify, Delta}} = Intent,
    Token = erlang:alias(),
    Topic = <<"room:native:aba">>,
    try
        true = beryl_pubsub_ffi:set_membership_intent(Intent, Topic, true),
        {ok, [Topic]} = beryl_pubsub_ffi:take_membership_intent(Intent),
        true = beryl_pubsub_ffi:set_membership_intent(Intent, Topic, true),
        [{Topic, OldVersion, true}] = ets:lookup(Delta, Topic),
        {Function, Arity, Call, Argument} = case FullSnapshot of
            true -> {take_membership_intent, 1, tab2list, 'Table'};
            false -> {acknowledge_intent, 3, select_delete, 'Delta'}
        end,
        with_native_breakpoint(Function, Arity, Call, Argument, fun(Line) ->
            Consumer = spawn_link(fun() ->
                Result = case FullSnapshot of
                    true -> beryl_pubsub_ffi:take_membership_intent(Intent);
                    false -> beryl_pubsub_ffi:drain_membership_intent(Intent)
                end,
                Token ! {Token, self(), Result},
                owner_loop()
            end),
            try
                Resume = await_native_breakpoint(
                    Session, Consumer, Function, Arity, Line),
                try
                    %% The snapshot has already captured the old Delta, or the
                    %% drain has read desired and is about to ack OldVersion.
                    0 = atomics:get(Notify, 1),
                    true = beryl_pubsub_ffi:set_membership_intent(
                        Intent, Topic, false),
                    false = beryl_pubsub_ffi:set_membership_intent(
                        Intent, Topic, true),
                    [{Topic, NewVersion, true}] = ets:lookup(Delta, Topic),
                    true = NewVersion =/= OldVersion
                after
                    %% Disable BEFORE resuming: no later acknowledgement in
                    %% this consumer (or our assertions) can hit the breakpoint.
                    ok = erl_debugger:breakpoint(beryl_pubsub_ffi, Line, false),
                    ok = Resume()
                end,
                Expected = case FullSnapshot of
                    true -> {ok, [Topic]};
                    false -> {ok, [{Topic, true}]}
                end,
                receive {Token, Consumer, Expected} -> ok
                after 1000 -> error(native_aba_result_timed_out)
                end,
                %% Same Joined value cannot authorize deleting a newer version.
                [{Topic, RemainingVersion, true}] = ets:lookup(Delta, Topic),
                true = RemainingVersion =/= OldVersion,
                1 = atomics:get(Notify, 1)
            after stop_fixture_process(Consumer)
            end
        end),
        {ok, [{Topic, true}]} =
            beryl_pubsub_ffi:drain_membership_intent(Intent),
        [] = ets:lookup(Delta, Topic)
    after
        erlang:unalias(Token),
        delete_fixture_intent(Intent)
    end.

native_prepublication(Session, FullSnapshot) ->
    Token = erlang:alias(),
    Producer = spawn_link(fun() ->
        Intent = beryl_pubsub_ffi:new_membership_intent(),
        Token ! {Token, self(), {intent, Intent}},
        native_intent_producer(Intent, Token)
    end),
    try
        Intent = receive {Token, Producer, {intent, Handle}} -> Handle
        after 1000 -> error(native_intent_creation_timed_out)
        end,
        {Desired, Producer, {Notify, Delta}} = Intent,
        Topic = <<"room:native:prepublication">>,
        lists:foreach(fun(Joined) ->
            Call = case Joined of true -> insert; false -> delete end,
            with_native_breakpoint(set_membership_intent, 3, Call, 'Table',
                fun(Line) ->
                    Producer ! {Token, set, Topic, Joined},
                    Resume = await_native_breakpoint(
                        Session, Producer, set_membership_intent, 3, Line),
                    try
                        %% This is the REAL setter, paused after delta publish,
                        %% before desired commit and before its notification.
                        [{Topic, Version, Joined}] = ets:lookup(Delta, Topic),
                        Before = ets:member(Desired, Topic),
                        true = Before =/= Joined,
                        case FullSnapshot of
                            true ->
                                {ok, Topics} =
                                    beryl_pubsub_ffi:take_membership_intent(Intent),
                                Before = lists:member(Topic, Topics);
                            false ->
                                {ok, [{Topic, Before}]} =
                                    beryl_pubsub_ffi:drain_membership_intent(Intent)
                        end,
                        [{Topic, Version, Joined}] = ets:lookup(Delta, Topic),
                        0 = atomics:get(Notify, 1)
                    after
                        ok = erl_debugger:breakpoint(
                            beryl_pubsub_ffi, Line, false),
                        ok = Resume()
                    end
                end),
            receive {Token, Producer, {written, true}} -> ok
            after 1000 -> error(native_intent_commit_did_not_wake)
            end,
            {ok, [{Topic, Joined}]} =
                beryl_pubsub_ffi:drain_membership_intent(Intent),
            [] = ets:lookup(Delta, Topic)
        end, [true, false, true])
    after
        erlang:unalias(Token),
        stop_fixture_process(Producer)
    end.

native_intent_producer(Intent, Token) ->
    receive
        {Token, set, Topic, Joined} ->
            Wake = beryl_pubsub_ffi:set_membership_intent(Intent, Topic, Joined),
            Token ! {Token, self(), {written, Wake}},
            native_intent_producer(Intent, Token)
    end.

await_native_breakpoint(Session, Pid, Function, Arity, Line) ->
    receive
        {debugger_event, Session,
            {breakpoint, Pid, {beryl_pubsub_ffi, Function, Arity}, Line, Resume}} ->
            Resume
    after 1000 -> error(native_intent_breakpoint_timed_out)
    end.

%% Resolve lines from the built module's actual source, not fragile hard-coded
%% offsets. Parsing is read-only; no production source/BEAM is rewritten.
with_native_breakpoint(Function, Arity, Call, Argument, Action) ->
    Source = proplists:get_value(source, beryl_pubsub_ffi:module_info(compile)),
    {ok, Forms} = epp:parse_file(Source, [], []),
    [Clauses] = [Body || {function, _, Name, Count, Body} <- Forms,
        Name =:= Function, Count =:= Arity],
    [Line] = native_call_lines(Clauses, Call, Argument),
    ok = erl_debugger:breakpoint(beryl_pubsub_ffi, Line, true),
    try Action(Line)
    after erl_debugger:breakpoint(beryl_pubsub_ffi, Line, false)
    end.

native_call_lines({call, Anno,
        {remote, _, {atom, _, ets}, {atom, _, Call}},
        [{var, _, Argument} | _]}, Call, Argument) ->
    [erl_anno:line(Anno)];
native_call_lines(Term, Call, Argument) when is_tuple(Term) ->
    native_call_lines(tuple_to_list(Term), Call, Argument);
native_call_lines(Terms, Call, Argument) when is_list(Terms) ->
    lists:flatmap(fun(Term) -> native_call_lines(Term, Call, Argument) end, Terms);
native_call_lines(_, _, _) -> [].

%% These are test-only native capabilities, not casts of Gleam values. The
%% locked gleam_erlang/gleam_otp APIs have no isolated trace-session API.
%% Counts are six integers: desired snapshots, delta snapshots, differences,
%% folds over more than four members, total folded members, key-bound acks.
%% Trace only this fixture's registry; never use VM-wide process selectors.
steady_intent_operation_counts(Scope) ->
    with_pending_fixture(Scope, fun(Registry, RegistryPid, _FakePg) ->
        Intent = 'beryl@pubsub_membership':new_intent(),
        try
            [begin
                lists:foreach(fun(Index) ->
                    _Wake = beryl_pubsub_ffi:set_membership_intent(
                        Intent, integer_to_binary(Index), true)
                end, lists:seq(1, Size)),
                sync_fixture_intent(RegistryPid, Intent),
                %% Do not inspect Owner here: this counting helper also runs
                %% against the pre-integration full-take actor for a baseline.
                count_steady_updates(Registry, RegistryPid, Intent)
            end || Size <- [32, 256, 2048]]
        after delete_fixture_intent(Intent)
        end
    end).

count_steady_updates(Registry, RegistryPid,
        {Desired, _, {_, Delta}} = Intent) ->
    Session = trace:session_create(beryl_pubsub_steady_test, self(), []),
    try
        lists:foreach(fun({Module, _, _} = MFA) ->
            {module, Module} = code:ensure_loaded(Module),
            1 = trace:function(Session, MFA, [], [local])
        end, [{ets, tab2list, 1}, {ets, select_delete, 2},
              {'gleam@set', difference, 2}, {'gleam@set', fold, 3}]),
        1 = trace:process(Session, RegistryPid, true, [call]),
        lists:foreach(fun(Joined) ->
            {ok, nil} = 'beryl@pubsub_membership':join(
                Registry, <<"1">>, self()),
            {ok, nil} = 'beryl@pubsub_membership':leave(
                Registry, <<"room:absent">>, self()),
            {ok, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, <<"room:measured">>, Joined),
            fixture_state_barrier(RegistryPid)
        end, [true, false, true]),
        1 = trace:process(Session, RegistryPid, false, [call]),
        Delivered = trace:delivered(Session, RegistryPid),
        collect_intent_counts(RegistryPid, Delivered, Desired, Delta,
            {0, 0, 0, 0, 0, 0})
    after trace:session_destroy(Session)
    end.

collect_intent_counts(Pid, Delivered, Desired, Delta,
        {Full, Changed, Differences, FullFolds, FoldItems, Acks} = Counts) ->
    receive
        {trace, Pid, call, {ets, tab2list, [Desired]}} ->
            collect_intent_counts(Pid, Delivered, Desired, Delta,
                {Full + 1, Changed, Differences, FullFolds, FoldItems, Acks});
        {trace, Pid, call, {ets, tab2list, [Delta]}} ->
            collect_intent_counts(Pid, Delivered, Desired, Delta,
                {Full, Changed + 1, Differences, FullFolds, FoldItems, Acks});
        {trace, Pid, call, {'gleam@set', difference, [_, _]}} ->
            collect_intent_counts(Pid, Delivered, Desired, Delta,
                {Full, Changed, Differences + 1, FullFolds, FoldItems, Acks});
        {trace, Pid, call, {'gleam@set', fold, [{set, Members}, _, _]}} ->
            Size = maps:size(Members),
            Large = case Size > 4 of true -> 1; false -> 0 end,
            collect_intent_counts(Pid, Delivered, Desired, Delta,
                {Full, Changed, Differences, FullFolds + Large,
                 FoldItems + Size, Acks});
        {trace, Pid, call, {ets, select_delete, [Delta, Specification]}} ->
            %% Verify that each acknowledgement really binds the table key,
            %% reference version AND Bool, rather than scanning/unconditional
            %% deletion masquerading as bounded delta processing.
            [{{Topic, '$1', '$2'},
              [{'=:=', '$1', {const, Version}},
               {'=:=', '$2', {const, Joined}}], [true]}] = Specification,
            true = is_binary(Topic),
            true = is_reference(Version),
            true = is_boolean(Joined),
            collect_intent_counts(Pid, Delivered, Desired, Delta,
                {Full, Changed, Differences, FullFolds, FoldItems, Acks + 1});
        {trace_delivered, Pid, Delivered} -> Counts
    after 1000 -> error(intent_trace_delivery_timed_out)
    end.

coalesced_intent_updates(Scope) ->
    with_pending_fixture(Scope, fun(Registry, RegistryPid, _FakePg) ->
        Intent = 'beryl@pubsub_membership':new_intent(),
        try
            {ok, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, <<"room:keep">>, true),
            fixture_state_barrier(RegistryPid),
            true = erlang:suspend_process(RegistryPid),
            try
                lists:foreach(fun(Joined) ->
                    {ok, nil} = 'beryl@pubsub_membership':set_membership(
                        Registry, Intent, <<"room:coalesced">>, Joined)
                end, [true, false, true]),
                {messages, Messages} = process_info(RegistryPid, messages),
                1 = length([ok || {pubsub_memberships,
                    {sync_owner, Owner, Handle}} <- Messages,
                    Owner =:= self(), Handle =:= Intent]),
                {_, _, {Notify, Delta}} = Intent,
                1 = atomics:get(Notify, 1),
                [{<<"room:coalesced">>, Version, true}] = ets:tab2list(Delta),
                true = is_reference(Version)
            after erlang:resume_process(RegistryPid)
            end,
            assert_fixture_topics(RegistryPid, self(),
                [<<"room:keep">>, <<"room:coalesced">>]),
            {_, _, {_, DeltaAfter}} = Intent,
            [] = ets:tab2list(DeltaAfter),
            nil
        after delete_fixture_intent(Intent)
        end
    end).

%% Draining Delta must not be mistaken for a full snapshot by a new consumer.
%% Cover first sync, switching handles on the same owner, and a fresh registry.
intent_snapshot_retention(Scope) ->
    with_pending_fixture(Scope, fun(_Registry, RegistryPid, _FakePg) ->
        First = 'beryl@pubsub_membership':new_intent(),
        Replacement = 'beryl@pubsub_membership':new_intent(),
        Topics = [<<"room:old:a">>, <<"room:old:b">>, <<"room:old:c">>],
        try
            lists:foreach(fun(Intent) ->
                lists:foreach(fun(Topic) ->
                    _Wake = beryl_pubsub_ffi:set_membership_intent(
                        Intent, Topic, true)
                end, Topics),
                {ok, Changes} = beryl_pubsub_ffi:drain_membership_intent(Intent),
                3 = length(Changes)
            end, [First, Replacement]),
            sync_fixture_intent(RegistryPid, First),
            assert_fixture_topics(RegistryPid, self(), Topics),
            assert_fixture_handle(RegistryPid, First),
            sync_fixture_intent(RegistryPid, Replacement),
            assert_fixture_topics(RegistryPid, self(), Topics),
            assert_fixture_handle(RegistryPid, Replacement),
            stop_fixture_process(RegistryPid),
            {ok, {started, NewPid, NewRegistry}} =
                'beryl@pubsub_membership':start(Scope),
            try
                {ok, nil} = 'beryl@pubsub_membership':ready(NewRegistry),
                await_fixture_initial_recovery(NewPid,
                    erlang:monotonic_time(millisecond) + 1000),
                sync_fixture_intent(NewPid, Replacement),
                assert_fixture_topics(NewPid, self(), Topics),
                assert_fixture_handle(NewPid, Replacement),
                nil
            after stop_fixture_process(NewPid)
            end
        after
            delete_fixture_intent(First),
            delete_fixture_intent(Replacement)
        end
    end).

%% The fake pg blocks AFTER the registry drains intent but BEFORE it finishes
%% applying that batch. Updates queue exactly one next wake while it is blocked.
%% Same-topic leave/rejoin/leave is ABA, not a timer-based scheduling guess.
intent_update_during_pg_drain(Scope) ->
    with_pending_fixture(Scope, fun(Registry, RegistryPid, FakePg) ->
        Intent = 'beryl@pubsub_membership':new_intent(),
        Token = erlang:alias(),
        try
            lists:foreach(fun(Topic) ->
                {ok, nil} = 'beryl@pubsub_membership':set_membership(
                    Registry, Intent, Topic, true)
            end, [<<"room:keep">>, <<"room:aba">>]),
            fixture_state_barrier(RegistryPid),
            configure_fixture_pg(FakePg, {hold_leave_success, self(), Token}),
            {ok, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, <<"room:aba">>, false),
            receive {Token, FakePg, leave_blocked} -> ok
            after 1000 -> error(intent_leave_did_not_block)
            end,
            {ok, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, <<"room:aba">>, true),
            {ok, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, <<"room:aba">>, false),
            {ok, nil} = 'beryl@pubsub_membership':set_membership(
                Registry, Intent, <<"room:during">>, true),
            {_, _, {Notify, Delta}} = Intent,
            1 = atomics:get(Notify, 1),
            2 = ets:info(Delta, size),
            FakePg ! {Token, succeed_leave},
            assert_fixture_topics(RegistryPid, self(),
                [<<"room:keep">>, <<"room:during">>]),
            [] = ets:tab2list(Delta),
            0 = atomics:get(Notify, 1),
            nil
        after
            erlang:unalias(Token),
            delete_fixture_intent(Intent)
        end
    end).

%% Stage the producer's documented publication/commit boundary explicitly:
%% no scheduler or trace-delivery timing can put the desired write before the
%% drain. Use the actual exported full/drain boundaries on both sides.
prepublished_intent_update(FullSnapshot) ->
    Intent = 'beryl@pubsub_membership':new_intent(),
    {Desired, _, {Notify, Delta}} = Intent,
    Topic = <<"room:prepublished">>,
    try
        lists:foreach(fun(Joined) ->
            Version = make_ref(),
            true = ets:insert(Delta, {Topic, Version, Joined}),
            ExpectedBefore = ets:member(Desired, Topic),
            case FullSnapshot of
                true ->
                    {ok, Topics} = beryl_pubsub_ffi:take_membership_intent(Intent),
                    ExpectedBefore = lists:member(Topic, Topics);
                false ->
                    {ok, [{Topic, ExpectedBefore}]} =
                        beryl_pubsub_ffi:drain_membership_intent(Intent)
            end,
            %% A mismatching prepublished edge must survive acknowledgement.
            [{Topic, Version, Joined}] = ets:lookup(Delta, Topic),
            case Joined of
                true -> true = ets:insert(Desired, {Topic});
                false -> true = ets:delete(Desired, Topic)
            end,
            ok = atomics:compare_exchange(Notify, 1, 0, 1),
            {ok, [{Topic, Joined}]} =
                beryl_pubsub_ffi:drain_membership_intent(Intent),
            [] = ets:lookup(Delta, Topic)
        end, [true, false, true]),
        nil
    after delete_fixture_intent(Intent)
    end.

delete_intent_table({Desired, _, {_, Delta}}, DeleteDesired) ->
    true = ets:delete(case DeleteDesired of
        true -> Desired;
        false -> Delta
    end),
    nil.

intent_read_concurrency({Desired, _, _}) ->
    Readiness = beryl_pubsub_ffi:new_readiness(),
    try
        {ets:info(Desired, read_concurrency),
         ets:info(Readiness, read_concurrency)}
    after ets:delete(Readiness)
    end.

delete_fixture_intent({Desired, _, {_, Delta}}) ->
    lists:foreach(fun(Table) ->
        case ets:info(Table, owner) of
            undefined -> ok;
            Owner when Owner =:= self() -> ets:delete(Table)
        end
    end, [Desired, Delta]).

sync_fixture_intent(Pid, Intent) ->
    Pid ! {pubsub_memberships, {sync_owner, self(), Intent}},
    fixture_state_barrier(Pid).

fixture_state_barrier(Pid) ->
    Snapshot = queue_fixture_state(Pid),
    try receive_fixture_state(Snapshot), ok
    after erlang:unalias(Snapshot)
    end.

assert_fixture_topics(Pid, Owner, Expected) ->
    {Owners, _} = fixture_memberships(sys:get_state(Pid, 1000)),
    {ok, {owner, Owner, _, Topics, {some, _Intent}}} =
        'gleam@dict':get(Owners, Owner),
    Sorted = lists:sort(Expected),
    Sorted = lists:sort('gleam@set':to_list(Topics)),
    ok.

assert_fixture_handle(Pid, Intent) ->
    {Owners, _} = fixture_memberships(sys:get_state(Pid, 1000)),
    Owner = self(),
    {ok, {owner, Owner, _, _, {some, Intent}}} = 'gleam@dict':get(Owners, Owner),
    ok.

%% Run from an isolated caller, with a fresh scope atom. These fixtures own
%% their standalone registry and fake scope; no supervised scope is replaced.
owner_down_prunes_pending_leaves(Scope) ->
    with_pending_fixture(Scope, fun(Registry, RegistryPid, FakePg) ->
        Owner = spawn_link(fun owner_loop/0),
        try
            join_fixture_topics(Registry, Owner),
            {Owners, _} = fixture_memberships(sys:get_state(RegistryPid, 1000)),
            {ok, {owner, Owner, OwnerRef, _, _}} = 'gleam@dict':get(Owners, Owner),
            Token = make_ref(),
            configure_fixture_pg(FakePg, {hold_leave, self(), Token}),
            RegistryPid ! {pubsub_memberships,
                {leave, <<"room:pending">>, Owner, none}},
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
        {IntentTable, _, _} = Intent,
        try
            lists:foreach(fun(Owner) -> join_fixture_topics(Registry, Owner) end,
                [First, Other, Detached]),
            {OriginalOwners, _} =
                fixture_memberships(sys:get_state(RegistryPid, 1000)),
            {ok, {owner, First, StaleRef, _, _}} =
                'gleam@dict':get(OriginalOwners, First),
            lists:foreach(fun(Topic) ->
                {ok, nil} = 'beryl@pubsub_membership':leave(Registry, Topic, First)
            end, [<<"room:pending">>, <<"room:keep">>]),
            join_fixture_topics(Registry, First),
            {Owners, _} = fixture_memberships(sys:get_state(RegistryPid, 1000)),
            {ok, {owner, First, FirstRef, _, _}} = 'gleam@dict':get(Owners, First),
            true = FirstRef =/= StaleRef,
            {ok, {owner, Detached, DetachedRef, _, _}} =
                'gleam@dict':get(Owners, Detached),
            configure_fixture_pg(FakePg, fail_leaves),
            true = erlang:suspend_process(RegistryPid),
            Snapshots = try
                %% All operations and snapshots precede every recovery timer
                %% they can create, regardless of scheduler delays.
                lists:foreach(fun(Owner) ->
                    RegistryPid ! {pubsub_memberships,
                        {leave, <<"room:pending">>, Owner, none}}
                end, [First, Other, Detached]),
                Before = queue_fixture_state(RegistryPid),
                RegistryPid ! {'DOWN', StaleRef, process, First, normal},
                RegistryPid ! {'DOWN', FirstRef, process, Other, normal},
                Stale = queue_fixture_state(RegistryPid),
                RegistryPid ! {pubsub_memberships, {sync_owner, Detached, Intent}},
                Empty = queue_fixture_state(RegistryPid),
                %% A demonitor'ed owner is not an existing matching owner.
                RegistryPid ! {'DOWN', DetachedRef, process, Detached, normal},
                %% Nor may another empty sync recreate an untracked owner.
                RegistryPid ! {pubsub_memberships, {sync_owner, Detached, Intent}},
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
            ets:delete(IntentTable),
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
                RegistryPid ! {pubsub_memberships,
                    {leave, <<"room:pending">>, Owner, none}},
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
            gen_server:reply(From, ok),
            fixture_pg(Mode);
        {'$gen_call', From, {leave_local, _Topic, _Owner}} ->
            case Mode of
                success -> gen_server:reply(From, ok);
                fail_leaves -> fail_fixture_pg_call(From);
                {hold_leave, Caller, Token} ->
                    Caller ! {Token, self(), leave_blocked},
                    receive {Token, fail_leave} -> fail_fixture_pg_call(From)
                    after 5000 -> error(fake_pg_leave_release_timed_out)
                    end;
                {hold_leave_success, Caller, Token} ->
                    Caller ! {Token, self(), leave_blocked},
                    receive {Token, succeed_leave} ->
                        gen_server:reply(From, ok)
                    after 5000 -> error(fake_pg_leave_release_timed_out)
                    end
            end,
            Next = case Mode of
                {hold_leave_success, _, _} -> success;
                _ -> Mode
            end,
            fixture_pg(Next)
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
    lists:sum([ets:info(Table, size) || Table <- ets:all(),
        ets:info(Table, name) =:= beryl_pubsub_ffi,
        ets:info(Table, owner) =:= Owner]).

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
