-module(beryl_work_queue_ffi).
-export([new/5, new_with_recovery/6, name/2, lookup/1, publish/3, publish_value/2,
         take/1, take_matching/2, take_matching_for/3, release/2,
         retain/2, retain_output/2, resize/3, publish_reserved/3, validate/3, release_producer/2, call/3,
         attach_cleanup/3, recover/1, recover_active/1, call_reserved/4,
         is_open/1, close_with_error/2, close_reason/1,
         register_target/3, remove_target/2, close_target/2,
         publish_with_cleanup/4, activate_cleanup/2, call_with_cleanup/5,
         close/1, close_once/1, snapshot/1]).

-define(TAKE_CONTROL_LIMIT, 16).

new(MaxItems, MaxBytes, Boundary, Telemetry, Wake)
        when MaxItems > 0, MaxBytes > 0 ->
    Table = ets:new(?MODULE, [set, public, {read_concurrency, true}]),
    State = #{open => true, close_reason => none, version => 0, items => 0, bytes => 0,
              high_items => 0, high_bytes => 0, cancelled => 0,
              pending => queue:new(), matching => none,
              leases => #{}, lease_times => #{},
              cleanups => #{}, cleanup_keys => #{}, registry_epoch => 0,
              foreign_retained => 0, recovery_armed => false,
              pending_closes => #{}, notified => false},
    true = ets:insert(Table, [{state, State}, {rejected, 0}]),
    {Table, self(), MaxItems, MaxBytes, Boundary, Telemetry, Wake}.

new_with_recovery(MaxItems, MaxBytes, Boundary, Telemetry, Wake, RecoverAfter) ->
    Queue = new(MaxItems, MaxBytes, Boundary, Telemetry, Wake),
    %% Keep scheduler environments out of the full-state CAS ledger and retain
    %% the existing seven-element queue handle. No timer is needed while idle.
    true = ets:insert(element(1, Queue), {recover_after, RecoverAfter}),
    Queue.

name(Queue, Name) ->
    %% This table shares its owner's lifetime, not its registered process name.
    Index = case ets:info(Name, owner) of
        undefined -> ets:new(Name, [named_table, protected, set]);
        Owner when Owner =:= self() -> Name;
        _ -> erlang:error(queue_name_owned_by_another_process)
    end,
    true = ets:insert(Index, {queue, Queue}),
    nil.

lookup(Name) ->
    case safe_lookup(Name, queue) of
        [{queue, Queue}] -> {ok, Queue};
        [] -> {error, unavailable}
    end.

