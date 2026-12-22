-module(beryl_presence_distributed_test).
-include_lib("eunit/include/eunit.hrl").
-export([start_replica/3, view/1, sync_round/1, kill_replica/1,
         begin_outage/1, end_outage/1, diff_history/1,
         retained/1, replica/1, crdt/1, request_round/1, pending_request/2,
         start_reply_gate/1, held_reply_count/1, release_replies/1,
         start_lagging_replica/2, start_held_replica/2, legacy_snapshot/1,
         start_subscriber/1, broadcast_matrix/1, detailed_view/1,
         detailed_diffs/1, start_supervised_replica/3]).

-define(TOPIC, <<"room:distributed">>).
-define(SYNC_TOPIC, <<"beryl:presence:sync">>).
-define(SCOPE, <<"beryl_presence_distributed_test">>).
-define(SOCKET_SCOPE, <<"beryl_presence_socket_frames_test">>).
-define(PUBSUB_SCOPE, <<"beryl_distributed_pubsub">>).
-define(ISOLATED_SCOPE, <<"beryl_distributed_isolated">>).
-define(TABLE_LOSS_SCOPE, <<"beryl_presence_read_table_loss_test">>).

remote_sync_read_table_loss_restarts_presence_test_() ->
    {timeout, 30, fun() ->
        with_read_table_loss_pair(fun(Source, Receiver) ->
            {OldTable, StaleReply} = with_read_table_loss(Source, Receiver, fun() ->
                {ok, _} = local_track(Source, <<"extra">>),
                %% No periodic ticks: only this requested snapshot can merge
                %% the extra entry into the receiver's now-missing table.
                held_snapshot_round(Source, Receiver)
            end),
            Restarted = await_read_table_rebuild(Receiver, OldTable),
            await_local_view(Restarted, [<<"initial">>, <<"fault">>, <<"extra">>]),
            assert_stale_snapshot_ignored(Restarted, StaleReply),
            {ok, _} = local_track(Restarted, <<"rebuilt">>),
            await_local_view(Restarted,
                [<<"initial">>, <<"fault">>, <<"extra">>, <<"rebuilt">>])
        end)
    end}.

replica_down_read_table_loss_restarts_presence_test_() ->
    {timeout, 30, fun() ->
        with_read_table_loss_pair(fun(Source, Receiver) ->
            %% Save an authentic, correlated snapshot before its owner dies.
            StaleReply = held_snapshot_round(Source, Receiver),
            await_snapshot_settled(Source, Receiver),
            {OldTable, nil} = with_read_table_loss(Source, Receiver, fun() ->
                kill_replica(Source)
            end),
            Restarted = await_read_table_rebuild(Receiver, OldTable),
            await_local_view(Restarted, []),
            assert_stale_snapshot_ignored(Restarted, StaleReply),
            {ok, _} = local_track(Restarted, <<"rebuilt">>),
            await_local_view(Restarted, [<<"rebuilt">>])
        end)
    end}.

with_read_table_loss_pair(Run) ->
    Source = start_replica(?TABLE_LOSS_SCOPE, <<"source">>, 0),
    try
        await(source_initial_round, fun() -> sync_round(Source) > 0 end),
        {ok, _} = local_track(Source, <<"initial">>),
        %% Only this fixture's callback consumes the public one-shot control
        %% request. No actor system-message support or production hook is needed.
        Control = ets:new(?MODULE, [set, public]),
        try
            Receiver0 = start_supervised_replica(
                ?TABLE_LOSS_SCOPE, <<"receiver">>, 0,
                fun(Config, Collector) ->
                    'beryl@presence':with_on_diff(Config, fun(Diff) ->
                        read_table_loss_callback(Collector, Control, Diff)
                    end)
                end),
            Receiver = Receiver0#{fault_control => Control},
            try
                await_local_view(Receiver, [<<"initial">>]),
                await_snapshot_settled(Source, Receiver),
                ?assertEqual(#{joins => [<<"initial">>], leaves => []},
                    diff_history(Receiver)),
                Run(Source, Receiver)
            after
                try
                    ok = gen_server:stop(maps:get(supervisor, Receiver), shutdown, 5000)
                after
                    stop_read_table_loss_process(maps:get(collector, Receiver))
                end
            end
        after
            true = ets:delete(Control)
        end
    after
        try
            stop_read_table_loss_process(maps:get(pid, Source))
        after
            stop_read_table_loss_process(maps:get(collector, Source))
        end
    end.

read_table_loss_callback(Collector, Control, Diff) ->
    Ref = make_ref(),
    Collector ! {presence_diff, Diff, self(), Ref},
    receive {Ref, diff_recorded} -> ok
    after 5000 -> error(diff_recording_timeout)
    end,
    case ets:take(Control, delete_read_table) of
        [] -> nil;
        [{delete_read_table, Table, Caller, FaultRef}] ->
            %% A preparatory remote join leaves the table absent before the
            %% sync or DOWN under test. Older callback ordering also makes
            %% this preparatory merge fail; neither path is a local mutation.
            local_node = 'beryl@presence':diff_scope(Diff),
            [<<"fault">>] = diff_keys([Diff], diff_joins),
            [] = diff_keys([Diff], diff_leaves),
            Owner = self(),
            Owner = ets:info(Table, owner),
            true = ets:delete(Table),
            Caller ! {FaultRef, table_deleted},
            nil
    end.

local_track(Instance, Key) ->
    'beryl@presence':track(handle(Instance), ?TOPIC, Key, Key, 'gleam@json':null()).

await_local_view(Instance, Keys) ->
    Entries = lists:sort([{Key, Key} || Key <- Keys]),
    Expected = #{entries => Entries, count => length(Keys), crdt => Entries},
    await({local_presence_view, Keys}, fun() -> view(Instance) =:= Expected end).

