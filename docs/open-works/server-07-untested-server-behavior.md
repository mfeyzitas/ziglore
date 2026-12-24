# Tests do not cover `tools/list`, the long-message path, the size caps, or `isError` on the wire

- Severity: low
- Status: fixed
- Location: tests in `src/rpc.zig:216-294` and `src/tools.zig:196-258`; the untested code is `src/rpc.zig:53-61`, `src/rpc.zig:114-122`, `src/rpc.zig:134`, `src/tools.zig:130-132`, `src/tools.zig:146-150`, `src/tools.zig:156`, `src/docs.zig:91-106`

## Problem

All 26 tests pass, but several behaviors that PLAN.md names can be broken with no
test that fails. This was checked with mutations: change one thing in a copy of the
source, run `zig build test`, and see if a test fails.

| Change in the copy | Result of `zig build test` |
|---|---|
| `tools/list` result without `ttlMs` and `cacheScope` (both are required by the spec) | pass |
| `tools/list` returns an empty `tools` array | pass |
| `required` removed from the input schema of `show` | pass |
| No "Message too long" response for a message over the limit | pass |
| The server stops after a message over the limit | pass |
| `show` does not cut a declaration at `max_result_bytes` | pass |
| `show` does not cut a section at `max_result_bytes` | pass |
| `isError` is always `false` in the `tools/call` result | pass |
| `limit` 50 is rejected (`>=` in place of `>`) | pass |
| The indentation of nested subsections is always 0 | pass |
| The second entry of `langref_paths` (the Homebrew layout) is removed | pass |
| The request arena is never reset | pass |
| No flush after each response | pass |

The first 10 rows are the important ones; they need only a few lines of test each.
The last 3 rows are hard to test with the present structure and are listed for
completeness. No successful `tools/list` request exists in any test, so the tool
definitions, which the model reads, are never serialized under test.

No test was found that passes for a wrong reason, with one exception: the test
"malformed messages get an error and do not end the server" expects `"id":null`,
which the specification forbids (see `server-02-error-id-null.md`).

For comparison, these mutations were caught: non-object `arguments` rejected, the
doc summary line removed from `search_std`, and the `langref:` prefix not removed.

## Reproduction

For each row (`$M` is an empty scratch directory, `$C` a scratch cache directory):

```
cp -R src build.zig build.zig.zon $M/
# edit one line in $M/src, for example in rpc.zig delete the two lines
#     .ttlMs = cache_ttl_ms,
#     .cacheScope = "public",
# of the tools/list result
cd $M && zig build test --prefix $M/out --cache-dir $C; echo "exit=$?"
```

Observed for each row marked "pass": no output and `exit=0`.

Log of the run (the labels are reworded for clarity):

```
SURVIVED (tests pass): tools/list loses ttlMs+cacheScope
SURVIVED (tests pass): tools/list returns empty tools
SURVIVED (tests pass): too-long message: no response written
SURVIVED (tests pass): too-long message: server stops
SURVIVED (tests pass): show: no size cap for declarations
SURVIVED (tests pass): show: no size cap for sections
killed: non-object arguments rejected (12 lines)
SURVIVED (tests pass): isError always false on the wire
SURVIVED (tests pass): limit boundary 50 rejected
SURVIVED (tests pass): langref second path dropped
SURVIVED (tests pass): serve never resets arena
SURVIVED (tests pass): no flush after each message
SURVIVED (tests pass): tool schema: required dropped
killed: search_std summary line removed (4 lines)
killed: show langref prefix not stripped (5 lines)
SURVIVED (tests pass): subsections indent
```

## Why it matters

The behaviors work today; each one was confirmed on the real binary. The risk is a
later change. A dropped `ttlMs` makes the result invalid for a strict client, a lost
size cap sends 100 KB into the context of the model, and a server that stops after
a long message looks like a crash.

## Suggested fix

Add tests in the present style (`expectOutput` and `expectCall`):

- `tools/list`: check that the output contains `"ttlMs":0,"cacheScope":"public"`
  and the 3 tool names with `"required"`.
- Long message: call `serve` with a `Reader.fixed` whose buffer is shorter than the
  first line, followed by a valid request; expect the error and then the normal
  result.
- Caps: a test document with a declaration and a section larger than
  `max_result_bytes`; expect the `[Cut:` line.
- `tools/call` with `show` and an unknown name; expect `"isError":true`.
- `limit` 1 and 50 accepted.

## Resolution

All 13 rows of the table are now caught. Each one was checked again with the mutation
on a copy; the unchanged copy passes.

| Change in the copy | Test that fails |
|---|---|
| `tools/list` without `ttlMs` and `cacheScope`, empty `tools`, `required` removed | "tools/list describes every tool" |
| No "Message too long" response, or the server stops after it | "a message that is too long gets an error and does not end the server" |
| `show` does not cut a declaration, or a section | "show cuts a large declaration and a large section, and says so" |
| `isError` is always `false` | "a mistake in a tool call is a result with isError" |
| `limit` 50 is rejected (also: 1 is rejected) | "the smallest and the largest limit are accepted" |
| The indentation of nested subsections is always 0 | "show indents the subsections of subsections" |
| The Homebrew entry of `langref_paths` is removed | "the language reference is found in both layouts, and is optional" (from server-04) |
| The request arena is never reset, or no flush after a response | "each response is flushed, and the memory of a large request is released" (from server-05) |

The flush after "Message too long" is a separate line and is covered too.

The test "the end of a list restores the indentation of the outer one" covers the row
"The list depth never goes down" of `docs-06-tests-miss-ranking-and-resolution.md`.

The logs, exit codes and the pipe errors in `src/main.zig` still have no unit test. See
`server-03-failure-messages-hide-cause.md` for the manual check.