is_open({Table, _, _, _, _, _, _}) ->
    case project(Table, [{{state, #{open => '$1'}}, [], ['$1']}]) of
        [Open] -> Open;
        [] -> false
    end.

close_reason({Table, _, _, _, _, _, _}) ->
    case project(Table, [{{state, #{close_reason => '$1'}}, [], ['$1']}]) of
        [Reason] -> Reason;
        [] -> none
    end.

close_with_error(Queue, Error) ->
    case update(Queue, fun(State) ->
        case {maps:get(open, State), maps:get(close_reason, State), Error} of
            %% Late ingress rejection must not abort a normal disconnect drain.
            {false, none, closed} -> {return, false};
            %% Accepted work can still fail admission elsewhere after input closes.
            {_, none, _} ->
                {replace, State#{open := false, close_reason := {some, Error}}, true};
            _ -> {return, false}
        end
    end) of
        {error, unavailable} -> false;
        Changed -> Changed
    end.

register_target(Queue = {Table, Owner, _, _, _, _, _}, Key, Target) when Owner =:= self() ->
    Incarnation = make_ref(),
    registry_change(Queue, fun() ->
        true = ets:insert(Table, {{target, Key}, Incarnation, Target, open})
    end, fun(State) -> without_target(State, Key) end).

remove_target(Queue = {Table, Owner, _, _, _, _, _}, Key) when Owner =:= self() ->
    registry_change(Queue, fun() ->
        true = ets:delete(Table, {target, Key})
    end, fun(State) -> without_target(State, Key) end).

%% Only the queue owner writes registry rows. The odd epoch must be durable
%% BEFORE any row write. Publishing data is still allowed during this interval.
%% Owner death destroys both rows and ledger; no producer owns an epoch or lock.
registry_change(Queue, Write, Cleanup) ->
    case update(Queue, fun(State) ->
        {replace, State#{registry_epoch := maps:get(registry_epoch, State) + 1},
         registry_started}
    end) of
        {error, unavailable} -> nil;
        registry_started ->
            Write(),
            end_registry_change(Queue, Cleanup)
    end.

end_registry_change(Queue, Cleanup) ->
    update(Queue, fun(State) ->
        Next = Cleanup(State),
        {replace, Next#{registry_epoch := maps:get(registry_epoch, State) + 1}, nil}
    end).

without_target(Before, Key) ->
    State = normalize_pending(Before),
    State#{pending_closes := maps:remove(Key, maps:get(pending_closes, State)),
           matching := none,
           pending := queue:filter(fun
               ({target_close, TargetKey, _, _}) -> TargetKey =/= Key;
               (_) -> true
           end, maps:get(pending, State))}.

close_target(Queue = {Table, _, _, _, _, _, _}, Key) ->
    read_target(Queue, Table, Key, any).

read_target(Queue, Table, Key, Expected) ->
    case safe_lookup(Table, state) of
        [{state, #{registry_epoch := Epoch}}] when Epoch rem 2 =:= 0 ->
            case safe_lookup(Table, {target, Key}) of
                [{{target, Key}, Incarnation, Target, open}]
                        when Expected =:= any; Expected =:= Incarnation ->
                    schedule_target_close(Queue, Key, Incarnation, Target, Epoch);
                _ -> nil
            end;
        [{state, _}] ->
            %% Do not busy-spin while the owner is scheduled out mid-write.
            receive after 1 -> read_target(Queue, Table, Key, Expected) end;
        [] -> nil
    end.

schedule_target_close(Queue = {Table, _, _, _, _, _, _},
                      Key, Incarnation, Target, Epoch) ->
    Result = update(Queue, fun(State) ->
        PendingCloses = maps:get(pending_closes, State),
        case {maps:get(registry_epoch, State), maps:is_key(Key, PendingCloses)} of
            {Epoch, false} ->
                %% This CAS validates the row read, not a check-before-CAS gate.
                %% Only pending controls enter the ledger, never idle targets.
                Control = {target_close, Key, Incarnation, Target},
                {replace, (append_pending(State, Control))#{
                    pending_closes := PendingCloses#{Key => Incarnation},
                    notified := true},
                    {published, Incarnation, not maps:get(notified, State)}};
            {Epoch, true} -> {return, nil};
            _ -> {return, registry_changed}
        end
    end),
    case Result of
        %% Keep the ORIGINAL incarnation across registry changes and CAS retries.
        registry_changed -> read_target(Queue, Table, Key, Incarnation);
        {ok, _} -> nil;
        {error, unavailable} -> nil;
        nil -> nil
    end.

call(Queue, Timeout, Request) ->
    bounded_call(Queue, Timeout, Request, fun(Message) -> publish_value(Queue, Message) end).

call_with_cleanup(Queue, Key, Timeout, Request, Cleanup) ->
    %% Keep the request discoverable until the owner drains it. If its caller
    %% dies after timing out, the owner still sees the request and can activate
    %% the reserved cleanup; removing only the request would orphan cleanup.
    bounded_call(Queue, Timeout, Request,
                 fun(Message) -> publish_with_cleanup(Queue, Key, Message, Cleanup) end,
                 fun(_Id) -> nil end).

call_reserved(Queue, Reservation, Timeout, Request) ->
    bounded_call(Queue, Timeout, Request,
                 fun(Message) -> publish_reserved(Queue, Reservation, Message) end).

bounded_call(Queue, Timeout, Request, Publish) ->
    bounded_call(Queue, Timeout, Request, Publish,
                 fun(Id) -> cancel_pending(Queue, Id) end).

bounded_call({_, Owner, _, _, _, _, _}, Timeout, Request, Publish, CancelPending) ->
    Alias = erlang:alias([reply]),
    Tag = make_ref(),
    Reply = fun(Value) -> Alias ! {Tag, Value}, nil end,
    try
        case Publish(Request(Reply)) of
            {error, Error} -> {error, {admission_rejected, Error}};
            {ok, Id} ->
                Monitor = erlang:monitor(process, Owner),
                try
                    receive
                        {Tag, Value} -> {ok, Value};
                        {'DOWN', Monitor, process, Owner, _} -> {error, owner_unavailable}
                    after max(0, Timeout) ->
                        CancelPending(Id),
                        {error, request_timed_out}
                    end
                after
                    erlang:demonitor(Monitor, [flush])
                end
        end
    after
        erlang:unalias(Alias),
        receive {Tag, _} -> ok after 0 -> ok end
    end.

cancel_pending(Queue, Id) ->
    update(Queue, fun(Before) ->
        Leases = maps:get(leases, Before),
        case maps:find(Id, Leases) of
            {ok, {pending, Bytes, _, _}} ->
                State = normalize_pending(Before),
                Cleanups = maps:get(cleanups, State),
                Result = cleanup_result(maps:get(Id, Cleanups, none)),
                {replace, State#{
                    cancelled := maps:get(cancelled, State) + 1,
                    items := maps:get(items, State) - 1,
                    bytes := maps:get(bytes, State) - Bytes,
                    pending := queue:filter(fun(Item) -> Item =/= Id end,
                                            maps:get(pending, State)),
                    matching := none,
                    leases := maps:remove(Id, Leases),
                    lease_times := maps:remove(Id, maps:get(lease_times, State)),
                    cleanups := maps:remove(Id, Cleanups)}, Result};
            _ -> {return, nil}
        end
    end).

publish_value(Queue = {_, _, _, MaxBytes, _, _, _}, Message) ->
    publish(Queue, Message, payload_bytes([Message], 0, MaxBytes)).

validate(Value, Limit, Boundary) ->
    case payload_bytes([Value], 0, Limit) =< Limit of
        true -> {ok, nil};
        false -> {error, {item_too_large, Boundary}}
    end.

publish_with_cleanup(Queue = {_, _, MaxItems, MaxBytes, Boundary, _, _},
                     Key, Message, Cleanup) ->
    Bytes = payload_bytes([Message], 0, MaxBytes),
    CleanupBytes = payload_bytes([Cleanup], 0, MaxBytes),
    Id = make_ref(),
    CleanupId = make_ref(),
    Now = erlang:monotonic_time(millisecond),
    update(Queue, fun(State) ->
        #{open := Open, items := Items, bytes := Used,
          leases := Leases, cleanups := Cleanups, cleanup_keys := CleanupKeys,
          notified := Notified} = State,
        {ExtraItems, ExtraBytes, NextCleanups, NextLeases, NextKeys, Closing} =
            case maps:find(Key, Cleanups) of
                error -> {1, CleanupBytes, Cleanups#{Key => CleanupId},
                    Leases#{CleanupId => {cleanup, CleanupBytes, Now, Cleanup}},
                    CleanupKeys#{CleanupId => Key}, false};
                {ok, Existing} -> {0, 0, Cleanups, Leases, CleanupKeys,
                    element(1, maps:get(Existing, Leases)) =/= cleanup}
            end,
        Count = Items + 1 + ExtraItems,
        TotalBytes = Used + Bytes + ExtraBytes,
        case {Open andalso not Closing, Bytes + ExtraBytes =< MaxBytes,
              Count =< MaxItems andalso TotalBytes =< MaxBytes} of
            {false, _, _} -> {return, {error, closed}};
            {true, false, _} -> {return, {error, {item_too_large, Boundary}}};
            {true, true, false} -> {return, {error, {overloaded, Boundary}}};
            {true, true, true} ->
                {replace, (append_pending(State, Id))#{items := Count, bytes := TotalBytes,
                    high_items := max(Count, maps:get(high_items, State)),
                    high_bytes := max(TotalBytes, maps:get(high_bytes, State)),
                    cleanups := NextCleanups, cleanup_keys := NextKeys,
                    leases := NextLeases#{Id => {pending, Bytes, Now, Message}},
                    lease_times := maps:put(Id, Now, maps:get(lease_times, State)),
                    notified := true}, {published, Id, not Notified}}
        end
    end).

activate_cleanup(Queue, Key) ->
    Result = update(Queue, fun(State) ->
        Leases = maps:get(leases, State),
        case maps:find(Key, maps:get(cleanups, State)) of
            error -> {return, {ok, nil}};
            {ok, Id} ->
                case maps:get(Id, Leases) of
                    {cleanup, Bytes, _, Message} ->
                        At = erlang:monotonic_time(millisecond),
                        Entry = {pending, Bytes, At, Message},
                        {replace, (append_pending(State, Id))#{
                            leases := Leases#{Id := Entry},
                            lease_times := maps:put(Id, At, maps:get(lease_times, State)),
                            notified := true},
                            {published, Id, not maps:get(notified, State)}};
                    _ -> {return, {ok, nil}}
                end
        end
    end),
    case Result of {ok, _} -> {ok, nil}; Error -> Error end.

retain(Queue, Value) -> retain(Queue, Value, false).
retain_output(Queue, Value) -> retain(Queue, Value, true).

retain(Queue = {_, Owner, MaxItems, MaxBytes, Boundary, _, _}, Value, Completing) ->
    Bytes = payload_bytes([Value], 0, MaxBytes),
    Id = make_ref(),
    At = erlang:monotonic_time(millisecond),
    Producer = self(),
    update(Queue, fun(State) ->
        #{open := Open, items := Items, bytes := Used, leases := Leases} = State,
        case {Open orelse Completing, Bytes =< MaxBytes, Items < MaxItems andalso Used + Bytes =< MaxBytes} of
            {false, _, _} -> {return, {error, closed}};
            {true, false, _} -> {return, {error, {item_too_large, Boundary}}};
            {true, true, false} -> {return, {error, {overloaded, Boundary}}};
            {true, true, true} ->
                Next = State#{items := Items + 1, bytes := Used + Bytes,
                    foreign_retained := maps:get(foreign_retained, State) +
                                        foreign_lease(Producer, Owner),
                    high_items := max(Items + 1, maps:get(high_items, State)),
                    high_bytes := max(Used + Bytes, maps:get(high_bytes, State)),
                    lease_times := maps:put(Id, At, maps:get(lease_times, State)),
                    leases := Leases#{Id => {retained, Bytes, At, Producer, none}}},
                {replace, Next, {ok, Id}}
        end
    end).

resize(Queue = {_, _, _, MaxBytes, Boundary, _, _}, Id, Value) ->
    Bytes = payload_bytes([Value], 0, MaxBytes),
    update(Queue, fun(State) ->
        Leases = maps:get(leases, State),
        case maps:find(Id, Leases) of
            error -> {return, {error, closed}};
            {ok, Entry} ->
                Used = maps:get(bytes, State) - element(2, Entry) + Bytes,
                case {Bytes =< MaxBytes, Used =< MaxBytes} of
                    {false, _} -> {return, {error, {item_too_large, Boundary}}};
                    {true, false} -> {return, {error, {overloaded, Boundary}}};
                    {true, true} ->
                        {replace, State#{bytes := Used,
                            high_bytes := max(Used, maps:get(high_bytes, State)),
                            leases := Leases#{Id := setelement(2, Entry, Bytes)}}, {ok, nil}}
                end
        end
    end).

publish_reserved(Queue = {_, Owner, _, MaxBytes, Boundary, _, _}, Id, Message) ->
    Bytes = payload_bytes([Message], 0, MaxBytes),
    update(Queue, fun(State) ->
        Leases = maps:get(leases, State),
        case maps:find(Id, Leases) of
            {ok, {retained, Before, At, Producer, Cleanup}} ->
                Used = maps:get(bytes, State) - Before + Bytes,
                case {Bytes =< MaxBytes, Used =< MaxBytes} of
                    {false, _} -> {return, {error, {item_too_large, Boundary}}};
                    {true, false} -> {return, {error, {overloaded, Boundary}}};
                    {true, true} ->
                        {replace, (append_pending(State, Id))#{bytes := Used,
                            foreign_retained := maps:get(foreign_retained, State) -
                                                foreign_lease(Producer, Owner),
                            high_bytes := max(Used, maps:get(high_bytes, State)),
                            leases := Leases#{Id := {pending, Bytes, At, Message}},
                            cleanups := case Cleanup of
                                none -> maps:get(cleanups, State);
                                _ -> maps:put(Id, Cleanup, maps:get(cleanups, State))
                            end,
                            notified := true},
                            {published, Id, not maps:get(notified, State)}}
                end;
            _ -> {return, {error, closed}}
        end
    end).

release_producer(Queue, Producer) ->
    release_retained(Queue, fun(Pid) -> Pid =:= Producer end).

attach_cleanup(Queue, Id, Cleanup) ->
    update(Queue, fun(State) ->
        Leases = maps:get(leases, State),
        case maps:find(Id, Leases) of
            {ok, {retained, Bytes, At, Producer, none}} ->
                {replace, State#{leases := Leases#{Id :=
                    {retained, Bytes, At, Producer, Cleanup}}}, {ok, nil}};
            _ -> {return, {error, closed}}
        end
    end).

recover(Queue = {_, Owner, _, _, _, _, _}) when Owner =:= self() ->
    release_retained(Queue, fun(Producer) -> not is_process_alive(Producer) end).

%% Every delivered tick fences outstanding pre-CAS publishers, even if it came
%% from a failed CAS and the ledger says no timer is armed. Otherwise a producer
%% could commit after its only prearmed timer has already expired.
recover_active(Queue = {_, Owner, _, _, _, _, _}) when Owner =:= self() ->
    Result = update(Queue, fun(State) ->
        {Next, Cleanups} = reclaim_retained(State, Owner,
            fun(Producer) -> not is_process_alive(Producer) end),
        Armed = needs_recovery(Next) andalso ensure_recovery_timer(Queue),
        {replace, Next#{recovery_armed := Armed}, {recovery_tick, Cleanups}}
    end),
    case Result of {error, unavailable} -> nil; nil -> nil end.

release_retained(Queue = {_, Owner, _, _, _, _, _}, ShouldRelease) ->
    Result = update(Queue, fun(State) ->
        {Next, Cleanups} = reclaim_retained(State, Owner, ShouldRelease),
        case Cleanups of
            [] -> {return, nil};
            _ -> {replace, Next, {recovered, Cleanups}}
        end
    end),
    case Result of {error, unavailable} -> nil; nil -> nil end.

reclaim_retained(State, Owner, ShouldRelease) ->
    maps:fold(fun
        (Id, {retained, Size, _, Producer, Cleanup}, {Keep, Actions}) ->
            case ShouldRelease(Producer) of
                false -> {Keep, Actions};
                true ->
                    {Keep#{
                        leases := maps:remove(Id, maps:get(leases, Keep)),
                        lease_times := maps:remove(Id, maps:get(lease_times, Keep)),
                        items := maps:get(items, Keep) - 1,
                        bytes := maps:get(bytes, Keep) - Size,
                        foreign_retained := maps:get(foreign_retained, Keep) -
                                            foreign_lease(Producer, Owner),
                        cancelled := maps:get(cancelled, Keep) + 1},
                     [Cleanup | Actions]}
            end;
        (_, _, Acc) -> Acc
    end, {State, []}, maps:get(leases, State)).

foreign_lease(Producer, Owner) when Producer =:= Owner -> 0;
foreign_lease(_, _) -> 1.

needs_recovery(State) ->
    not queue:is_empty(maps:get(pending, State)) orelse
        skipped_pending(State) orelse
        maps:get(foreign_retained, State) > 0.

skipped_pending(State) ->
    case maps:get(matching, State) of
        none -> false;
        {_, Skipped} -> not queue:is_empty(Skipped)
    end.

schedule_recovery({Table, _, _, _, _, _, _}) ->
    case safe_lookup(Table, recover_after) of
        [{recover_after, RecoverAfter}] -> RecoverAfter(), true;
        [] -> false
    end.

%% Foreign prearms are independent, finite safety ticks. Only the owner writes
%% this continuation row. Surplus ticks and CAS retries reuse its pending timer
%% instead of starting another recurring chain. An expired-but-queued timer is
%% safe: its later turn fences again and reuses the replacement installed here.
ensure_recovery_timer(Queue = {Table, _, _, _, _, _, _}) ->
    case safe_lookup(Table, recovery_timer) of
        [{recovery_timer, Timer}] ->
            case erlang:read_timer(Timer) of
                false -> start_recovery_timer(Queue);
                _Remaining -> true
            end;
        [] -> start_recovery_timer(Queue)
    end.

start_recovery_timer({Table, _, _, _, _, _, _}) ->
    case safe_lookup(Table, recover_after) of
        [{recover_after, RecoverAfter}] ->
            Timer = RecoverAfter(),
            true = ets:insert(Table, {recovery_timer, Timer}),
            true;
        [] -> false
    end.

stop_recovery_timer({Table, _, _, _, _, _, _}) ->
    case ets:take(Table, recovery_timer) of
        [{recovery_timer, Timer}] -> _ = erlang:cancel_timer(Timer), nil;
        [] -> nil
    end.

prearm(Queue = {_, Owner, _, _, _, _, _}, Before, Changed)
        when Owner =/= self() ->
    case not maps:get(recovery_armed, Before) andalso needs_recovery(Changed) of
        true -> Changed#{recovery_armed := schedule_recovery(Queue)};
        false -> Changed
    end;
prearm(_, _, Changed) -> Changed.

%% Structural accounting, not heap size. In particular, do not open an app's
%% sealed functions or traverse their captured model/typed-message environment.
payload_bytes(_, Bytes, Limit) when Bytes > Limit -> Bytes;
payload_bytes([], Bytes, _) -> Bytes;
payload_bytes([Value | Rest], Bytes, Limit) when is_bitstring(Value) ->
    payload_bytes(Rest, Bytes + binary:referenced_byte_size(Value), Limit);
payload_bytes([[] | Rest], Bytes, Limit) ->
    payload_bytes(Rest, Bytes + 8, Limit);
payload_bytes([[Head | Tail] | Rest], Bytes, Limit) ->
    payload_bytes([Head, Tail | Rest], Bytes + 16, Limit);
payload_bytes([Value | Rest], Bytes, Limit) when is_tuple(Value) ->
    payload_tuple(Value, 1, Rest, Bytes + 8, Limit);
payload_bytes([Value | Rest], Bytes, Limit) when is_map(Value) ->
    payload_map(maps:iterator(Value), Rest, Bytes + 16, Limit);
payload_bytes([Value | Rest], Bytes, Limit) when is_integer(Value) ->
    payload_bytes(Rest, Bytes + max(8, erlang:external_size(Value)), Limit);
payload_bytes([_ | Rest], Bytes, Limit) ->
    payload_bytes(Rest, Bytes + 8, Limit).

payload_tuple(_, _, _, Bytes, Limit) when Bytes > Limit -> Bytes;
payload_tuple(Value, Index, Rest, Bytes, Limit) when Index > tuple_size(Value) ->
    payload_bytes(Rest, Bytes, Limit);
payload_tuple(Value, Index, Rest, Bytes, Limit) ->
    Next = payload_bytes([element(Index, Value)], Bytes, Limit),
    payload_tuple(Value, Index + 1, Rest, Next, Limit).

payload_map(_, _, Bytes, Limit) when Bytes > Limit -> Bytes;
payload_map(Iterator, Rest, Bytes, Limit) ->
    case maps:next(Iterator) of
        none -> payload_bytes(Rest, Bytes, Limit);
        {Key, Value, Next} ->
            Used = payload_bytes([Key, Value], Bytes + 16, Limit),
            payload_map(Next, Rest, Used, Limit)
    end.

publish(Queue = {_, _, MaxItems, MaxBytes, Boundary, _, _}, Message, Bytes)
        when is_integer(Bytes), Bytes >= 0 ->
    Id = make_ref(),
    Now = erlang:monotonic_time(millisecond),
    update(Queue, fun(State) ->
        #{open := Open, items := Items, bytes := Used,
          leases := Leases,
          notified := Notified} = State,
        case {Open, Bytes =< MaxBytes, Items < MaxItems andalso Used + Bytes =< MaxBytes} of
            {false, _, _} -> {return, {error, closed}};
            {true, false, _} -> {return, {error, {item_too_large, Boundary}}};
            {true, true, false} -> {return, {error, {overloaded, Boundary}}};
            {true, true, true} ->
                Entry = {pending, Bytes, Now, Message},
                Next = State#{
                    items := Items + 1, bytes := Used + Bytes,
                    high_items := max(Items + 1, maps:get(high_items, State)),
                    high_bytes := max(Used + Bytes, maps:get(high_bytes, State)),
                    pending := queue:in(Id, maps:get(pending, State)),
                    lease_times := maps:put(Id, Now, maps:get(lease_times, State)),
                    leases := Leases#{Id => Entry}, notified := true},
                {replace, Next, {published, Id, not Notified}}
        end
    end).

take(Queue = {_, Owner, _, _, _, _, _}) when Owner =:= self() ->
    take(Queue, ?TAKE_CONTROL_LIMIT).

take(Queue = {Table, _, _, _, _, _, _}, ControlsLeft) ->
    Result = update(Queue, fun(Before) ->
        State = normalize_pending(Before),
        case queue:out(maps:get(pending, State)) of
            {empty, _} ->
                case maps:get(notified, State) of
                    false -> {return, {error, empty}};
                    true -> {replace, State#{notified := false, matching := none},
                             {error, empty}}
                end;
            {{value, {target_close, _, _, _}}, _} when ControlsLeft =:= 0 ->
                %% Yield only between completed controls, with an even epoch.
                %% Keep the next control and its dedupe entry untouched. The
                %% caller must schedule another turn, not treat this as empty.
                {return, {error, yielded}};
            {{value, Control = {target_close, _, _, _}}, _} ->
                %% Exclude stale open-row readers before completing the control.
                %% Leave the control and dedupe entry present until the row is closed.
                {replace, State#{registry_epoch := maps:get(registry_epoch, State) + 1},
                 {target_closing, Control}};
            {{value, Id}, Pending} ->
                Leases = maps:get(leases, State),
                {pending, Bytes, At, Message} = maps:get(Id, Leases),
                Next = State#{pending := Pending, matching := none,
                              cleanups := maps:remove(Id, maps:get(cleanups, State)),
                              leases := Leases#{Id := {running, Bytes, At}}},
                {replace, Next, {ok, {Id, Message}}}
        end
    end),
    case Result of
        {target_closing, Control = {target_close, Key, Incarnation,
                                    Target = {_, _, _, _, _, _, Wake}}} ->
            case safe_lookup(Table, {target, Key}) of
                [{{target, Key}, Incarnation, Target, open}] ->
                    true = ets:insert(Table, {{target, Key}, Incarnation, Target, closed});
                _ -> ok
            end,
            end_registry_change(Queue, fun(State) ->
                {{value, Control}, Pending} = queue:out(maps:get(pending, State)),
                State#{pending := Pending, matching := none,
                       pending_closes := maps:remove(Key, maps:get(pending_closes, State))}
            end),
            case close_once(Target) of true -> Wake(); false -> nil end,
            take(Queue, ControlsLeft - 1);
        _ -> Result
    end.

take_matching(Queue = {_, Owner, _, _, _, _, _}, Eligible) when Owner =:= self() ->
    update(Queue, fun(Before) ->
        State = normalize_pending(Before),
        Leases = maps:get(leases, State),
        Pending = maps:get(pending, State),
        case first_eligible(queue:to_list(Pending), Leases, Eligible) of
            none ->
                case {maps:get(notified, State), maps:get(matching, Before)} of
                    {false, none} -> {return, {error, nil}};
                    _ -> {replace, State#{notified := false, matching := none},
                          {error, nil}}
                end;
            {Id, Bytes, At, Message} ->
                Next = State#{
                    matching := none,
                    cleanups := maps:remove(Id, maps:get(cleanups, State)),
                    pending := queue:filter(fun(Item) -> Item =/= Id end, Pending),
                    leases := Leases#{Id := {running, Bytes, At}}},
                {replace, Next, {ok, {Id, Message}}}
        end
    end).

%% The stable key is a promise that eligibility of existing messages has not
%% changed. The FIFO is split: matching stores the skipped prefix, and pending
%% stores ONLY the unexamined tail. Never join the prefix on a successful match.
%% Normalize once when a caller invalidates the cursor. No closure is cached.
take_matching_for(Queue = {_, Owner, _, _, _, _, _}, Key, Eligible)
        when Owner =:= self() ->
    update(Queue, fun(State) ->
        {Skipped, Remaining} = case maps:get(matching, State) of
            {Key, CachedPrefix} -> {CachedPrefix, maps:get(pending, State)};
            _ -> {queue:new(), maps:get(pending, normalize_pending(State))}
        end,
        case matching_next(Remaining, Skipped, maps:get(leases, State), Eligible) of
            {none, Prefix} ->
                Matching = {Key, Prefix},
                case not maps:get(notified, State) andalso
                     maps:get(matching, State) =:= Matching of
                    true -> {return, {error, nil}};
                    false -> {replace, State#{notified := false, matching := Matching,
                                              pending := queue:new()},
                              {error, nil}}
                end;
            {Id, Bytes, At, Message, Prefix, Tail} ->
                Leases = maps:get(leases, State),
                {replace, State#{
                    pending := Tail,
                    matching := {Key, Prefix},
                    cleanups := maps:remove(Id, maps:get(cleanups, State)),
                    leases := Leases#{Id := {running, Bytes, At}}},
                 {ok, {Id, Message}}}
        end
    end).

matching_next(Remaining, Skipped, Leases, Eligible) ->
    case queue:out(Remaining) of
        {empty, _} -> {none, Skipped};
        {{value, Control = {target_close, _, _, _}}, Tail} ->
            matching_next(Tail, queue:in(Control, Skipped), Leases, Eligible);
        {{value, Id}, Tail} ->
            {pending, Bytes, At, Message} = maps:get(Id, Leases),
            case Eligible(Message) of
                true -> {Id, Bytes, At, Message, Skipped, Tail};
                false -> matching_next(Tail, queue:in(Id, Skipped), Leases, Eligible)
            end
    end.

append_pending(State, Id) ->
    State#{pending := queue:in(Id, maps:get(pending, State))}.

normalize_pending(State) ->
    case maps:get(matching, State) of
        none -> State;
        {_, Skipped} ->
            State#{matching := none,
                   pending := queue:join(Skipped, maps:get(pending, State))}
    end.

first_eligible([], _, _) -> none;
first_eligible([{target_close, _, _, _} | Rest], Leases, Eligible) ->
    first_eligible(Rest, Leases, Eligible);
first_eligible([Id | Rest], Leases, Eligible) ->
    {pending, Bytes, At, Message} = maps:get(Id, Leases),
    case Eligible(Message) of
        true -> {Id, Bytes, At, Message};
        false -> first_eligible(Rest, Leases, Eligible)
    end.

release(Queue = {_, Owner, _, _, _, _, _}, Id) ->
    case update(Queue, fun(State) ->
        Leases = maps:get(leases, State),
        case maps:take(Id, Leases) of
            error -> {return, nil};
            {Entry, Rest} ->
                Bytes = element(2, Entry),
                Cancelled = case element(1, Entry) of pending -> 1; _ -> 0 end,
                Result = case Entry of
                    {retained, _, _, _, Cleanup} -> cleanup_result(Cleanup);
                    _ -> cleanup_result(maps:get(Id, maps:get(cleanups, State), none))
                end,
                %% Running and retained leases are not in the pending FIFO.
                %% Most leases have no cleanup association: do not scan either
                %% collection on their completion path.
                Next = case Entry of
                    {pending, _, _, _} ->
                        Normal = normalize_pending(State),
                        Normal#{pending := queue:filter(fun(Item) -> Item =/= Id end,
                                                       maps:get(pending, Normal)),
                               matching := none};
                    {retained, _, _, Producer, _} ->
                        State#{foreign_retained := maps:get(foreign_retained, State) -
                                                   foreign_lease(Producer, Owner)};
                    _ -> State
                end,
                Cleanups = maps:get(cleanups, State),
                Keys = maps:get(cleanup_keys, State),
                RemainingCleanups = case maps:find(Id, Keys) of
                    error -> maps:remove(Id, Cleanups);
                    {ok, Key} -> maps:remove(Key, maps:remove(Id, Cleanups))
                end,
                {replace, Next#{items := maps:get(items, State) - 1,
                                 cancelled := maps:get(cancelled, State) + Cancelled,
                                 bytes := maps:get(bytes, State) - Bytes,
                                 leases := Rest, cleanups := RemainingCleanups,
                                 lease_times := maps:remove(Id, maps:get(lease_times, State)),
                                 cleanup_keys := maps:remove(Id, Keys)}, Result}
        end
    end) of
        {error, unavailable} -> nil;
        nil -> nil
    end.