await_snapshot_settled(Source, Receiver) ->
    await(snapshot_requests_settled, fun() ->
        lists:all(fun(#{pid := Pid}) ->
            {some, Sync} = element(6, sys:get_state(Pid)),
            map_size(element(3, Sync)) =:= 0
        end, [Source, Receiver])
    end).

held_snapshot_round(#{pid := SourcePid} = Source, Receiver) ->
    %% Suspend only the snapshot owner, not distribution or pg. The explicit
    %% receiver round records a request before the source is allowed to reply.
    ok = sys:suspend(SourcePid),
    try
        nil = request_round(Receiver),
        {some, Sync} = element(6, sys:get_state(maps:get(pid, Receiver))),
        Pending = maps:get(SourcePid, element(3, Sync)),
        {sync_reply, element(2, Pending), SourcePid,
            beryl_presence_state_ffi:owner_snapshot(crdt(Source))}
    after
        ok = sys:resume(SourcePid)
    end.

with_read_table_loss(Source, #{pid := Pid, supervisor := Supervisor,
        collector := Collector, fault_control := Control} = Receiver, Trigger) ->
    %% Keep the supervisor from retrying until the original actor's callback
    %% history is fenced. This separates failed publication from valid repair.
    ok = sys:suspend(Supervisor),
    try
        %% GetState is supported by gleam_otp; ReplaceState is not. Instead,
        %% arm the fixture callback, which executes in the ETS owner's context.
        Table = element(12, sys:get_state(Pid)),
        TableId = ets:whereis(Table),
        ?assertNotEqual(undefined, TableId),
        FaultRef = make_ref(),
        true = ets:insert(Control, {delete_read_table, Table, self(), FaultRef}),
        {ok, _} = local_track(Source, <<"fault">>),
        nil = request_round(Receiver),
        receive {FaultRef, table_deleted} -> ok
        after 5000 -> error(read_table_deletion_timeout)
        end,
        await_snapshot_settled(Source, Receiver),
        ?assertEqual(undefined, ets:info(Table)),
        %% Fence the preparatory callback before recording history for the
        %% subsequent failed publication.
        History = read_table_loss_history(Receiver),
        Ref = make_ref(),
        Collector ! {watch_replica, Pid, self(), Ref},
        receive {Ref, watching} -> ok
        after 5000 -> error(replica_watch_timeout)
        end,
        Result = Trigger(),
        receive {Ref, replica_stopped, Pid} -> ok
        after 5000 -> error({presence_did_not_stop_after_table_loss, Pid})
        end,
        ?assertNot(is_process_alive(Pid)),
        %% Neither the failed merge nor the failed replica removal may emit a
        %% callback. Check before resuming the supervisor (and any valid retry).
        ?assertEqual(History, collected_diffs(Collector)),
        {{Table, TableId}, Result}
    after
        ok = sys:resume(Supervisor)
    end.

await_read_table_rebuild(#{pid := OldPid} = Receiver, {OldTable, OldTableId}) ->
    Subject = 'beryl@presence':subject(handle(Receiver)),
    await(presence_read_table_restarted, fun() ->
        case 'gleam@erlang@process':subject_owner(Subject) of
            {ok, Pid} when Pid =/= OldPid -> is_process_alive(Pid);
            _ -> false
        end
    end),
    {ok, NewPid} = 'gleam@erlang@process':subject_owner(Subject),
    NewTable = element(12, sys:get_state(NewPid)),
    %% The stable name is reused, but the ETS table identity must be new.
    ?assertEqual(OldTable, NewTable),
    ?assertNotEqual(OldTableId, ets:whereis(NewTable)),
    ?assertEqual(NewPid, ets:info(NewTable, owner)),
    %% Preserve the original name-backed handle; only private inspection needs
    %% the replacement PID. Public list/count/track must resolve it themselves.
    Receiver#{pid := NewPid}.

assert_stale_snapshot_ignored(Receiver, StaleReply) ->
    Before = view(Receiver),
    History = read_table_loss_history(Receiver),
    'gleam@erlang@process':send('beryl@presence':subject(handle(Receiver)),
        {remote_snapshot, StaleReply}),
    After = read_table_loss_history(Receiver),
    ?assertEqual(Before, view(Receiver)),
    ?assertEqual(History, After).

read_table_loss_history(#{pid := Pid, collector := Collector}) ->
    %% Every fixture callback waits for the collector's acknowledgement.
    %% Therefore this supported actor barrier also fences callback collection.
    _ = sys:get_state(Pid),
    collected_diffs(Collector).

stop_read_table_loss_process(Pid) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Monitor, process, Pid, _Reason} -> ok
    after 5000 -> error({fixture_did_not_stop, Pid})
    end.

foreign_handles_do_not_resolve_local_namesakes_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Foreign = call(A, foreign_handle_test, start_fixture, []),
            Local = call(B, foreign_handle_test, start_fixture, []),
            %% Assertions run in Gleam, including every public error match
            %% and the PubSub query that formerly raised badarg.
            nil = call(B, foreign_handle_test, reject_foreign, [Foreign, Local]),
            nil = call(A, foreign_handle_test, assert_unchanged, [Foreign]),
            nil = call(B, foreign_handle_test, assert_unchanged, [Local])
        end)
    end}.

pubsub_wire_scope_and_sender_exclusion_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Local = call(A, ?MODULE, start_subscriber, [[?PUBSUB_SCOPE]]),
            Remote = call(B, ?MODULE, start_subscriber, [[?PUBSUB_SCOPE]]),
            Both = call(B, ?MODULE, start_subscriber,
                [[?PUBSUB_SCOPE, ?ISOLATED_SCOPE]]),
            Isolated = call(B, ?MODULE, start_subscriber, [[?ISOLATED_SCOPE]]),
            lists:foreach(fun({Scope, Count}) ->
                PubSub = presence_pubsub(A, Scope),
                await({pubsub_members, element(2, A), Scope}, fun() ->
                    call(A, 'beryl@pubsub', subscriber_count, [PubSub, ?TOPIC])
                        =:= {ok, Count}
                end)
            end, [{?PUBSUB_SCOPE, 3}, {?ISOLATED_SCOPE, 2}]),
            %% The broadcast worker sends barriers over the same distribution
            %% channel as the messages. Negative assertions need no sleep.
            Histories = call(A, ?MODULE, broadcast_matrix,
                [[Local, Remote, Both, Isolated]]),
            Scope = binary_to_atom(?PUBSUB_SCOPE, utf8),
            Other = binary_to_atom(?ISOLATED_SCOPE, utf8),
            Payload = #{<<"body">> => <<"across-nodes">>, <<"version">> => 1},
            System = {Scope, ?TOPIC, <<"system">>, Payload, system},
            FromRemote = {Scope, ?TOPIC, <<"remote-excluded">>, Payload,
                {from_pid, Remote}},
            FromLocal = {Scope, ?TOPIC, <<"local-excluded">>, Payload,
                {from_pid, Local}},
            IsolatedMessage = {Other, ?TOPIC, <<"isolated">>,
                {different, payload}, system},
            ?assertEqual([System, FromRemote], maps:get(Local, Histories)),
            ?assertEqual([System, FromLocal], maps:get(Remote, Histories)),
            ?assertEqual([System, FromRemote, FromLocal, IsolatedMessage],
                maps:get(Both, Histories)),
            ?assertEqual([IsolatedMessage], maps:get(Isolated, Histories))
        end)
    end}.

independent_mutations_update_and_untrack_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            Source = start(A, <<"source">>, 30),
            Receiver = start(B, <<"receiver">>, 30),
            %% Both actors mutate while isolated, before pg can propagate.
            {ok, RefA} = track(A, Source, <<"entry-a">>),
            {ok, RefB} = track(B, Receiver, <<"entry-b">>),
            EntryA = {<<"entry-a">>, <<"entry-a">>, null},
            EntryB = {<<"entry-b">>, <<"entry-b">>, null},
            connect(A, B),
            lists:foreach(fun({Peer, Instance}) ->
                await_details(Peer, Instance, [EntryA, EntryB]),
                await_detailed_diffs(Peer, Instance, [EntryA, EntryB], [])
            end, [{A, Source}, {B, Receiver}]),
            Meta = 'gleam@json':object([
                {<<"status">>, 'gleam@json':string(<<"updated">>)}]),
            {ok, NewRef} = presence_call(A, update, [handle(Source), RefA, Meta]),
            Updated = {<<"entry-a">>, <<"entry-a">>,
                #{<<"status">> => <<"updated">>, <<"phx_ref">> => NewRef}},
            lists:foreach(fun({Peer, Instance}) ->
                await_details(Peer, Instance, [Updated, EntryB]),
                await_detailed_diffs(Peer, Instance,
                    [EntryA, EntryB, Updated], [EntryA])
            end, [{A, Source}, {B, Receiver}]),
            {ok, nil} = presence_call(B, untrack, [handle(Receiver), RefB]),
            lists:foreach(fun({Peer, Instance}) ->
                await_details(Peer, Instance, [Updated]),
                await_detailed_diffs(Peer, Instance,
                    [EntryA, EntryB, Updated], [EntryA, EntryB])
            end, [{A, Source}, {B, Receiver}])
        end)
    end}.

empty_node_restart_repairs_without_track_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([{Controller, Node} = A, B]) ->
            connect(A, B),
            Source = start(A, <<"source">>, 30),
            Receiver = start(B, <<"receiver">>, 30),
            {ok, _} = track(A, Source, <<"old-node-entry">>),
            {ok, _} = track(B, Receiver, <<"survivor">>),
            await_view(B, Receiver, [<<"old-node-entry">>, <<"survivor">>]),
            OldReplica = call(A, ?MODULE, replica, [Source]),
            ok = peer:stop(Controller),
            await_view(B, Receiver, [<<"survivor">>]),
            [Name, _Host] = string:split(atom_to_list(Node), "@"),
            with_peer(Name, fun(Restarted) ->
                ?assertEqual(Node, element(2, Restarted)),
                Empty = start(Restarted, <<"source">>, 30),
                ?assertNotEqual(OldReplica, call(Restarted, ?MODULE, replica, [Empty])),
                connect(Restarted, B),
                await_view(Restarted, Empty, [<<"survivor">>]),
                await_view(B, Receiver, [<<"survivor">>]),
                await({empty_replacement_pruned, element(2, B)}, fun() ->
                    #{entry_replicas := Replicas} =
                        call(B, ?MODULE, retained, [Receiver]),
                    not lists:member(OldReplica, Replicas)
                end)
            end)
        end)
    end}.

