-module(beryl_connection_limit_ffi).
-export([cancel/3, first_cancelled/1, remove_cancelled/2,
         checkpoint_entries/1, remove_checkpoint_entry/2]).

%% The manager-owned public ordered_set contains only {cancelled, Ref} keys
%% with opaque Atomic values directly, never checkpoint state.
%% Concurrent publishers only insert; the serialized limiter drains and removes.
%% The manager retains the index across worker restarts; it has no heir.
%% Preserve the opaque rasa Atomic unchanged; Gleam owns token transitions.
-spec cancel(ets:table(), reference(), 'rasa@atomic':atomic()) ->
    {ok, boolean()} | {error, table_does_not_exist | access_denied}.
cancel(Table, Ref, Atomic) ->
    try ets:insert_new(Table, {{cancelled, Ref}, Atomic}) of
        Inserted -> {ok, Inserted}
    catch
        error:badarg -> table_error(Table)
    end.

-spec first_cancelled(ets:table()) ->
    {ok, none | {some, {reference(), 'rasa@atomic':atomic()}}}
    | {error, table_does_not_exist | access_denied}.
first_cancelled(Table) ->
    try
        %% Only the serialized limiter removes rows, so publishers cannot
        %% invalidate the key between first and lookup.
        case ets:first(Table) of
            '$end_of_table' -> {ok, none};
            {cancelled, Ref} = Key ->
                case ets:lookup(Table, Key) of
                    [{Key, Atomic}] ->
                        {ok, {some, {Ref, Atomic}}}
                end
        end
    catch
        error:badarg -> table_error(Table)
    end.

-spec remove_cancelled(ets:table(), reference()) ->
    {ok, nil} | {error, table_does_not_exist | access_denied}.
remove_cancelled(Table, Ref) ->
    try ets:delete(Table, {cancelled, Ref}) of
        true -> {ok, nil}
    catch
        error:badarg -> table_error(Table)
    end.

%% The worker owns this private set. Preserve typed keys and values exactly;
%% Gleam recovery validates which key/value constructors may occur together.
-spec checkpoint_entries(ets:table()) ->
    {ok, [{term(), term()}]} | {error, table_does_not_exist | access_denied}.
checkpoint_entries(Table) ->
    try ets:tab2list(Table) of
        Entries -> {ok, Entries}
    catch
        error:badarg -> table_error(Table)
    end.

%% Deleting an absent row is successful, like ets:delete/2.
-spec remove_checkpoint_entry(ets:table(), term()) ->
    {ok, nil} | {error, table_does_not_exist | access_denied}.
remove_checkpoint_entry(Table, Key) ->
    try ets:delete(Table, Key) of
        true -> {ok, nil}
    catch
        error:badarg -> table_error(Table)
    end.

-spec table_error(ets:table()) ->
    {error, table_does_not_exist | access_denied}.
table_error(Table) ->
    try ets:info(Table) of
        undefined -> {error, table_does_not_exist};
        _ -> {error, access_denied}
    catch
        error:badarg -> {error, table_does_not_exist}
    end.