cleanup_result(none) -> nil;
cleanup_result(Cleanup) -> {released, Cleanup}.

close(Queue) ->
    case update(Queue, fun(State) ->
        {replace, State#{open := false}, nil}
    end) of
        {error, unavailable} -> nil;
        nil -> nil
    end.

close_once(Queue) ->
    case update(Queue, fun(State) ->
        case maps:get(open, State) of
            false -> {return, false};
            true -> {replace, State#{open := false}, true}
        end
    end) of
        {error, unavailable} -> false;
        Changed -> Changed
    end.

snapshot({Table, _, MaxItems, MaxBytes, Boundary, _, _}) ->
    %% One projection of one committed row: never copy leases, pending controls,
    %% cleanup closures, or application payloads into a diagnostic caller.
    %% Rejections are observed separately; they never mutate the CAS ledger.
    Match = [{{state, #{items => '$1', bytes => '$2', high_items => '$3',
                       high_bytes => '$4', cancelled => '$5',
                       lease_times => '$6'}}, [],
              [#{items => '$1', bytes => '$2', high_items => '$3',
                 high_bytes => '$4', cancelled => '$5',
                 lease_times => '$6'}]}],
    case project(Table, Match) of
        [] -> {error, unavailable};
        [Scalars] ->
            case observed_state(Table, Scalars) of
                {ok, Observed} -> {ok, occupancy(Observed, MaxItems, MaxBytes, Boundary)};
                {error, unavailable} = Error -> Error
            end
    end.

