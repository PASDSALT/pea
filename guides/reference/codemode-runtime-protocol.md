# Codemode runtime protocol v1

A codemode runtime is an external executable that evaluates JavaScript inside a
sandbox. `Pea.Codemode.Runtime` returns the command that launches the
executable, and `Pea.Tool.Codemode` spawns one runtime process per script
execution. `Pea.Codemode.ConformanceTest` asserts this protocol against a
runtime implementation.

## Transport

- The client writes one UTF-8 JSON request per line (`\n`-delimited) to the
  runtime's `stdin`.
- The runtime writes one UTF-8 JSON response per line to `stdout`, in request
  order.
- Blank input lines are ignored.
- `stderr` is reserved for the runtime's own diagnostics and is not parsed as
  protocol traffic.

```text
→ {"init": {"prelude": "({flush() { return \"[]\" }})", "timeout_ms": 1000, "memory_mb": 64}}
← {"ok": {"protocol": 1, "engine": "quickjs-ng v0.17.0"}}
→ {"call": {"method": "flush", "arg": null}}
← {"ok": []}
```

## Requests

Each request is a JSON object with exactly one top-level key, `"init"` or
`"call"`:

```json
{"init": {"prelude": "<js source>", "timeout_ms": 1000, "memory_mb": 64}}
{"call": {"method": "start", "arg": {"code": "return 1"}}}
```

- `"init"` must be the first request and may be sent only once.
  - `"prelude"` (string, required) — JavaScript source evaluated during
    initialization.
  - `"timeout_ms"` (non-negative integer, required) — per-request execution
    deadline in milliseconds.
  - `"memory_mb"` (non-negative integer, required) — VM heap ceiling in
    megabytes.
- `"call"` invokes a method on the prelude's completion value.
  - `"method"` (string, required) — property name on the prelude object.
  - `"arg"` (any JSON value, optional) — argument passed to the method; defaults
    to `null` when omitted.

## Responses

Each request produces exactly one JSON object with one top-level key:

```text
{"ok": <json>}       # init: {"protocol": 1, "engine": "<name> <version>"}
                     # call: the value flush() returned, parsed as JSON
{"error": "<text>"}  # request failed; the VM remains usable for subsequent requests
{"trap": "<text>"}   # VM terminated; the runtime exits with a non-zero status
```

If `flush()` returns a string that is not valid JSON, the runtime returns that
string as the `"ok"` value.

## Prelude

The prelude is evaluated as a classic script during `"init"`. Its completion
value must be an object whose properties are callable methods, including a
zero-argument `flush()` method:

```js
({
  out: [],
  echo(json) { this.out.push(JSON.parse(json)); },
  flush() { const s = JSON.stringify(this.out); this.out = []; return s; }
})
```

If the prelude fails to parse or throws an exception during evaluation, the
runtime responds with a `"trap"` and exits with a non-zero status:

```text
→ {"init": {"prelude": "(", "timeout_ms": 1000, "memory_mb": 64}}
← {"trap": "prelude failed: SyntaxError: unexpected token in expression: ''\n    at prelude.js:1:2\n"}
```

## Calls

For each `"call"` request, the runtime executes these steps in order:

1. Invokes `value[method](arg)`, passing `arg` serialized as a JSON string.
2. Drains the ECMAScript Promise job queue until no microtasks remain.
3. Invokes `value.flush()` and parses its return string as JSON for the `"ok"`
   response.

The return value of `value[method](arg)` itself is ignored.

```text
→ {"call": {"method": "echo", "arg": {"a": 1}}}
← {"ok": [{"a": 1}]}
```

If `method` does not exist on the prelude object or throws an uncaught
exception, the runtime skips `flush()` and returns an `"error"` containing the
error's string representation and stack trace (when available):

```text
→ {"call": {"method": "boom", "arg": "x"}}
← {"error": "TypeError: no \"x\"\n    at boom (prelude.js:4:44)\n"}
```

## Protocol errors

Malformed or out-of-order requests return an `"error"` response and leave the
runtime open for subsequent requests:

```text
not json                                   # {"error": "invalid request: ..."}
{"call": {"method": "echo"}}               # before init: {"error": "send init first"}
{"init": {"prelude": "({})"}}              # {"error": "init needs a \"timeout_ms\" integer"}
{"init": {...}}                            # after init: {"error": "init was already sent"}
{"init": {...}, "call": {...}}             # {"error": "request needs exactly one of \"init\" or \"call\""}
```

If an `"init"` request is rejected with `"error"` due to a missing field, the
runtime remains uninitialized and accepts a subsequent `"init"`.

## Resource limits

- `timeout_ms` applies independently to each request, including `"init"`.
  Exceeding `timeout_ms` produces `{"trap": "timeout"}` and terminates the
  runtime with a non-zero exit status:

  ```text
  → {"call": {"method": "spin", "arg": null}}
  ← {"trap": "timeout"}
  ```

- `memory_mb` caps total VM memory. Exceeding `memory_mb` produces either a
  catchable JS error, a `"trap"`, or a non-zero process exit, depending on the
  engine.
- Excessive recursion produces either a catchable `RangeError` or a `"trap"`,
  depending on the engine.

## Global environment

Scripts have access only to standard ECMAScript built-in globals. The runtime
removes host and WinterCG globals before evaluating the prelude, including
`console`, `setTimeout`, `setInterval`, `queueMicrotask`, `fetch`, `require`,
`process`, `Deno`, `WebAssembly`, and module loaders.

## Process exit

- When `stdin` reaches EOF, the runtime exits with status `0`.
- After emitting a `"trap"` response, the runtime exits with a non-zero status.
