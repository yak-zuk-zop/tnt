-module(tnt_proto).

-include("tnt.hrl").
-include("tnt_int.hrl").

%% API: context
-export([
    build_context/0
]).

%% API: serialization
-export([
    decode/2,
    encode/2
]).

%% API: helpers
-export([
    next_sync/1,
    make_reply_ok/2,
    get_error/2,
    get_request_type/1
]).

%% API: requests
-export([
    request_auth/3,
    request_select/3,
    request_insert/2,
    request_replace/2,
    request_upsert/3,
    request_update/4,
    request_delete/3,
    request_call/2,
    request_eval/2,
    request_ping/0
]).

-ifdef(TEST).
-export([
    scramble/2
]).
-endif.

-export_type([
    request/0,
    request_type/0,
    space_id/0,
    index_id/0,
    tnt_tuple/0,
    key/0,
    sync/0,
    code/0,
    proto/0,
    operation/0,
    error_message/0
]).

%% Macros

-define(CHAP, <<"chap-sha1">>).
-define(MPACKOPTS, [
    {spec, old},
    {string, as_binary},
    {map_format, jsx}
]).

-define(IPROTO_CODE,         16#00).
-define(IPROTO_SYNC,         16#01).

-define(IPROTO_SERVER_ID,    16#02).
-define(IPROTO_TIMESTAMP,    16#04).
-define(IPROTO_SCHEMA_ID,    16#05).

-define(IPROTO_SPACE_ID,     16#10).
-define(IPROTO_INDEX_ID,     16#11).
-define(IPROTO_LIMIT,        16#12).
-define(IPROTO_OFFSET,       16#13).
-define(IPROTO_ITERATOR,     16#14).
-define(IPROTO_INDEX_BASE,   16#15).
-define(IPROTO_FETCH_POSITION, 16#1F). %% MP_BOOL
-define(IPROTO_KEY,          16#20).
-define(IPROTO_TUPLE,        16#21).
-define(IPROTO_FUNC_NAME,    16#22).
-define(IPROTO_USER_NAME,    16#23).
-define(IPROTO_SERVER_UUID,  16#24).
-define(IPROTO_CLUSTER_UUID, 16#25).
-define(IPROTO_EXPR,         16#27).
-define(IPROTO_OPS,          16#28).
-define(IPROTO_AFTER_POSITION, 16#2E). %% MP_STR
-define(IPROTO_AFTER_TUPLE,  16#2F). %% MP_ARRAY
-define(IPROTO_DATA,         16#30).
-define(IPROTO_ERROR_24,     16#31).
-define(IPROTO_POSITION,     16#35). %% MP_STR
-define(IPROTO_ERROR,        16#52).

-define(DEFAULT_SELECT_PARAMS, #{
    index_id => 0,
    iterator => ?ITERATOR_EQ,
    limit => ?SELECT_LIMIT,
    offset => 0
}).

%% Types

-type request_type() :: pos_integer().
-type request() :: {request_type(), Body :: binary()}.
-type space_id() :: pos_integer().
-type index_id() :: non_neg_integer().
-type tnt_tuple() :: msgpack:msgpack_term().
-type key() :: list().
-type sync() :: 1 .. 16#FFFFFFFF.
-type code() :: non_neg_integer().
-type proto() :: list({integer(), term()}).
-type operation() :: nonempty_list().
-type error_message() :: {Code :: pos_integer(), Msg :: iodata()} | {unknown, proto()}.
-type context() :: #context{}.

%%-- API: context -------------------------------------------------------------

-spec build_context() -> context().
build_context() ->
    #context{state = {initial, <<>>}, wait = 0}.

%%-- API: serialization -------------------------------------------------------

-spec decode(binary(), context()) -> Result when
    Result :: {ok, context(), binary()}
            | {wait | error, context()}.
decode(Chunk, #context{state = {initial, Prev}} = Ctx) ->
    Bin = <<Chunk/binary, Prev/binary>>,
    case msgpack:unpack_stream(Bin) of
        {N, Rest} when is_integer(N) ->
            case msgpack:unpack_stream(Rest, ?MPACKOPTS) of
                {error, incomplete} ->
                    {wait, Ctx#context{
                        state = {initial, Bin},
                        wait = N - byte_size(Rest)
                    }};
                {error, What} ->
                    {error, Ctx#context{msg = What}};
                {Hdr, BinBody} when is_list(Hdr) ->
                    CtxWithHdr = Ctx#context{
                        code = proplists:get_value(?IPROTO_CODE, Hdr),
                        sync = proplists:get_value(?IPROTO_SYNC, Hdr),
                        schema = proplists:get_value(?IPROTO_SCHEMA_ID, Hdr)
                    },
                    case msgpack:decode_start(BinBody, ?MPACKOPTS) of
                        {error, What} ->
                            {error, CtxWithHdr#context{msg = What}};
                        {continue, _} = State ->
                            {wait, CtxWithHdr#context{
                                state = State,
                                wait = N - byte_size(Rest)
                            }};
                        {Body, Tail} ->
                            {ok, CtxWithHdr#context{
                                state = complete,
                                msg = Body
                            }, Tail}
                    end
            end;
        {error, incomplete} ->
            {wait, Ctx#context{state = {initial, Bin}}};
        {error, What} ->
            {error, Ctx#context{msg = What}};
        {Result, _} ->
            {error, Ctx#context{msg = {unexpected, Result}}}
    end;
decode(Chunk, #context{state = {continue, State0}, wait = N} = Ctx) ->
    case msgpack:decode_continue(Chunk, State0) of
        {error, What} ->
            {error, Ctx#context{msg = What}};
        {continue, _} = State ->
            {wait, Ctx#context{
                state = State,
                wait = N - byte_size(Chunk)
            }};
        {Body, Tail} ->
            CtxUpd = Ctx#context{
                state = complete,
                msg = Body,
                wait = 0
            },
            {ok, CtxUpd, Tail}
    end;
decode(Chunk, #context{state = complete} = Ctx) ->
    {ok, Ctx, Chunk}.

-spec encode(request(), sync()) -> binary().
encode({ReqType, Body}, Sync) ->
    Head = msgpack:pack(
        [
            {?IPROTO_CODE, ReqType},
            {?IPROTO_SYNC, Sync}
        ],
        ?MPACKOPTS
    ),
    TotalSZ = msgpack:pack(byte_size(Head) + byte_size(Body)),
    <<TotalSZ/binary, Head/binary, Body/binary>>.

%%-- API: helpers -------------------------------------------------------------

-spec next_sync(sync()) -> sync().
next_sync(16#FFFFFFFF) -> 1;
next_sync(Sync) -> Sync + 1.

-spec get_error(code(), proto()) -> error_message().
get_error(Code, Body) ->
    case proplists:get_value(?IPROTO_ERROR_24, Body) of
        undefined ->
            case proplists:get_value(?IPROTO_ERROR, Body) of
                [_ | _] = ErrBox ->
                    ErrCode = proplists:get_value(?MP_ERROR_ERRCODE, ErrBox),
                    ErrStr  = proplists:get_value(?MP_ERROR_MESSAGE, ErrBox),
                    {ErrCode, ErrStr};
                _ ->
                    {unknown, Body}
            end;
        Str ->
            {Code band (?IPROTO_TYPE_ERROR - 1), Str}
    end.

-spec make_reply_ok(request_type(), proto()) -> term().
make_reply_ok(_Type, ?IPROTO_BODY_OK) ->
    ok;
make_reply_ok(Type, [{?IPROTO_DATA, [V]}]) when Type =/= ?REQUEST_TYPE_SELECT ->
    V;
make_reply_ok(_Type, [{?IPROTO_DATA, Body}]) ->
    Body.
%;
%%% TODO: ?????
%make_reply_ok(_Type, [{?IPROTO_DATA, Body}, {?IPROTO_POSITION, Pos}]) ->
%    {Body, Pos}.

-spec get_request_type(request()) -> request_type().
get_request_type({Type, _}) ->
    Type.

%%-- API: requests ------------------------------------------------------------

-spec request_auth(binary(), binary(), binary()) -> request().
request_auth(Username, Password, <<Salt:20/binary, _/binary>>) ->
    Hash1 = crypto:hash(sha, Password),
    Scramble = scramble(Salt, Hash1),
    make_request(?REQUEST_TYPE_AUTH, [
        {?IPROTO_TUPLE, [?CHAP, Scramble]},
        {?IPROTO_USER_NAME, Username}
    ]).

%%

-spec request_select(space_id(), key(), map()) -> request().
request_select(SpaceID, Key, Params0) ->
    Params = maps:merge(?DEFAULT_SELECT_PARAMS, Params0),
    Basic = [{?IPROTO_SPACE_ID, SpaceID}, {?IPROTO_KEY, Key}],
    Proto = build_select_proto(maps:to_list(Params), Basic),
    make_request(?REQUEST_TYPE_SELECT, Proto).

-spec request_insert(space_id(), tnt_tuple()) -> request().
request_insert(SpaceID, Tuple) ->
    make_request(?REQUEST_TYPE_INSERT, [
        {?IPROTO_SPACE_ID, SpaceID},
        {?IPROTO_TUPLE, Tuple}
    ]).

-spec request_replace(space_id(), tnt_tuple()) -> request().
request_replace(SpaceID, Tuple) ->
    make_request(?REQUEST_TYPE_REPLACE, [
        {?IPROTO_SPACE_ID, SpaceID},
        {?IPROTO_TUPLE, Tuple}
    ]).

-spec request_upsert(space_id(), tnt_tuple(), list(operation())) -> request().
request_upsert(SpaceID, Tuple, Ops) ->
    make_request(?REQUEST_TYPE_UPSERT, [
        {?IPROTO_SPACE_ID, SpaceID},
        {?IPROTO_TUPLE, Tuple},
        {?IPROTO_OPS, Ops}
    ]).

-spec request_update(space_id(), key(), list(operation()), index_id()) -> request().
request_update(SpaceID, Key, Ops, IndexID) ->
    make_request(?REQUEST_TYPE_UPDATE, [
        {?IPROTO_SPACE_ID, SpaceID},
        {?IPROTO_INDEX_ID, IndexID},
        {?IPROTO_KEY, Key},
        {?IPROTO_TUPLE, Ops}
    ]).

-spec request_delete(space_id(), key(), index_id()) -> request().
request_delete(SpaceID, Key, IndexID) ->
    make_request(?REQUEST_TYPE_DELETE, [
        {?IPROTO_SPACE_ID, SpaceID},
        {?IPROTO_INDEX_ID, IndexID},
        {?IPROTO_KEY, Key}
    ]).

%%

-spec request_call(binary(), tnt_tuple()) -> request().
request_call(Function, Args) ->
    make_request(?REQUEST_TYPE_CALL, [
        {?IPROTO_FUNC_NAME, Function},
        {?IPROTO_TUPLE, Args}
    ]).

-spec request_eval(binary(), tnt_tuple()) -> request().
request_eval(Expr, Args) ->
    make_request(?REQUEST_TYPE_EVAL, [
        {?IPROTO_EXPR, Expr},
        {?IPROTO_TUPLE, Args}
    ]).

-spec request_ping() -> request().
request_ping() ->
    make_request(?REQUEST_TYPE_PING, []).

%%-- internals ----------------------------------------------------------------

-spec make_request(Type :: pos_integer(), Proto :: proto()) -> request().
make_request(Type, Proto) ->
    {Type, msgpack:pack(Proto, ?MPACKOPTS)}.

-spec scramble(binary(), binary()) -> binary().
scramble(Salt, Hash1) ->
    Hash2 = crypto:hash(sha, Hash1),
    HashFinal = crypto:hash(sha, <<Salt/binary, Hash2/binary>>),
    crypto:exor(Hash1, HashFinal).

build_select_proto([], Proto) ->
    lists:reverse(Proto);
build_select_proto([{index_id, V} | Rest], Proto) ->
    build_select_proto(Rest, [{?IPROTO_INDEX_ID, max(0, V)} | Proto]);
build_select_proto([{iterator, V} | Rest], Proto) ->
    build_select_proto(Rest, [{?IPROTO_ITERATOR, V} | Proto]);
build_select_proto([{limit, V} | Rest], Proto) ->
    build_select_proto(Rest, [{?IPROTO_LIMIT, max(1, min(?SELECT_LIMIT, V))} | Proto]);
build_select_proto([{offset, V} | Rest], Proto) ->
    build_select_proto(Rest, [{?IPROTO_OFFSET, max(0, V)} | Proto]);
build_select_proto([{next, [_ | _] = V} | Rest], Proto) ->
    build_select_proto(Rest, [{?IPROTO_AFTER_TUPLE, V} | Proto]);
build_select_proto([_ | Rest], Proto) ->
    build_select_proto(Rest, Proto).

%build_select_proto([{fetch_pos, V} | Rest], Proto0) ->
%    Proto = case V of
%        true ->
%            [{?IPROTO_FETCH_POSITION, true} | Proto0];
%        _ ->
%            Proto0
%    end,
%    build_select_proto(Rest, Proto).