%% ponytail: CAS copies a bounded ledger on each update. Replace with a
%% segmented ledger only if measured admission cost requires it.
update(Queue = {Table, _, _, _, _, _, _}, Change) ->
    case safe_lookup(Table, state) of
        [] -> {error, unavailable};
        [{state, Before}] ->
            case Change(Before) of
                {return, Result} ->
                    return_result(Queue, Before, Result);
                {replace, Changed, Result} ->
                    Armed = prearm(Queue, Before, Changed),
                    After = Armed#{version := maps:get(version, Before) + 1},
                    Match = [{{state, '$1'},
                              [{'=:=', '$1', {const, Before}}],
                              [{const, {state, After}}]}],
                    case replace(Table, Match) of
                        unavailable -> {error, unavailable};
                        0 -> update(Queue, Change);
                        1 ->
                            finish(Queue, After, Result)
                    end
            end
    end.

return_result(_, _, {error, empty} = Result) -> Result;
return_result(_, _, {error, nil} = Result) -> Result;
return_result(Queue = {Table, _, _, _, _, _, _}, State, Result) ->
    case is_rejection(Result) of
        true ->
            case count_rejection(Table) of
                unavailable -> {error, unavailable};
                _ -> emit(Queue, State, Result), Result
            end;
        false -> emit(Queue, State, Result), Result
    end.