presence_scope_outage_diffs_stay_on_observing_node_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = start_socket_replica(A, <<"source">>),
            Receiver = start_socket_replica(B, <<"receiver">>),
            OtherLocal = call(B, presence_socket_test_helper, start_client, [?SOCKET_SCOPE]),
            ClientA = maps:get(client, Source),
            ClientB = maps:get(client, Receiver),
            Clients = [{A, ClientA}, {B, ClientB}, {B, OtherLocal}],
            lists:foreach(fun({Peer, Client}) -> await_client(Peer, Client) end, Clients),
            lists:foreach(fun(Peer) ->
                Config = call(Peer, 'beryl@pubsub', config_with_scope, [?SOCKET_SCOPE]),
                {ok, PubSub} = call(Peer, 'beryl@pubsub', start, [Config]),
                await({socket_members, element(2, Peer)}, fun() ->
                    call(Peer, 'beryl@pubsub', subscriber_count, [PubSub, ?TOPIC]) =:= {ok, 3}
                end)
            end, [A, B]),
            Ref = track_socket_presence(A, Source, <<"healthy-a">>),
            await_view(B, Receiver, [<<"healthy-a">>]),
            lists:foreach(fun({Peer, Client}) ->
                await_frame_barrier(Peer, Client, <<"receiver">>, <<"joins">>,
                    <<"healthy-a">>, Ref, 1)
            end, Clients),
            OriginalJoins = length(diff_frames(client_frames(A, ClientA),
                <<"joins">>, <<"healthy-a">>, Ref)),
            Outage = call(B, ?MODULE, begin_outage, [?SCOPE]),
            try
                await_members(A, 1),
                await_view(B, Receiver, []),
                lists:foreach(fun({Peer, Client}) ->
                    await_frame_barrier(Peer, Client, <<"receiver">>, <<"leaves">>,
                        <<"healthy-a">>, Ref, 1)
                end, Clients),
                %% The healthy source still owns this entry. A receiver's
                %% local pg outage must not send its clients a false leave.
                await_view(A, Source, [<<"healthy-a">>]),
                ?assertEqual([], diff_frames(client_frames(A, ClientA),
                    <<"leaves">>, <<"healthy-a">>, Ref)),
                lists:foreach(fun(Client) ->
                    ?assertEqual(1, length(diff_frames(client_frames(B, Client),
                        <<"leaves">>, <<"healthy-a">>, Ref)))
                end, [ClientB, OtherLocal]),
                %% Application diffs must still cross the healthy socket
                %% PubSub scope while presence replication on B is unavailable.
                NormalRef = track_socket_presence(A, Source, <<"normal">>),
                lists:foreach(fun({Peer, Client}) ->
                    await_frame_barrier(Peer, Client, <<"source">>, <<"joins">>,
                        <<"normal">>, NormalRef, 1),
                    ?assertEqual(1, length(diff_frames(client_frames(Peer, Client),
                        <<"joins">>, <<"normal">>, NormalRef)))
                end, Clients),
                await_view(B, Receiver, []),
                {ok, nil} = presence_call(A, untrack, [handle(Source), NormalRef]),
                lists:foreach(fun({Peer, Client}) ->
                    await_frame_barrier(Peer, Client, <<"source">>, <<"leaves">>,
                        <<"normal">>, NormalRef, 1),
                    ?assertEqual(1, length(diff_frames(client_frames(Peer, Client),
                        <<"leaves">>, <<"normal">>, NormalRef)))
                end, Clients)
            after
                nil = call(B, ?MODULE, end_outage, [Outage])
            end,
            await_view(B, Receiver, [<<"healthy-a">>]),
            lists:foreach(fun({Peer, Client}) ->
                await_frame_barrier(Peer, Client, <<"receiver">>, <<"joins">>,
                    <<"healthy-a">>, Ref, 2)
            end, Clients),
            ?assertEqual(OriginalJoins, length(diff_frames(client_frames(A, ClientA),
                <<"joins">>, <<"healthy-a">>, Ref))),
            ?assertEqual([], diff_frames(client_frames(A, ClientA),
                <<"leaves">>, <<"healthy-a">>, Ref))
        end)
    end}.

late_joiner_gets_quiet_snapshot_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = start(A, <<"source">>, 30),
            {ok, _} = track(A, Source, <<"before-join">>),
            await_round(A, Source),
            await_members(B, 1),
            %% No periodic timer on the newcomer: this must use its initial
            %% exchange, not a new application mutation or its next tick.
            Late = start(B, <<"late">>, 0),
            await_view(B, Late, [<<"before-join">>])
        end)
    end}.

quiet_partition_repair_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = start(A, <<"source">>, 30),
            Receiver = start(B, <<"receiver">>, 30),
            {ok, OldRef} = track(A, Source, <<"before-partition">>),
            await_view(B, Receiver, [<<"before-partition">>]),
            disconnect(A, B),
            {ok, nil} = presence_call(A, untrack, [handle(Source), OldRef]),
            {ok, _} = track(A, Source, <<"during-partition">>),
            await_round(A, Source),
            ?assertEqual([], call(A, erlang, nodes, [])),
            ?assertEqual([], call(B, erlang, nodes, [])),
            connect(A, B),
            await_members(A, 2),
            await_members(B, 2),
            await_view(A, Source, [<<"during-partition">>]),
            await_view(B, Receiver, [<<"during-partition">>])
        end)
    end}.

quiet_pg_recovery_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = start(A, <<"source">>, 30),
            Receiver = start(B, <<"receiver">>, 30),
            {ok, OldRef} = track(A, Source, <<"before-outage">>),
            await_view(B, Receiver, [<<"before-outage">>]),
            Outage = call(A, ?MODULE, begin_outage, [?SCOPE]),
            try
                await_members(B, 1),
                await_round(B, Receiver),
                {ok, nil} = presence_call(A, untrack, [handle(Source), OldRef]),
                {ok, _} = track(A, Source, <<"during-outage">>),
                await_round(A, Source),
                #{entries := BeforeRecovery} = call(B, ?MODULE, view, [Receiver]),
                ?assertNot(lists:member(
                    {<<"during-outage">>, <<"during-outage">>}, BeforeRecovery))
            after
                nil = call(A, ?MODULE, end_outage, [Outage])
            end,
            await_members(A, 2),
            await_members(B, 2),
            await_view(B, Receiver, [<<"during-outage">>])
        end)
    end}.

