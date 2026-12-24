# Members of 17 generic types are listed under the name of one instantiation

- Severity: medium
- Status: fixed
- Location: `src/std_index.zig:197-232` (`nameEverything`), `src/std_index.zig:251-260` (`priorityOf`)

## Problem

The members of a namespace are listed under the first public name that reaches it.
`priorityOf` gives the same priority (`direct`) to two different things:

- the function that defines the struct: `pub fn Hmac(comptime Hash: type) type { return struct {...}; }`
- a constant that only uses it: `pub const HmacMd5 = Hmac(crypto.hash.Md5);`

So the order in the file decides. `HmacMd5` is on line 6 of `crypto/hmac.zig` and
`Hmac` is on line 16, and the methods of every HMAC get the name
`std.crypto.auth.hmac.HmacMd5.update`.

The rule for deprecated names makes a second case. `std.array_list.Managed` has the
doc comment "Deprecated.", so it is skipped, and `std.json.Array`
(`= std.array_list.Managed(Value)`) gives its name to all 53 members of the managed
array list.

Measured on the real library: 17 namespaces and 227 entries have the name of an
instantiation, although a public generic function defines them.

| Members are listed under | The generic type that defines them |
|---|---|
| `std.json.Array` (53) | `std.array_list.Managed`, `std.array_list.AlignedManaged` |
| `std.crypto.sign.ecdsa.EcdsaP256Sha256` (40) | `std.crypto.sign.ecdsa.Ecdsa` |
| `std.crypto.kem.hybrid.MlKem768X25519` (18) | `std.crypto.kem.hybrid.HybridKem` |
| `std.crypto.hash.sha3.Sha3_224` (8) | `std.crypto.hash.sha3.Keccak` |
| `std.crypto.hash.sha3.Shake128` (9) | `Shake`, `TurboShake`, `TurboShake128`, `TurboShake256` |
| `std.crypto.hash.blake2.Blake2b128` (11), `Blake2s128` (11) | `Blake2b`, `Blake2s` |
| `std.crypto.auth.hmac.HmacMd5` (8) | `std.crypto.auth.hmac.Hmac` |
| `std.hash.Crc32` (4) | `std.hash.crc.Generic` |
| `std.debug.Trace` (8) | `std.debug.ConfigurableTrace` |

The others: `CbcMacAes128`, `CmacAes128`, `CShake128`, `KMac128`, `TupleHash128`,
`HkdfSha256`, `Ip6ServiceBinding`.

Lookup is not affected: `show std.array_list.Managed.append` and
`show std.crypto.hash.sha3.Sha3_256.update` work. Only the names in search results
are affected.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call search_std '{"query":"toOwnedSlice","limit":3}' | grep -v '^    '
call search_std '{"query":"Hmac update","limit":3}' | grep -v '^    '
call search_std '{"query":"Managed append","limit":3}' | grep -v '^    '
call show '{"name":"std.array_list.Managed.append"}' | head -1
```

Observed:

```
std.ArrayList.toOwnedSlice (function, array_list.zig:748)
std.MultiArrayList.toOwnedSlice (function, multi_array_list.zig:228)
std.json.Array.toOwnedSlice (function, array_list.zig:131)

std.crypto.auth.hmac.HmacMd5.update (function, crypto/hmac.zig:62)

std.ArrayList.append (function, array_list.zig:1026)
std.DoublyLinkedList.append (function, DoublyLinkedList.zig:80)
std.HashMapUnmanaged.Managed (struct, hash_map.zig:693)

std.array_list.Managed.append (function, array_list.zig:290)
```

## Why it matters

- A search for a list method returns a `std.json` name. A model that wants a list
  does not connect `std.json.Array.toOwnedSlice` with `std.array_list.Managed`.
- The first hit for HMAC names MD5, which suggests a weak hash function.
- A search with the real type name fails: `Managed append` does not return
  `Managed.append`, because the path of the entry does not contain `Managed`. The
  same is true for `Sha3_256 update` and `HmacSha256 create`.

## Suggested fix

Add one priority level below `generic_wrapper`: a constant whose value is a call
(`tree.fullCall` on the init expression), an instantiation. Then the function that
defines the container wins over a constant that uses it, in any file order.

Decide the deprecated case on purpose: for `std.array_list.Managed` the options are
the deprecated name of the definition, or the name of a user (`std.json.Array`).
The name of the definition is the true one, and its doc comment says "Deprecated."

The priority order is applied only inside one namespace (`new_entries`). A name in
a namespace that the queue visits earlier still wins. Check the 17 cases above after
the change. This was not tested.

## Resolution

A constant whose value is a call has a new, lowest priority, and it is used only when the
whole library has no other name for the namespace. So the order of files and namespaces
does not matter. All 227 entries of the 17 namespaces moved to a generic type, for
example `std.crypto.auth.hmac.Hmac.update`. No other entry changed its name, and the
number of entries is the same.

A deprecated generic type wins over a use of it: the 53 members of the managed list are
now `std.array_list.Managed.*` and not `std.json.Array.*`. The name says what the type
is, and its doc comment says that it is deprecated.

`HmacSha256 create` still finds no entry with both words, because the members are listed
once. `show std.crypto.auth.hmac.sha2.HmacSha256.create` works.
