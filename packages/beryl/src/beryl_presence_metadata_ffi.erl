-module(beryl_presence_metadata_ffi).
-export([normalize/2]).

%% Private to presence.gleam. gleam_json 3.1 uses OTP's decoder and represents
%% Json as encoded iodata, not an AST. Its typed API cannot patch an object or
%% encode decoded values with a per-field depth limit in a single traversal.
%%
%% Return Result(Option(Json), Nil): {ok, none} means a valid non-object, whose
%% original Json must be retained by Gleam. Only syntax errors (as handled by
%% gleam_json) and depth overflow become {error, nil}; other failures propagate.
%% Pure, synchronous operation: no processes, resources, or retained state.
-spec normalize(binary(), binary()) ->
    {ok, none | {some, iodata()}} | {error, nil}.
normalize(Encoded, Reference) ->
    try
        case json:decode(Encoded) of
            Object when is_map(Object) ->
                %% Decode first for native first-wins duplicate-key semantics.
                %% Discard even an over-deep old reference before validation.
                Fields = maps:to_list(maps:remove(<<"phx_ref">>, Object)),
                Entries = Fields ++ [{<<"phx_ref">>, Reference}],
                Json = json:encode_key_value_list(Entries, encoder(64)),
                {ok, {some, Json}};
            _ ->
                {ok, none}
        end
    catch
        error:unexpected_end -> {error, nil};
        error:{invalid_byte, _Byte} -> {error, nil};
        error:{unexpected_sequence, _Sequence} -> {error, nil};
        throw:metadata_depth_exceeded -> {error, nil}
    end.

%% Each remaining field gets the same 64-container budget as
%% wire.dynamic_to_json; the outer metadata object consumes none of it.
%% Keys and scalar leaves do not consume depth, including at depth zero.
-spec encoder(non_neg_integer()) -> json:encoder().
encoder(Depth) ->
    fun(Value, _Recur) -> encode(Value, Depth) end.

-spec encode(json:decode_value(), non_neg_integer()) -> iodata().
encode(Value, 0) when is_map(Value); is_list(Value) ->
    throw(metadata_depth_exceeded);
encode(Value, Depth) when is_map(Value) ->
    %% Match Gleam dict.to_list order, including for large maps. Do not insert
    %% phx_ref into the map: the existing canonical form appends it last.
    json:encode_key_value_list(maps:to_list(Value), encoder(Depth - 1));
encode(Value, Depth) when is_list(Value) ->
    json:encode_list(Value, encoder(Depth - 1));
encode(Value, _Depth) ->
    %% The native decoder produces only JSON scalars here. These are the same
    %% OTP encoders gleam_json uses, preserving integer versus float kinds,
    %% escaping, null, booleans, and empty containers without unsafe casts.
    json:encode_value(Value, fun json:encode_value/2).