registry_replacement_recovers_supervised_presence_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = call(A, ?MODULE, start_supervised_replica,
                [?SCOPE, <<"source">>, 30]),
            Receiver = start(B, <<"receiver">>, 30),
            Supervisor = maps:get(supervisor, Source),
            OldPid = maps:get(pid, Source),
            OldPubSub = presence_pubsub(A),
            Scope = binary_to_existing_atom(?SCOPE, utf8),
            {ok, Registry} = call(A, beryl_pubsub_ffi, start_pg_scope, [Scope]),
            OldRegistry = call(A, 'beryl@pubsub_membership', pid, [Registry]),
            {ok, OldRef} = track(A, Source, <<"before-restart">>),
            {ok, _} = track(B, Receiver, <<"survivor">>),
            await_view(A, Source, [<<"before-restart">>, <<"survivor">>]),
            await_view(B, Receiver, [<<"before-restart">>, <<"survivor">>]),

            %% Replace the registry, not merely pg. Captured PubSub handles
            %% cannot adopt this new registry; the child must start afresh
            %% from the scope config in its original application supervisor.
            nil = call(A, beryl_pubsub_test_ffi, kill_registry, [Scope]),
            Subject = presence_call(A, subject, [handle(Source)]),
            await({presence_restarted, element(2, A)}, fun() ->
                case call(A, 'gleam@erlang@process', subject_owner, [Subject]) of
                    {ok, Pid} when Pid =/= OldPid ->
                        call(A, erlang, is_process_alive, [Pid]);
                    _ -> false
                end
            end),
            {ok, NewPid} = call(A, 'gleam@erlang@process', subject_owner, [Subject]),
            %% Keep the original name-backed handle, refreshing only the PID
            %% used by the private CRDT inspection helpers.
            Restarted = Source#{pid := NewPid},
            ?assertNot(call(A, erlang, is_process_alive, [OldPid])),
            ?assert(call(A, erlang, is_process_alive, [Supervisor])),
            [{_, NewPid, worker, _}] =
                call(A, supervisor, which_children, [Supervisor]),
            {ok, NewRegistry} = call(A, beryl_pubsub_ffi, start_pg_scope, [Scope]),
            ?assertNotEqual(OldRegistry,
                call(A, 'beryl@pubsub_membership', pid, [NewRegistry])),
            ?assertNot(call(A, erlang, is_process_alive, [OldRegistry])),
            Unavailable = {error, {membership_call_failed, call_unavailable}},
            ?assertEqual(Unavailable,
                call(A, 'beryl@pubsub', subscribers, [OldPubSub, ?SYNC_TOPIC])),
            await_members(A, 2),
            await_members(B, 2),
            await_view(A, Restarted, [<<"survivor">>]),
            await_view(B, Receiver, [<<"survivor">>]),
            %% A pre-restart ref is gone, but untrack remains idempotent.
            {ok, nil} = presence_call(A, untrack, [handle(Source), OldRef]),
            {ok, RefA} = track(A, Source, <<"after-a">>),
            {ok, RefB} = track(B, Receiver, <<"after-b">>),
            lists:foreach(fun({Peer, Instance}) ->
                await_view(Peer, Instance,
                    [<<"after-a">>, <<"after-b">>, <<"survivor">>])
            end, [{A, Restarted}, {B, Receiver}]),
            {ok, nil} = presence_call(A, untrack, [handle(Source), RefA]),
            {ok, nil} = presence_call(B, untrack, [handle(Receiver), RefB]),
            await_view(A, Restarted, [<<"survivor">>]),
            await_view(B, Receiver, [<<"survivor">>]),
            ?assertEqual(Unavailable,
                call(A, 'beryl@pubsub', subscriber_count, [OldPubSub, ?SYNC_TOPIC])),
            ?assert(call(A, erlang, is_process_alive, [Supervisor]))
        end)
    end}.

empty_restart_repairs_without_track_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = start(A, <<"source">>, 30),
            Receiver = start(B, <<"receiver">>, 30),
            {ok, _} = track(A, Source, <<"source-entry">>),
            {ok, _} = track(B, Receiver, <<"receiver-entry">>),
            await_view(A, Source, [<<"receiver-entry">>, <<"source-entry">>]),
            nil = call(A, ?MODULE, kill_replica, [Source]),
            Restarted = start(A, <<"source">>, 30),
            await_view(A, Restarted, [<<"receiver-entry">>]),
            await_view(B, Receiver, [<<"receiver-entry">>])
        end)
    end}.

actor_failure_hides_only_its_entries_test_() ->
    {timeout, 30, fun() ->
        with_peers(3, fun([A, B, C]) ->
            connect(A, B),
            connect(A, C),
            connect(B, C),
            Source = start(A, <<"source">>, 30),
            Healthy = start(C, <<"healthy">>, 30),
            %% Equal non-object metas still represent two independent refs.
            {ok, _} = track(A, Source, <<"gone">>),
            {ok, _} = track(A, Source, <<"gone">>),
            {ok, _} = track(C, Healthy, <<"healthy">>),
            await_members(B, 2),
            Receiver = start(B, <<"receiver">>, 0),
            {ok, _} = track(B, Receiver, <<"local">>),
            await_view(B, Receiver,
                [<<"gone">>, <<"gone">>, <<"healthy">>, <<"local">>]),
            SourceReplica = call(A, ?MODULE, replica, [Source]),
            nil = call(A, ?MODULE, kill_replica, [Source]),
            await_view(B, Receiver, [<<"healthy">>, <<"local">>]),
            await_diff(B, Receiver, leaves, [<<"gone">>, <<"gone">>]),
            #{clocks := Clocks, entries := 4} =
                call(B, ?MODULE, retained, [Receiver]),
            ?assert(maps:is_key(SourceReplica, Clocks)),
            {ok, _} = track(B, Receiver, <<"after-departure">>),
            lists:foreach(fun({Peer, Instance}) ->
                await_view(Peer, Instance,
                    [<<"after-departure">>, <<"healthy">>, <<"local">>])
            end, [{B, Receiver}, {C, Healthy}])
        end)
    end}.

node_failure_emits_remote_leaves_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([{Controller, _Node} = A, B]) ->
            connect(A, B),
            Source = start(A, <<"source">>, 30),
            Receiver = start(B, <<"receiver">>, 0),
            {ok, _} = track(A, Source, <<"gone">>),
            {ok, _} = track(B, Receiver, <<"local">>),
            await_view(B, Receiver, [<<"gone">>, <<"local">>]),
            ok = peer:cast(Controller, erlang, halt, []),
            await_view(B, Receiver, [<<"local">>]),
            await_diff(B, Receiver, leaves, [<<"gone">>]),
            await_members(B, 1)
        end)
    end}.

partition_retains_history_and_rejoins_current_state_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = start(A, <<"source">>, 30),
            Receiver = start(B, <<"receiver">>, 30),
            {ok, OldRef} = track(A, Source, <<"before-partition">>),
            {ok, _} = track(B, Receiver, <<"local">>),
            await_view(B, Receiver, [<<"before-partition">>, <<"local">>]),
            SourceReplica = call(A, ?MODULE, replica, [Source]),
            #{clocks := Before} = call(B, ?MODULE, retained, [Receiver]),
            disconnect(A, B),
            await_view(B, Receiver, [<<"local">>]),
            await_diff(B, Receiver, leaves, [<<"before-partition">>]),
            #{clocks := During, entries := 2} =
                call(B, ?MODULE, retained, [Receiver]),
            ?assertEqual(maps:get(SourceReplica, Before),
                         maps:get(SourceReplica, During)),
            {ok, nil} = presence_call(A, untrack, [handle(Source), OldRef]),
            {ok, _} = track(A, Source, <<"after-partition">>),
            connect(A, B),
            await_view(B, Receiver, [<<"after-partition">>, <<"local">>]),
            await_diff(B, Receiver, joins,
                [<<"after-partition">>, <<"before-partition">>, <<"local">>]),
            %% Removing a hidden entry must not emit a second leave; the
            %% reconnect must not first publish the retained, obsolete meta.
            await_diff(B, Receiver, leaves, [<<"before-partition">>]),
            ?assertEqual(SourceReplica, call(A, ?MODULE, replica, [Source]))
        end)
    end}.

unconfirmed_request_retired_on_membership_loss_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            {Unconfirmed, PendingOnly, Gate} = held_request(A, B),
            UnconfirmedPid = maps:get(pid, Unconfirmed),
            nil = call(A, ?MODULE, kill_replica, [Unconfirmed]),
            await_members(B, 1),
            %% With broadcasts disabled, only retirement reconciliation
            %% can revoke the request while the reply is still held.
            await({pending_request_retirement, element(2, B)}, fun() ->
                not call(B, ?MODULE, pending_request, [PendingOnly, UnconfirmedPid])
            end),
            nil = call(B, ?MODULE, release_replies, [Gate]),
            await_view(B, PendingOnly, []),
            ?assertEqual(#{joins => [], leaves => []},
                call(B, ?MODULE, diff_history, [PendingOnly]))
        end)
    end}.

