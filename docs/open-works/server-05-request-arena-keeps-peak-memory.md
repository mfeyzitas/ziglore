# One unusual message raises the memory use of the server until it exits

- Severity: low
- Status: fixed
- Location: `src/rpc.zig:50` (`arena_state.reset(.retain_capacity)`)

## Problem

The request arena is reset with `.retain_capacity`. In Zig 0.17.1 this mode keeps
one buffer as large as the total that the largest request used
(`std/heap/ArenaAllocator.zig`, `reset`). There is no upper limit.

A message is at most 1 MiB, but `std.json` can need more than 100 times the size of
the text for the parsed `json.Value` tree. A message with many nested arrays is the
worst case that was found. The parse is done before any check of the method, so the
content does not need to be a useful request.

## Reproduction

```
python3 /private/tmp/claude-501/s/780158971057/scratchpad/review-server/t/repro_memory.py <path to ziglore>
```

The script sends a valid `tools/list` request of 800 KB that has one extra
parameter with 400,000 nested arrays. It reads the resident set size with `ps`.

Observed (ReleaseSafe build of commit 919c391):

```
after 1 small request: 83 MB
after the odd request: 83 MB
after the same odd request again: 218 MB
after 1000 more small requests: 218 MB
```

The first odd request does not show in `ps`, because `reset` replaces the used
buffers with one new buffer whose pages are not touched yet. The second one touches
them, and they stay.

The largest peak that was measured for one message is 291 MB (1,048,566 `[` bytes
and a newline; `/usr/bin/time -l`).

For comparison, normal use does not grow: 20,000 `show` calls and 3,000
`search_std` calls with `limit` 50 on one connection left the size unchanged.

## Why it matters

The server is a process that stays open as long as the editor session. A client
that sends one large message makes it hold about 135 MB more for the rest of the
session. Only an unusual client does this, so the risk is low. The bound is about
300 MB; memory does not grow without limit.

## Suggested fix

Use `arena_state.reset(.{ .retain_with_limit = 1024 * 1024 })` or a similar small
limit. Normal requests need much less than that, so they keep the fast path.

## The script

The scratch directory can disappear, so this is the full script.

```python
import subprocess, sys
BIN = sys.argv[1]
META = '"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}'
small = ('{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{%s}}\n' % META).encode()
# A valid tools/list request of 800 KB: one extra parameter holds 400,000 nested arrays.
odd = ('{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"x":' + '[' * 400000 + ']' * 400000 + ',' + META + '}}\n').encode()
p = subprocess.Popen([BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
def rss(): return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(p.pid)])) // 1024
def send(data): p.stdin.write(data); p.stdin.flush(); return p.stdout.readline()
send(small); print("after 1 small request:", rss(), "MB")
send(odd); print("after the odd request:", rss(), "MB")
send(odd); print("after the same odd request again:", rss(), "MB")
for _ in range(1000): send(small)
print("after 1000 more small requests:", rss(), "MB")
p.stdin.close(); p.wait()
```

## Resolution

The arena is reset with `.retain_with_limit` of 2 MiB.

Reason for the value: the arena size was measured for 31 normal requests. The largest
one was `search_std` for `e` with `limit` 50, with 1.13 MB. Most need less than 0.1 MB.
So normal use still allocates nothing new after the first requests, and an unusual
message leaves at most 2 MiB behind.

Which messages cause the growth (size after 3 messages of 800 KB to 1 MB, ReleaseSafe;
83 MB before the first one):

| Content | Before | After |
|---|---|---|
| 1,000,000 `[`, never closed | 277 MB | 85 MB |
| 400,000 nested arrays | 218 MB | 84 MB |
| 400,000 numbers in one array | 170 MB | 85 MB |
| 150,000 nested objects | 168 MB | 85 MB |
| 300,000 empty objects in one array | 99 MB | 85 MB |
| one string of 1 MB | 85 MB | 85 MB |

`std.json` keeps each open array on a stack of values and gives each array its own
buffer, and an arena does not free the old copies when a list grows. So the number of
values and the nesting count, not the size of the text. That is why another message of
the same size can show a much smaller effect.

The peak while such a message is parsed is unchanged. It is limited by the message
size of 1 MiB.

The test "each response is flushed, and the memory of a large request is released"
measures the bytes that the server holds at each flush. It also fails if the arena is
never reset or if a response is not flushed, two rows of
`server-07-untested-server-behavior.md`.
