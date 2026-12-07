-module(example_session_presence_test_ffi).
-export([mailbox_length/1, monitor_count/1, collected_memory/1, with_suspended/2]).
-export([snapshot_copy_work/2, snapshot_contract/0]).

mailbox_length(Pid) ->
    case erlang:process_info(Pid, message_queue_len) of
        {message_queue_len, Length} -> Length;
        undefined -> 0
    end.

monitor_count(Pid) ->
    case erlang:process_info(Pid, monitors) of
        {monitors, Monitors} -> length(Monitors);
        undefined -> erlang:error({monitor_count_process_dead, Pid})
    end.

collected_memory(Pid) ->
    case erlang:garbage_collect(Pid) of
        true ->
            case erlang:process_info(Pid, memory) of
                {memory, Bytes} -> Bytes;
                undefined -> erlang:error({collected_memory_process_dead, Pid})
            end;
        false ->
            erlang:error({collected_memory_process_dead, Pid})
    end.

with_suspended(Pid, Action) ->
    true = erlang:suspend_process(Pid),
    try Action()
    after erlang:resume_process(Pid)
    end.

%% Return the real snapshot and the total rows returned by the ETS operations
%% in its worker. Heap payloads vary independently of the two target rows.
snapshot_copy_work(UnrelatedRows, PayloadSize) ->
    Parent = self(),
    Ref = make_ref(),
    {Worker, Monitor} = spawn_monitor(fun() ->
        Table = example_session_presence_ffi:new_store(),
        nil = example_session_presence_ffi:track(Table, <<"target">>, <<"a">>, [1, 2]),
        nil = example_session_presence_ffi:track(Table, <<"target">>, <<"b">>, [3, 4]),
        lists:foreach(fun(Index) ->
            Meta = [{Index, Offset, [Index + Offset]} ||
                Offset <- lists:seq(1, PayloadSize)],
            nil = example_session_presence_ffi:track(
                Table, {unrelated, Index}, <<"a">>, Meta)
        end, lists:seq(1, UnrelatedRows)),
        receive
            {Ref, snapshot} ->
                Rows = example_session_presence_ffi:snapshot(Table, <<"target">>),
                Parent ! {Ref, self(), Rows},
                receive {Ref, stop} -> ok end
        end
    end),
    try
        Session = trace:session_create(?MODULE, self(), []),
        try
            MatchSpec = [{'_', [], [{return_trace}]}],
            1 = trace:function(Session, {ets, tab2list, 1}, MatchSpec, [local]),
            1 = trace:function(Session, {ets, select, 2}, MatchSpec, [local]),
            1 = trace:process(Session, Worker, true, [call]),
            Worker ! {Ref, snapshot},
            Rows = receive
                {Ref, Worker, Snapshot} -> Snapshot;
                {'DOWN', Monitor, process, Worker, Reason} ->
                    erlang:error({snapshot_worker_exited, Reason})
            after 5000 ->
                erlang:error(snapshot_worker_timeout)
            end,
            Delivered = trace:delivered(Session, Worker),
            CopiedRows = collect_snapshot_returns(Worker, Delivered, 0),
            {lists:sort(Rows), CopiedRows}
        after
            trace:session_destroy(Session)
        end
    after
        CleanupMonitor = erlang:monitor(process, Worker),
        exit(Worker, kill),
        receive {'DOWN', CleanupMonitor, process, Worker, _} -> ok
        after 5000 -> erlang:error(snapshot_cleanup_timeout)
        end,
        erlang:demonitor(Monitor, [flush]),
        flush_snapshot_messages(Worker, Ref)
    end.

collect_snapshot_returns(Worker, Delivered, Count) ->
    receive
        {trace, Worker, call, {ets, _, _}} ->
            collect_snapshot_returns(Worker, Delivered, Count);
        {trace, Worker, return_from, {ets, tab2list, 1}, Rows} ->
            collect_snapshot_returns(Worker, Delivered, Count + length(Rows));
        {trace, Worker, return_from, {ets, select, 2}, Rows} ->
            collect_snapshot_returns(Worker, Delivered, Count + length(Rows));
        {trace_delivered, Worker, Delivered} ->
            Count
    after 5000 ->
        erlang:error(snapshot_trace_timeout)
    end.

flush_snapshot_messages(Worker, Ref) ->
    receive
        {trace, Worker, _, _} -> flush_snapshot_messages(Worker, Ref);
        {trace, Worker, _, _, _} -> flush_snapshot_messages(Worker, Ref);
        {trace_delivered, Worker, _} -> flush_snapshot_messages(Worker, Ref);
        {Ref, Worker, _} -> flush_snapshot_messages(Worker, Ref)
    after 0 ->
        ok
    end.

snapshot_contract() ->
    Table = example_session_presence_ffi:new_store(),
    try
        [] = example_session_presence_ffi:snapshot(Table, <<"empty">>),
        0 = example_session_presence_ffi:count(Table, <<"empty">>),
        nil = example_session_presence_ffi:track(Table, <<"one">>, <<"same">>, [1]),
        nil = example_session_presence_ffi:track(Table, <<"two">>, <<"same">>, [2]),
        nil = example_session_presence_ffi:track(Table, <<"one">>, <<"same">>, [3]),
        [{<<"same">>, [3]}] = example_session_presence_ffi:snapshot(Table, <<"one">>),
        [{<<"same">>, [2]}] = example_session_presence_ffi:snapshot(Table, <<"two">>),
        1 = example_session_presence_ffi:count(Table, <<"one">>),
        1 = example_session_presence_ffi:count(Table, <<"two">>),
        nil = example_session_presence_ffi:untrack(Table, <<"one">>, <<"same">>),
        [] = example_session_presence_ffi:snapshot(Table, <<"one">>),
        0 = example_session_presence_ffi:count(Table, <<"one">>),
        [{<<"same">>, [2]}] = example_session_presence_ffi:snapshot(Table, <<"two">>)
    after
        true = ets:delete(Table)
    end,
    false = example_session_presence_ffi:exists(Table),
    badarg = missing_table_error(fun() ->
        example_session_presence_ffi:snapshot(Table, <<"one">>)
    end),
    badarg = missing_table_error(fun() ->
        example_session_presence_ffi:count(Table, <<"one">>)
    end),
    nil.

missing_table_error(Action) ->
    try Action() of
        Value -> erlang:error({expected_badarg, Value})
    catch
        error:badarg -> badarg
    end.