old_inflight_reply_cannot_evict_replacement_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            {Old, _New, Receiver, Proxy, _CurrentRef} = held_predecessor(A, B),
            %% Keep Old in membership so the reply exercises round ordering,
            %% not cancellation by a retirement tick.
            ?assert(call(B, ?MODULE, pending_request, [Receiver, maps:get(pid, Old)])),
            nil = call(B, ?MODULE, release_replies, [Proxy]),
            ?assertNot(call(B, ?MODULE, pending_request,
                [Receiver, maps:get(pid, Old)])),
            nil = call(B, ?MODULE, legacy_snapshot, [Receiver]),
            await_view(B, Receiver, [<<"current">>]),
            await_diff(B, Receiver, joins, [<<"current">>]),
            await_diff(B, Receiver, leaves, [])
        end)
    end}.

lagging_peer_cannot_restore_retired_history_test_() ->
    {timeout, 30, fun() ->
        with_peers(3, fun([A, B, C]) ->
            connect(A, B),
            Old = start(A, <<"source">>, 0),
            Receiver = start(B, <<"receiver">>, 30),
            {ok, _} = track(A, Old, <<"old">>),
            await_view(B, Receiver, [<<"old">>]),
            OldState = call(A, ?MODULE, crdt, [Old]),
            OldReplica = call(A, ?MODULE, replica, [Old]),
            nil = call(A, ?MODULE, kill_replica, [Old]),
            Current = start(A, <<"source">>, 0),
            {ok, _} = track(A, Current, <<"current">>),
            await_view(B, Receiver, [<<"current">>]),
            #{clocks := Before} = call(B, ?MODULE, retained, [Receiver]),
            %% Retirement keeps the retired incarnation's watermark clock.
            %% That watermark is what rejects a replay of its history.
            ?assert(maps:is_key(OldReplica, Before)),
            %% A third BEAM node speaks the original v2 full-state protocol.
            %% Its valid reply includes a retired replica's values and clocks.
            _LegacyPid = call(C, ?MODULE, start_lagging_replica, [?SCOPE, OldState]),
            connect(B, C),
            await_view(B, Receiver, [<<"current">>, <<"lagging">>]),
            #{clocks := After, entries := 2, entry_replicas := EntryReplicas} =
                call(B, ?MODULE, retained, [Receiver]),
            ?assert(maps:is_key(OldReplica, After)),
            ?assertNot(lists:member(OldReplica, EntryReplicas)),
            await_diff(B, Receiver, leaves, [<<"old">>])
        end)
    end}.

retirement_revokes_old_replies_and_requires_fresh_rejoin_test_() ->
    {timeout, 90, fun() ->
        with_peers(2, fun([A, B]) ->
            {Old, Current, Receiver, Proxy, CurrentRef} = held_predecessor(A, B),
            OldPid = maps:get(pid, Old),
            nil = call(A, ?MODULE, kill_replica, [Old]),
            CurrentPid = maps:get(pid, Current),
            CurrentReplica = call(A, ?MODULE, replica, [Current]),
            StableMeta = 'gleam@json':object([
                {<<"status">>, 'gleam@json':string(<<"untouched">>)}]),
            {ok, StableRef} = presence_call(A, track,
                [handle(Current), ?TOPIC, <<"stable">>, <<"stable">>, StableMeta]),
            Stable = {<<"stable">>, <<"stable">>,
                #{<<"status">> => <<"untouched">>, <<"phx_ref">> => StableRef}},
            Changed = {<<"current">>, <<"current">>, null},
            Local = {<<"local">>, <<"local">>, null},
            Fresh = {<<"after-retention">>, <<"after-retention">>, null},
            nil = call(A, ?MODULE, request_round, [Current]),
            await_details(B, Receiver, [Changed, Stable]),
            await_detailed_diffs(B, Receiver, [Changed, Stable], []),
            {ok, _} = track(B, Receiver, <<"local">>),
            Started = call(B, erlang, monotonic_time, [millisecond]),
            disconnect(A, B),
            await_details(B, Receiver, [Local]),
            #{clocks := Retained, entries := 3} =
                call(B, ?MODULE, retained, [Receiver]),
            ?assert(maps:is_key(CurrentReplica, Retained)),
            {ok, nil} = presence_call(A, untrack, [handle(Current), CurrentRef]),
            {ok, _} = track(A, Current, <<"after-retention">>),
            await_details(A, Current, [Fresh, Stable]),
            %% Exercise the real 60-second policy, including with periodic
            %% requests disabled. No clock rewriting or shortened test TTL.
            await({retirement, element(2, B)}, fun() ->
                #{owners := Owners, entry_replicas := EntryReplicas} =
                    call(B, ?MODULE, retained, [Receiver]),
                Owners =:= 0 andalso not lists:member(CurrentReplica, EntryReplicas)
            end, 70000),
            Elapsed = call(B, erlang, monotonic_time, [millisecond]) - Started,
            ?assert(Elapsed >= 60000),
            #{clocks := Watermarks, entries := 1, owners := 0} =
                call(B, ?MODULE, retained, [Receiver]),
            ?assert(maps:is_key(CurrentReplica, Watermarks)),
            ?assertNot(call(B, ?MODULE, pending_request, [Receiver, OldPid])),
            nil = call(B, ?MODULE, release_replies, [Proxy]),
            await_details(B, Receiver, [Local]),
            await_detailed_diffs(B, Receiver, [Changed, Stable, Local],
                [Changed, Stable]),
            #{clocks := Watermarks} = call(B, ?MODULE, retained, [Receiver]),
            await_details(A, Current, [Fresh, Stable]),
            ?assertEqual([], call(A, erlang, nodes, [])),
            ?assertEqual([], call(B, erlang, nodes, [])),
            connect(A, B),
            await_member(A, maps:get(pid, Receiver)),
            await_member(B, CurrentPid),
            %% Only a fresh owner snapshot may restore compacted entries.
            %% Stable keeps its original ref/meta: no update or re-track.
            nil = call(B, ?MODULE, request_round, [Receiver]),
            nil = call(A, ?MODULE, request_round, [Current]),
            await_details(B, Receiver, [Fresh, Local, Stable]),
            await_detailed_diffs(B, Receiver,
                [Changed, Stable, Local, Fresh, Stable], [Changed, Stable]),
            await_diff(B, Receiver, joins,
                [<<"after-retention">>, <<"current">>, <<"local">>,
                 <<"stable">>, <<"stable">>]),
            await_diff(B, Receiver, leaves, [<<"current">>, <<"stable">>]),
            await_details(A, Current, [Fresh, Local, Stable]),
            ?assert(call(A, erlang, is_process_alive, [CurrentPid])),
            ?assertEqual(CurrentReplica, call(A, ?MODULE, replica, [Current]))
        end)
    end}.

restart_churn_keeps_one_incarnation_per_base_test_() ->
    {timeout, 30, fun() ->
        with_peers(2, fun([A, B]) ->
            connect(A, B),
            Source = start(A, <<"source@slot">>, 0),
            Receiver = start(B, <<"receiver">>, 30),
            {ok, _} = track(A, Source, <<"initial">>),
            await_view(B, Receiver, [<<"initial">>]),
            _Last = lists:foldl(fun(Index, Previous) ->
                nil = call(A, ?MODULE, kill_replica, [Previous]),
                Current = start(A, <<"source@slot">>, 0),
                Key = <<"generation-", (integer_to_binary(Index))/binary>>,
                {ok, _} = track(A, Current, Key),
                await_view(B, Receiver, [Key]),
                #{clocks := Clocks, entries := 1, owners := 1} =
                    call(B, ?MODULE, retained, [Receiver]),
                %% One live incarnation, plus one watermark clock per
                %% retired incarnation. Growth stays bounded by restarts.
                ?assertEqual(Index + 1, map_size(Clocks)),
                Current
            end, Source, lists:seq(1, 8))
        end)
    end}.

held_request(A, B) ->
    %% A protocol peer sends its valid reply into an in-flight gate on B.
    %% The old PID can die before that reply reaches the presence mailbox.
    Receiver = start(B, <<"receiver">>, 0),
    Proxy = call(B, ?MODULE, start_reply_gate, [Receiver]),
    Old = call(A, ?MODULE, start_held_replica, [?SCOPE, Proxy]),
    await({initial_round, element(2, B)}, fun() ->
        call(B, ?MODULE, sync_round, [Receiver]) > 0
    end),
    connect(A, B),
    await_member(A, maps:get(pid, Receiver)),
    await_member(B, maps:get(pid, Old)),
    nil = call(B, ?MODULE, request_round, [Receiver]),
    await({held_old_reply, element(2, B)}, fun() ->
        call(B, ?MODULE, held_reply_count, [Proxy]) > 0
    end),
    ?assert(call(B, ?MODULE, pending_request, [Receiver, maps:get(pid, Old)])),
    {Old, Receiver, Proxy}.

held_predecessor(A, B) ->
    {Old, Receiver, Proxy} = held_request(A, B),
    Current = start(A, <<"source">>, 0),
    {ok, CurrentRef} = track(A, Current, <<"current">>),
    await_member(B, maps:get(pid, Current)),
    nil = call(A, ?MODULE, request_round, [Current]),
    await_view(B, Receiver, [<<"current">>]),
    {Old, Current, Receiver, Proxy, CurrentRef}.

%% The control channel is standard I/O, not distribution. Polling a partitioned
%% peer therefore cannot reconnect the nodes under test. Linked controllers and
%% nested after blocks also clean up nodes when boot or an assertion fails.
with_peers(0, Run) ->
    Run([]);
with_peers(Count, Run) ->
    with_peer(peer:random_name("beryl_presence"), fun(Peer) ->
        with_peers(Count - 1, fun(Peers) -> Run([Peer | Peers]) end)
    end).

with_peer(Name, Run) ->
    Paths = [filename:absname(Path) || Path <- code:get_path()],
    {ok, Controller, Node} = peer:start_link(#{
        name => Name,
        %% Keep local peer discovery independent of machine-hostname routing.
        host => "localhost",
        connection => standard_io,
        peer_down => continue,
        args => ["+S", "2:2", "+A", "1", "-connect_all", "false",
                 "-setcookie", "beryl_presence_distributed_test", "-pa" | Paths]
    }),
    Peer = {Controller, Node},
    try
        _ = presence_pubsub(Peer),
        Run(Peer)
    after
        case is_process_alive(Controller) of
            true -> peer:stop(Controller);
            false -> ok
        end
    end.

