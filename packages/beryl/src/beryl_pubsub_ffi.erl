-module(beryl_pubsub_ffi).
-export([start_pg_scope/1, start_memberships/2,
         registered_scope/1, is_local_pid/1,
         try_pg_join/3, try_pg_leave/3, try_pg_local_members/2,
         new_readiness/0, publish_readiness/2, clear_readiness/1,
         query_members/4, query_local_members/4,
         scoped_to_message/1,
         new_membership_intent/0, set_membership_intent/3,
         take_membership_intent/1, drain_membership_intent/1]).

new_membership_intent() ->
    %% Both tables die with the producer. Only desired membership is
    %% authoritative; the public table permits the sole consumer to acknowledge
    %% exact delta versions, never to change desired membership.
    Table = ets:new(?MODULE, [set, protected, {read_concurrency, true}]),
    Delta = ets:new(beryl_pubsub_intent_delta, [set, public]),
    {Table, self(), {atomics:new(1, []), Delta}}.

set_membership_intent({Table, Owner, {Notify, Delta}}, Topic, Joined)
        when Owner =:= self(), is_binary(Topic), is_boolean(Joined) ->
    %% Publish BEFORE the authoritative write, not as a later hint increment.
    %% A consumer that sees this before commit retains a mismatching delta.
    %% Fresh references also distinguish same-topic ABA updates.
    true = ets:insert(Delta, {Topic, make_ref(), Joined}),
    case Joined of
        true -> ets:insert(Table, {Topic});
        false -> ets:delete(Table, Topic)
    end,
    atomics:compare_exchange(Notify, 1, 0, 1) =:= ok.

take_membership_intent({Table, _Owner, {Notify, Delta}}) ->
    %% Full reconciliation for a new consumer or replacement intent. Capture
    %% versions BEFORE desired state; never acknowledge a newer raced version
    %% or a prepublished update missing from this snapshot.
    atomics:put(Notify, 1, 0),
    try
        Entries = ets:tab2list(Delta),
        Topics = [Topic || {Topic} <- ets:tab2list(Table)],
        Desired = maps:from_list([{Topic, true} || Topic <- Topics]),
        lists:foreach(fun({Topic, _, _} = Entry) ->
            acknowledge_intent(Delta, Entry, maps:is_key(Topic, Desired))
        end, Entries),
        live_intent_result(Table, Topics)
    catch error:badarg -> {error, nil}
    end.

drain_membership_intent({Table, _Owner, {Notify, Delta}}) ->
    %% Clear BEFORE capturing delta or reading desired: a concurrent commit
    %% queues another wake even if this drain cannot yet observe its intent.
    atomics:put(Notify, 1, 0),
    try
        Changes = lists:map(fun({Topic, _, _} = Entry) ->
            Joined = ets:member(Table, Topic),
            acknowledge_intent(Delta, Entry, Joined),
            {Topic, Joined}
        end, ets:tab2list(Delta)),
        %% Even an empty delta must not turn a dead desired table into success.
        live_intent_result(Table, Changes)
    catch error:badarg -> {error, nil}
    end.

acknowledge_intent(Delta, {Topic, Version, Joined}, Joined) ->
    %% Key-bound match specification: exact conditional deletion is O(1) per
    %% topic in this set, not a whole-table scan or an unconditional delete.
    ets:select_delete(Delta, [{{Topic, '$1', '$2'},
        [{'=:=', '$1', {const, Version}}, {'=:=', '$2', {const, Joined}}],
        [true]}]),
    ok;
acknowledge_intent(_Delta, _Entry, _CurrentJoined) ->
    %% The producer may be between delta publication and desired commit.
    %% Return current desired state, but leave this version for the next wake.
    ok.

live_intent_result(Table, Value) ->
    case ets:info(Table, owner) of
        undefined -> {error, nil};
        _Owner -> {ok, Value}
    end.

start_pg_scope(Scope) ->
    try beryl_pubsub_supervisor:start_scope(Scope) of
        {ok, Registry} -> {ok, Registry};
        {error, Reason} -> {error, Reason}
    catch
        %% Only OTP call exits are operational failures. Defects still raise.
        exit:{_, {gen_server, call, _}} = Reason -> {error, Reason}
    end.

start_memberships(Scope, Endpoints) ->
    case 'beryl@pubsub_membership':start(Scope) of
        {ok, {started, Pid, Registry}} ->
            %% This child-start callback runs in the scope supervisor, the sole
            %% writer. Publish the exact actor-created handle before returning
            %% the pid to OTP. A single slot replaces the previous incarnation.
            true = ets:insert(Endpoints, {endpoint, Pid, Registry}),
            {ok, Pid};
        {error, Reason} -> {error, Reason}
    end.

