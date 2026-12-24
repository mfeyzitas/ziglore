# Error responses without a request id carry `"id": null`, which the schema forbids

- Severity: low
- Status: fixed
- Location: `src/rpc.zig:54`, `src/rpc.zig:75`, `src/rpc.zig:77`, `src/rpc.zig:82` (callers that pass `.null`), `src/rpc.zig:167` (`writeError`)

## Problem

If the server cannot read the id of a message, it answers with `"id":null`. This is
the JSON-RPC 2.0 rule. MCP 2026-07-28 changed it: in `JSONRPCErrorResponse` the
`id` is optional and its type is `RequestId`, which is `string | integer`. A null id
is not valid; the field must be absent.

Sources: the "Error Responses" block in `basic/index.md`
(`id?: string | number;`) and `schema/2026-07-28/schema.json`
(`"required": ["error", "jsonrpc"]`, `RequestId: {"type": ["string", "integer"]}`).

The test "malformed messages get an error and do not end the server"
(`src/rpc.zig:269`) expects the null id, so it confirms the wrong output.

## Reproduction

```
printf '{"jsonrpc":\n[]\n{"jsonrpc":"2.0","id":null,"method":"tools/list"}\n' | ziglore 2>/dev/null
```

Observed:

```
{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}
{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Expected a JSON object"}}
{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"The id must be a string or an integer"}}
```

Each line was checked against `JSONRPCErrorResponse` of the official schema with
the Python package `jsonschema` 2020-12:

```
schema: ["None is not of type 'string', 'integer' @ id"]
```

All other responses that were checked are valid: `DiscoverResultResponse`,
`ListToolsResultResponse`, `CallToolResultResponse` (success and `isError`),
`UnsupportedProtocolVersionError`, and an error with a normal id.

## Why it matters

A client that validates messages strictly can treat the reply as a protocol error
and close the connection, instead of reporting the parse error. Claude Code 2.1.357
connects without a problem, so the effect today is small.

## Suggested fix

Make the id of `writeError` optional (`?json.Value`) and leave the field out when it
is null. `std.json.Stringify` has the option `emit_null_optional_fields = false` for
this. Update the expected strings in the test at `src/rpc.zig:279`.

## Resolution

The id of `writeError` is optional, and `writeMessage` leaves out optional fields that
are null. The test "malformed messages get an error and do not end the server" now
expects responses without an `id` field.