call({Controller, _Node}, Module, Function, Arguments) ->
    peer:call(Controller, Module, Function, Arguments).

presence_call(Peer, Function, Arguments) ->
    call(Peer, 'beryl@presence', Function, Arguments).

presence_pubsub(Peer) ->
    presence_pubsub(Peer, ?SCOPE).

presence_pubsub(Peer, Scope) ->
    Config = call(Peer, 'beryl@pubsub', config_with_scope, [Scope]),
    {ok, PubSub} = call(Peer, 'beryl@pubsub', start, [Config]),
    PubSub.

connect(A, {_Controller, Node} = B) ->
    true = call(A, net_kernel, connect_node, [Node]),
    {_OtherController, OtherNode} = A,
    await({connected, Node}, fun() ->
        lists:member(OtherNode, call(B, erlang, nodes, []))
    end).

disconnect(A, {_Controller, Node} = B) ->
    true = call(A, erlang, disconnect_node, [Node]),
    await_members(A, 1),
    await_members(B, 1),
    ?assertEqual([], call(A, erlang, nodes, [])),
    ?assertEqual([], call(B, erlang, nodes, [])).

start(Peer, Replica, Interval) ->
    call(Peer, ?MODULE, start_replica, [?SCOPE, Replica, Interval]).

start_socket_replica(Peer, Replica) ->
    Client = call(Peer, presence_socket_test_helper, start_client, [?SOCKET_SCOPE]),
    {Presence, Pid} = call(Peer, presence_socket_test_helper, start_presence,
        [Client, ?SCOPE, Replica]),
    #{handle => Presence, pid => Pid, client => Client}.

track_socket_presence(Peer, Instance, Key) ->
    {ok, Ref} = presence_call(Peer, track,
        [handle(Instance), ?TOPIC, Key, Key, 'gleam@json':object([])]),
    Ref.

client_frames(Peer, Client) ->
    [json:decode(Frame) || Frame <-
        call(Peer, presence_socket_test_helper, frames, [Client])].

