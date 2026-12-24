# A long query blocks the server, and the reply ignores the size cap

- Severity: medium
- Status: fixed
- Location: `src/tools.zig:81`, `src/tools.zig:99` (no length check on `query`), `src/tools.zig:86`, `src/tools.zig:104`, `src/tools.zig:137`, `src/rpc.zig:128` (the input is copied into the reply)

## Problem

`search_std` and `search_langref` accept a query of any length up to the 1 MiB
message limit. The cost of a search grows with the number of words and with the
length of each word, and each of the 19,369 declarations is scored against every
word. The request loop is sequential, so nothing else is answered during that time.

The loop reads stdin only between requests. If the client gives up and closes both
pipes, the server does not see it and keeps computing.

The replies "No ... matches", "Nothing is named" and "Unknown tool" copy the whole
input back. `max_result_bytes` (40,000) is applied only to the text of `show`, so
these replies can be much larger than the cap.

## Reproduction

The binary is a ReleaseSafe build of commit 919c391.

```
python3 /private/tmp/claude-501/s/780158971057/scratchpad/review-server/t/repro_long_query.py <path to ziglore>
```

The script sends three `search_std` calls on one connection: 2,000 one-letter
words, one word of 100,000 letters, and 500,000 one-letter words. After the third
one it closes stdin and stdout and waits 20 seconds.

Observed:

```
search_std, query of 4000 bytes: 2.1 s, response of 1332 bytes
search_std, query of 100000 bytes: 3.4 s, response of 100268 bytes
20 s after the client closed both pipes: exit code None | cpu time 0:25.36
```

Other measurements on the same build, one request each:

| Tool | Query | Time |
|---|---|---|
| `search_std` | 200 different words, 1,489 bytes | 0.33 s |
| `search_std` | 3,000 different words, 25,889 bytes | 4.6 s |
| `search_std` | 1 word of 1,048,000 letters | 37 s |
| `search_std` | 349,000 two-letter words | more than 50 s (stopped) |
| `search_langref` | 349,000 two-letter words | more than 50 s (stopped) |

A Debug build is about 10 times slower.

## Why it matters

A normal query of a few words takes less than 10 ms, so normal use is not affected.
A model that pastes a paragraph or a compiler error as the query gets a slow answer.
A faulty client can make the server useless for minutes with one valid request, and
the process continues to use one CPU core after the client is gone. A reply of
100 KB also defeats the purpose of `max_result_bytes`, which is to protect the
context window of the model.

## Suggested fix

- Reject a query that is longer than a small limit (for example 200 bytes or 16
  words) with an `isError` result that states the limit. Add `maxLength` to the
  input schemas.
- In the three messages that quote the input, quote at most about 100 bytes of it
  (`langref.truncateUtf8` does this already).

## Resolution

`call` in `src/tools.zig` rejects a `query` or a `name` above 200 bytes with an
`isError` result that states the length and the limit, and the input schemas have
`maxLength`. The replies "No ... matches" and "Nothing is named" therefore quote at
most 200 bytes. A separate limit on the number of words is not necessary: 200 bytes
hold at most 100 words, and the slowest such query takes about 0.2 s in a ReleaseSafe build.

Not changed here: "Unknown tool" in `src/rpc.zig` still quotes the whole name. The
size of a message limits it, and it costs no computation.

## The script

The scratch directory can disappear, so this is the full script.

```python
import subprocess, time, json, sys
BIN = sys.argv[1]
META = '"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}'
def call(i, tool, query):
    return ('{"jsonrpc":"2.0","id":%d,"method":"tools/call","params":{"name":"%s","arguments":{"query":%s},%s}}\n' % (i, tool, json.dumps(query), META)).encode()
p = subprocess.Popen([BIN], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
for tool, query in [("search_std", "w " * 2000), ("search_std", "a" * 100_000), ("search_std", "w " * 500_000)]:
    t = time.time(); p.stdin.write(call(1, tool, query)); p.stdin.flush()
    if len(query) < 1_000_000:
        line = p.stdout.readline()
        print("%s, query of %d bytes: %.1f s, response of %d bytes" % (tool, len(query), time.time() - t, len(line)))
# The client gives up on the last request and disconnects.
p.stdin.close(); p.stdout.close(); time.sleep(20)
print("20 s after the client closed both pipes: exit code", p.poll(), "| cpu time", subprocess.check_output(["ps", "-o", "time=", "-p", str(p.pid)]).decode().strip())
p.kill()
```