registered_scope(Scope) ->
    case whereis(Scope) of
        undefined -> {error, nil};
        Pid -> {ok, Pid}
    end.

is_local_pid(Pid) ->
    is_pid(Pid) andalso node(Pid) =:= node().

try_pg_join(Scope, Group, Pid) ->
    try pg:join(Scope, Group, Pid), {ok, nil}
    catch
        exit:{_, {gen_server, call, _}} = Reason -> {error, {exit, Reason}};
        error:badarg -> {error, {error, badarg}}
    end.

try_pg_leave(Scope, Group, Pid) ->
    try pg:leave(Scope, Group, Pid), {ok, nil}
    catch
        exit:{_, {gen_server, call, _}} = Reason -> {error, {exit, Reason}};
        error:badarg -> {error, {error, badarg}}
    end.

try_pg_local_members(Scope, Group) ->
    pg_members(Scope, Group, fun pg:get_local_members/2).

%% Unnamed and protected: only the registry writes it, and handles retain the
%% actual table id across pg restarts. Registry death deletes it automatically.
%% pg itself uses the scope atom as a named ETS table, so do not reuse that name.
new_readiness() ->
    ets:new(?MODULE, [set, protected, {read_concurrency, true}]).

publish_readiness(Table, PgPid) ->
    true = ets:insert(Table, {ready, PgPid}),
    nil.

clear_readiness(Table) ->
    true = ets:delete(Table, ready),
    nil.

query_members(Scope, Table, Registry, Group) ->
    query_members(Scope, Table, Registry, Group, fun pg:get_members/2).

query_local_members(Scope, Table, Registry, Group) ->
    query_members(Scope, Table, Registry, Group, fun pg:get_local_members/2).

query_members(Scope, Table, Registry, Group, Get) ->
    case ready_generation(Table, Registry) of
        {ok, PgPid} ->
            case whereis(Scope) of
                PgPid ->
                    try Get(Scope, Group) of
                        Members ->
                            checked_members(Scope, Table, Registry, PgPid, Members)
                    catch error:badarg ->
                        {error, {pg_unavailable, {error, badarg}}}
                    end;
                _ -> {error, scope_recovering}
            end;
        {error, Reason} -> {error, Reason}
    end.

checked_members(Scope, Table, Registry, PgPid, Members) ->
    %% Re-read the same table id, owner, and marker. Neither a new registry
    %% nor a new, not-yet-replayed pg process may turn this into an empty success.
    case ready_generation(Table, Registry) of
        {ok, PgPid} ->
            case whereis(Scope) of
                PgPid -> {ok, Members};
                _ -> {error, scope_recovering}
            end;
        {ok, _OtherGeneration} -> {error, scope_recovering};
        {error, Reason} -> {error, Reason}
    end.

ready_generation(_Table, Registry) when node(Registry) =/= node() ->
    {error, registry_unavailable};
ready_generation(Table, Registry) ->
    case is_process_alive(Registry) of
        false -> {error, registry_unavailable};
        true ->
            try
                case ets:info(Table, owner) of
                    Registry ->
                        case ets:lookup(Table, ready) of
                            [{ready, PgPid}] when is_pid(PgPid) -> {ok, PgPid};
                            _ -> {error, scope_recovering}
                        end;
                    undefined -> {error, scope_recovering};
                    _OtherOwner -> {error, registry_unavailable}
                end
            catch
                %% The original registry can die between the owner and marker
                %% reads. Only that table-lifetime race is a recoverable badarg.
                error:badarg ->
                    case is_process_alive(Registry) of
                        true -> {error, scope_recovering};
                        false -> {error, registry_unavailable}
                    end
            end
    end.

pg_members(Scope, Group, Get) ->
    %% pg itself returns [] when its table is absent. Do not mistake that
    %% recovery state for a successful empty topic. Check the generation too.
    case whereis(Scope) of
        undefined -> {error, {scope_unavailable, Scope}};
        Pid ->
            try Get(Scope, Group) of
                Members ->
                    case whereis(Scope) of
                        Pid -> {ok, Members};
                        _ -> {error, {scope_changed, Scope}}
                    end
            catch error:badarg -> {error, {error, badarg}}
            end
    end.

scoped_to_message({_Scope, Topic, Event, Payload, From}) ->
    {message, Topic, Event, Payload, From}.