await_client(Peer, Client) ->
    await({socket_join, element(2, Peer)}, fun() ->
        lists:any(fun
            ([<<"join">>, <<"join">>, ?TOPIC, <<"phx_reply">>,
              #{<<"status">> := <<"ok">>}]) -> true;
            (_) -> false
        end, client_frames(Peer, Client))
    end).

diff_frames(Frames, Side, Key, Ref) ->
    [Payload || [null, null, ?TOPIC, <<"presence_diff">>, Payload] <- Frames,
        diff_contains_ref(Payload, Side, Key, Ref)].

diff_contains_ref(Payload, Side, Key, Ref) ->
    case maps:find(Key, maps:get(Side, Payload)) of
        {ok, #{<<"metas">> := Metas}} ->
            lists:any(fun(Meta) -> maps:get(<<"phx_ref">>, Meta) =:= Ref end, Metas);
        error -> false
    end.

await_frame_barrier(Peer, Client, Replica, Side, Key, Ref, Count) ->
    await({socket_diff_barrier, element(2, Peer), Replica, Side, Key}, fun() ->
        Markers = [ok ||
            [null, null, ?TOPIC, <<"presence_diff_barrier">>, Marker] <-
                client_frames(Peer, Client),
            maps:get(<<"replica">>, Marker) =:= Replica,
            diff_contains_ref(maps:get(<<"diff">>, Marker), Side, Key, Ref)],
        length(Markers) >= Count
    end).

start_replica(Scope, Replica, Interval) ->
    Collector = spawn(fun() -> collect_diffs([]) end),
    Config = replica_config(Scope, Replica, Interval, Collector),
    {ok, Presence} = 'beryl@presence':start(Config),
    {ok, Pid} = 'gleam@erlang@process':subject_owner(
        'beryl@presence':subject(Presence)),
    unlink(Pid),
    #{handle => Presence, pid => Pid, collector => Collector}.

start_supervised_replica(Scope, Replica, Interval) ->
    start_supervised_replica(Scope, Replica, Interval,
        fun(Config, _Collector) -> Config end).

start_supervised_replica(Scope, Replica, Interval, Configure) ->
    Collector = spawn(fun() -> collect_diffs([]) end),
    Config = Configure(replica_config(Scope, Replica, Interval, Collector), Collector),
    {Presence, Spec} = 'beryl@presence':supervised(Config),
    Builder = 'gleam@otp@static_supervisor':add(
        'gleam@otp@static_supervisor':new(one_for_one), Spec),
    {ok, {started, Supervisor, _}} = 'gleam@otp@static_supervisor':start(Builder),
    %% peer:call workers are transient. The surrounding with_peers owns
    %% this fixture's lifetime, including assertion-failure cleanup.
    unlink(Supervisor),
    {ok, Pid} = 'gleam@erlang@process':subject_owner(
        'beryl@presence':subject(Presence)),
    #{handle => Presence, pid => Pid, collector => Collector,
      supervisor => Supervisor}.

replica_config(Scope, Replica, Interval, Collector) ->
    PubsubConfig = 'beryl@pubsub':config_with_scope(Scope),
    Config0 = 'beryl@presence':default_config(Replica),
    Config1 = 'beryl@presence':with_pubsub(Config0, PubsubConfig),
    Config2 = 'beryl@presence':with_broadcast_interval(Config1, Interval),
    'beryl@presence':with_on_diff(Config2, fun(Diff) ->
        Collector ! {presence_diff, Diff},
        nil
    end).

handle(#{handle := Presence}) -> Presence.

track(Peer, Instance, Key) ->
    presence_call(Peer, track,
        [handle(Instance), ?TOPIC, Key, Key, 'gleam@json':null()]).

start_subscriber(Scopes) ->
    Parent = self(),
    Ref = make_ref(),
    Pid = spawn(fun() ->
        lists:foreach(fun(Scope) ->
            {ok, PubSub} = 'beryl@pubsub':start('beryl@pubsub':config_with_scope(Scope)),
            Subscriber = 'beryl@pubsub':subscriber(PubSub),
            {ok, nil} = 'beryl@pubsub':join(Subscriber, ?TOPIC)
        end, Scopes),
        Parent ! {Ref, ready},
        collect_broadcasts([])
    end),
    receive {Ref, ready} -> Pid
    after 5000 -> error({subscriber_start_timeout, node(), Scopes})
    end.

collect_broadcasts(Messages) ->
    receive
        Message = {Scope, ?TOPIC, _Event, _Payload, _From}
                when Scope =:= beryl_distributed_pubsub;
                     Scope =:= beryl_distributed_isolated ->
            collect_broadcasts([Message | Messages]);
        {broadcast_barrier, Caller, Ref} ->
            Caller ! {Ref, self(), lists:reverse(Messages)},
            collect_broadcasts([])
    end.

broadcast_matrix([Local, Remote, _Both, _Isolated] = Subscribers) ->
    {ok, PubSub} = 'beryl@pubsub':start('beryl@pubsub':config_with_scope(?PUBSUB_SCOPE)),
    {ok, Isolated} = 'beryl@pubsub':start('beryl@pubsub':config_with_scope(?ISOLATED_SCOPE)),
    Payload = #{<<"body">> => <<"across-nodes">>, <<"version">> => 1},
    {ok, nil} = 'beryl@pubsub':broadcast(PubSub, ?TOPIC, <<"system">>, Payload),
    {ok, nil} = 'beryl@pubsub':broadcast_from(
        PubSub, Remote, ?TOPIC, <<"remote-excluded">>, Payload),
    {ok, nil} = 'beryl@pubsub':broadcast_from(
        PubSub, Local, ?TOPIC, <<"local-excluded">>, Payload),
    {ok, nil} = 'beryl@pubsub':broadcast(
        Isolated, ?TOPIC, <<"isolated">>, {different, payload}),
    Ref = make_ref(),
    lists:foreach(fun(Pid) -> Pid ! {broadcast_barrier, self(), Ref} end, Subscribers),
    maps:from_list([receive
        {Ref, Pid, Messages} -> {Pid, Messages}
    after 5000 -> error({broadcast_barrier_timeout, node(Pid), Pid})
    end || Pid <- Subscribers]).

decoded_entry({presence_entry, Session, Key, Meta}) ->
    decoded_entry({Session, Key, Meta});
decoded_entry({Session, Key, Meta}) ->
    {Session, Key, json:decode('gleam@json':to_string(Meta))}.

detailed_view(#{handle := Presence, pid := Pid}) ->
    {ok, Entries} = 'beryl@presence':list(Presence, ?TOPIC),
    {ok, Count} = 'beryl@presence':count(Presence, ?TOPIC),
    Crdt = element(2, sys:get_state(Pid)),
    Online = 'lattice_presence@presence_state':get_by_topic(Crdt, ?TOPIC),
    #{entries => lists:sort([decoded_entry(Entry) || Entry <- Entries]),
      count => Count,
      crdt => lists:sort([decoded_entry(Entry) || Entry <- Online])}.

await_details(Peer, Instance, Entries) ->
    Expected = lists:sort(Entries),
    await({presence_details, element(2, Peer), Expected}, fun() ->
        call(Peer, ?MODULE, detailed_view, [Instance]) =:=
            #{entries => Expected, crdt => Expected, count => length(Entries)}
    end).

await_detailed_diffs(Peer, Instance, Joins, Leaves) ->
    Expected = #{joins => lists:sort(Joins), leaves => lists:sort(Leaves)},
    await({presence_metadata_diffs, element(2, Peer), Expected}, fun() ->
        call(Peer, ?MODULE, detailed_diffs, [Instance]) =:= Expected
    end).

view(#{handle := Presence, pid := Pid}) ->
    {ok, Entries} = 'beryl@presence':list(Presence, ?TOPIC),
    {ok, Count} = 'beryl@presence':count(Presence, ?TOPIC),
    Crdt = element(2, sys:get_state(Pid)),
    Online = 'lattice_presence@presence_state':get_by_topic(Crdt, ?TOPIC),
    #{entries => lists:sort([{Session, Key} ||
                             {presence_entry, Session, Key, _Meta} <- Entries]),
      count => Count,
      crdt => lists:sort([{Session, Key} || {Session, Key, _Meta} <- Online])}.

sync_round(#{pid := Pid}) ->
    %% Inspect the private sync bookkeeping only for an ordered tick barrier.
    {some, Sync} = element(6, sys:get_state(Pid)),
    element(4, Sync).

replica(#{pid := Pid}) ->
    'lattice_presence@presence_state':replica(element(2, sys:get_state(Pid))).

crdt(#{pid := Pid}) ->
    element(2, sys:get_state(Pid)).

retained(#{pid := Pid}) ->
    Actor = sys:get_state(Pid),
    Crdt = element(2, Actor),
    {some, Sync} = element(6, Actor),
    Values = 'lattice_presence@presence_state':internal_values(Crdt),
    #{clocks => 'lattice_presence@presence_state':compacted_clocks(Crdt),
      entries => 'lattice_presence@presence_state':entry_count(Crdt),
      entry_replicas => lists:usort([Replica ||
                                     {tag, Replica, _Clock} <- maps:keys(Values)]),
      owners => map_size(element(5, Sync))}.

request_round(#{handle := Presence, pid := Pid}) ->
    'gleam@erlang@process':send('beryl@presence':subject(Presence), broadcast_tick),
    _ = sys:get_state(Pid),
    nil.

pending_request(#{pid := Pid}, Owner) ->
    {some, Sync} = element(6, sys:get_state(Pid)),
    maps:is_key(Owner, element(3, Sync)).

start_reply_gate(#{pid := Pid}) ->
    spawn(fun() -> reply_proxy(Pid, []) end).

reply_proxy(Target, Held) ->
    receive
        {hold_reply, Subject, Reply = {sync_reply, _Request, _Owner, _State}} ->
            %% Replaying another peer's reply could reconnect partitioned nodes.
            case 'gleam@erlang@process':subject_owner(Subject) of
                {ok, Target} -> reply_proxy(Target, [{Subject, Reply} | Held]);
                _ -> reply_proxy(Target, Held)
            end;
        {held_reply_count, Caller, Ref} ->
            Caller ! {Ref, length(Held)},
            reply_proxy(Target, Held);
        {release_replies, Caller, Ref} ->
            lists:foreach(fun({Subject, Reply}) ->
                'gleam@erlang@process':send(Subject, Reply)
            end, lists:reverse(Held)),
            %% Same-sender barrier: the target processes the delayed replies
            %% before the test checks its final state and callback history.
            _ = sys:get_state(Target),
            Caller ! {Ref, nil},
            reply_proxy(Target, [])
    end.

held_reply_count(Proxy) -> proxy_call(Proxy, held_reply_count).
release_replies(Proxy) -> proxy_call(Proxy, release_replies).

proxy_call(Proxy, Operation) ->
    Ref = make_ref(),
    Proxy ! {Operation, self(), Ref},
    receive {Ref, Reply} -> Reply
    after 5000 -> error({reply_proxy_timeout, Operation})
    end.

start_lagging_replica(Scope, RemoteState) ->
    Local = 'lattice_presence@presence_state':new_incarnation(<<"lagging">>),
    {ok, Merged} = 'lattice_presence@presence_state':merge(Local, RemoteState),
    State = 'lattice_presence@presence_state':join(
        Merged, <<"lagging">>, ?TOPIC, <<"lagging">>, 'gleam@json':null()),
    start_snapshot_replica(Scope, State, direct).

start_held_replica(Scope, Gate) ->
    Local = 'lattice_presence@presence_state':new_incarnation(<<"source">>),
    State = 'lattice_presence@presence_state':join(
        Local, <<"old">>, ?TOPIC, <<"old">>, 'gleam@json':null()),
    #{pid => start_snapshot_replica(Scope, State, {held, Gate})}.

start_snapshot_replica(Scope, State, Delivery) ->
    Parent = self(),
    Ref = make_ref(),
    Pid = spawn(fun() ->
        {ok, PubSub} = 'beryl@pubsub':start('beryl@pubsub':config_with_scope(Scope)),
        Subscriber = 'beryl@pubsub':subscriber(PubSub),
        {ok, nil} = 'beryl@pubsub':join(Subscriber, ?SYNC_TOPIC),
        Parent ! {Ref, ready},
        snapshot_replica(binary_to_existing_atom(Scope, utf8), State, Delivery)
    end),
    receive {Ref, ready} -> Pid
    after 5000 -> error(lagging_replica_start_timeout)
    end.

snapshot_replica(Scope, State, Delivery) ->
    receive
        {Scope, ?SYNC_TOPIC, <<"presence_sync">>,
         {sync_payload, 2, Request, Reply, _RequestBack}, {from_pid, _Sender}} ->
            Snapshot = {sync_reply, Request, self(), State},
            case Delivery of
                direct -> 'gleam@erlang@process':send(Reply, Snapshot);
                {held, Gate} -> Gate ! {hold_reply, Reply, Snapshot}
            end,
            snapshot_replica(Scope, State, Delivery)
    end.

legacy_snapshot(#{pid := Pid}) ->
    State = 'lattice_presence@presence_state':new_incarnation(<<"source">>),
    Snapshot = 'lattice_presence@presence_state':join(
        State, <<"legacy">>, ?TOPIC, <<"legacy">>, 'gleam@json':null()),
    nil = 'beryl@pubsub_native':send(
        Pid, binary_to_existing_atom(?SCOPE, utf8), ?SYNC_TOPIC,
        <<"presence_sync">>,
        {sync_payload, 1, 'lattice_presence@presence_state':replica(State),
         Snapshot},
        system),
    _ = sys:get_state(Pid),
    nil.

await_round(Peer, Instance) ->
    Before = call(Peer, ?MODULE, sync_round, [Instance]),
    await({quiet_repair_tick, element(2, Peer)}, fun() ->
        call(Peer, ?MODULE, sync_round, [Instance]) > Before
    end).

await_members(Peer, Count) ->
    PubSub = presence_pubsub(Peer),
    await({pg_members, element(2, Peer), Count}, fun() ->
        call(Peer, 'beryl@pubsub', subscriber_count, [PubSub, ?SYNC_TOPIC])
            =:= {ok, Count}
    end).

await_member(Peer, Pid) ->
    await_member(Peer, ?SCOPE, Pid).

await_member(Peer, Scope, Pid) ->
    PubSub = presence_pubsub(Peer, Scope),
    await({pg_member, element(2, Peer), Pid}, fun() ->
        case call(Peer, 'beryl@pubsub', subscribers, [PubSub, ?SYNC_TOPIC]) of
            {ok, Members} -> lists:member(Pid, Members);
            {error, _Reason} -> false
        end
    end).

await_view(Peer, Instance, Keys) ->
    Entries = lists:sort([{Key, Key} || Key <- Keys]),
    Expected = #{entries => Entries, count => length(Keys), crdt => Entries},
    await({presence_view, element(2, Peer), Keys}, fun() ->
        call(Peer, ?MODULE, view, [Instance]) =:= Expected
    end),
    ?assertEqual(Expected, call(Peer, ?MODULE, view, [Instance])).

await_diff(Peer, Instance, Kind, Keys) ->
    await({presence_diff, element(2, Peer), Kind, Keys}, fun() ->
        History = call(Peer, ?MODULE, diff_history, [Instance]),
        maps:get(Kind, History) =:= lists:sort(Keys)
    end).

await(Phase, Check) ->
    await(Phase, Check, 5000).

await(Phase, Check, Timeout) ->
    try 'test_helper':wait_until(Check, Timeout, 10)
    catch
        error:Reason:Stack -> erlang:raise(error, {Phase, Reason}, Stack)
    end.

kill_replica(#{pid := Pid}) ->
    Monitor = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Monitor, process, Pid, killed} -> nil
    after 5000 -> error({presence_did_not_stop, Pid})
    end.

begin_outage(ScopeName) ->
    Scope = binary_to_existing_atom(ScopeName, utf8),
    {dictionary, Dictionary} = process_info(whereis(Scope), dictionary),
    [Supervisor | _] = proplists:get_value('$ancestors', Dictionary),
    ok = sys:suspend(Supervisor),
    _ = beryl_pubsub_test_ffi:kill_scope(Scope),
    Supervisor.

end_outage(Supervisor) ->
    ok = sys:resume(Supervisor),
    nil.

collect_diffs(Diffs) ->
    receive
        {presence_diff, Diff} -> collect_diffs([Diff | Diffs]);
        {presence_diff, Diff, Caller, Ref} ->
            Caller ! {Ref, diff_recorded},
            collect_diffs([Diff | Diffs]);
        {watch_replica, Pid, Caller, Ref} ->
            Monitor = monitor(process, Pid),
            Caller ! {Ref, watching},
            collect_diffs_until_down(Diffs, Monitor, Pid, Caller, Ref);
        {diff_history, Caller, Ref} ->
            Caller ! {Ref, lists:reverse(Diffs)},
            collect_diffs(Diffs)
    end.

collect_diffs_until_down(Diffs, Monitor, Pid, Caller, Ref) ->
    receive
        {presence_diff, Diff} ->
            collect_diffs_until_down([Diff | Diffs], Monitor, Pid, Caller, Ref);
        {presence_diff, Diff, Actor, DiffRef} ->
            Actor ! {DiffRef, diff_recorded},
            collect_diffs_until_down([Diff | Diffs], Monitor, Pid, Caller, Ref);
        {'DOWN', Monitor, process, Pid, _Reason} ->
            %% Actor -> collector signals are ordered: any callback sent by
            %% the failed actor is collected before this monitor notification.
            Caller ! {Ref, replica_stopped, Pid},
            collect_diffs(Diffs)
    end.

diff_history(#{collector := Collector}) ->
    Diffs = collected_diffs(Collector),
    #{joins => diff_keys(Diffs, diff_joins),
      leaves => diff_keys(Diffs, diff_leaves)}.

detailed_diffs(#{collector := Collector}) ->
    Diffs = collected_diffs(Collector),
    maps:from_list([{Kind, lists:sort([
        decoded_entry(Entry) || Diff <- Diffs,
        Entry <- apply('beryl@presence', Accessor, [Diff, ?TOPIC])])}
        || {Kind, Accessor} <- [{joins, diff_joins}, {leaves, diff_leaves}]]).

collected_diffs(Collector) ->
    Ref = make_ref(),
    Collector ! {diff_history, self(), Ref},
    receive
        {Ref, Diffs} -> Diffs
    after 5000 -> error(diff_collector_timeout)
    end.

diff_keys(Diffs, Accessor) ->
    lists:sort([Key || Diff <- Diffs,
        {presence_entry, _Session, Key, _Meta} <-
            apply('beryl@presence', Accessor, [Diff, ?TOPIC])]).