is_rejection({error, {overloaded, _}}) -> true;
is_rejection({error, {item_too_large, _}}) -> true;
is_rejection({error, closed}) -> true;
is_rejection(_) -> false.

count_rejection(Table) ->
    try ets:update_counter(Table, rejected, {2, 1})
    catch error:badarg ->
        case ets:info(Table) of
            undefined -> unavailable;
            _ -> erlang:error(badarg)
        end
    end.

%% Only observations merge the independent counter. It is never copied back
%% into the ledger or included in a state CAS match specification.
observed_state(Table, State) ->
    case safe_lookup(Table, rejected) of
        [{rejected, Count}] -> {ok, State#{rejected => Count}};
        [] -> {error, unavailable}
    end.

%% Do not call user telemetry handlers while the owner holds an odd epoch.
%% A synchronous handler could otherwise re-enter close_target and wait on
%% its own unfinished registry write. Emit once, after the even-epoch CAS.
finish(_, _, registry_started) -> registry_started;
finish(_, _, {target_closing, _} = Result) -> Result;
finish(Queue = {_, _, _, _, _, _, Wake}, State, {published, Id, Notify}) ->
    %% The payload is already durable in the owner-owned table. A producer
    %% killed here cannot strand capacity; the owner's recovery tick drains it.
    case Notify of true -> Wake(); false -> nil end,
    emit(Queue, State, admitted),
    {ok, Id};
finish(Queue, State, {released, Cleanup}) ->
    Cleanup(),
    emit(Queue, State, cancelled),
    nil;
finish(Queue, State, {recovered, Cleanups}) ->
    lists:foreach(fun(none) -> ok; (Cleanup) -> Cleanup() end, Cleanups),
    emit(Queue, State, cancelled),
    nil;
finish(Queue, State, {recovery_tick, Cleanups}) ->
    %% Cancel only after the idle fence commits. A foreign publication after
    %% that commit owns its separate prearm; cancellation cannot remove it.
    case maps:get(recovery_armed, State) of
        false -> stop_recovery_timer(Queue);
        true -> ok
    end,
    lists:foreach(fun(none) -> ok; (Cleanup) -> Cleanup() end, Cleanups),
    emit(Queue, State, cancelled),
    nil;
finish(Queue, State, Result) ->
    emit(Queue, State, Result),
    Result.

occupancy(State, MaxItems, MaxBytes, Boundary) ->
    Now = erlang:monotonic_time(millisecond),
    %% O(outstanding leases), but only compact metadata is copied/projected.
    %% Dormant cleanup has no timestamp; running and retained work still does.
    %% Keep producer timestamps, even when CAS/publication order differs.
    Oldest = maps:fold(fun(_, At, Min) -> min(At, Min) end,
                      Now, maps:get(lease_times, State)),
    {occupancy, Boundary, maps:get(items, State), maps:get(bytes, State), MaxItems, MaxBytes,
     maps:get(high_items, State), maps:get(high_bytes, State),
     maps:get(rejected, State), maps:get(cancelled, State),
     max(0, Now - Oldest)}.

emit({_, _, _, _, _, false, _}, _, _) -> nil;
emit({Table, _, MaxItems, MaxBytes, Boundary, true, _}, State, Result) ->
    Outcome = case Result of
        {error, {overloaded, _}} -> queue_rejected;
        {error, {item_too_large, _}} -> queue_rejected;
        {error, closed} -> queue_rejected;
        _ -> queue_changed
    end,
    case observed_state(Table, State) of
        {ok, Observed} ->
            beryl_telemetry_ffi:execute(
                {queue_occupancy, occupancy(Observed, MaxItems, MaxBytes, Boundary), Outcome});
        {error, unavailable} -> nil
    end.

safe_lookup(Table, Key) ->
    try ets:lookup(Table, Key)
    catch error:badarg -> []
    end.

project(Table, Match) ->
    try ets:select(Table, Match)
    catch error:badarg ->
        %% Only owner/table loss is a missing queue, not a bad match spec.
        case ets:info(Table) of
            undefined -> [];
            _ -> erlang:error(badarg)
        end
    end.

replace(Table, Match) ->
    try ets:select_replace(Table, Match)
    catch error:badarg ->
        %% A bad match specification must not masquerade as an owner exit.
        case ets:info(Table) of
            undefined -> unavailable;
            _ -> erlang:error(badarg)
        end
    end.
