// The codemode prelude. A codemode runtime evaluates this file once, at init,
// and keeps the object it evaluates to. Pea calls its methods through the
// codemode runtime:
//
//   {"call": {"method": "start", "arg": {"code": "...", "tools": [...]}}}
//   {"call": {"method": "settle", "arg": {"id": 1, "ok": true, "payload": <json>}}}
//
// After each method the codemode runtime drains the job queue and returns
// flush(): a JSON array of the events since the last flush.
//
//   {"call": {"id": 1, "name": "read", "args": {"path": "mix.exs"}}}
//   {"output": {"text": "hello"}}
//   {"done": {"ok": true, "value": <json>}}
//   {"done": {"ok": false, "error": "TypeError: ...\n    at ..."}}
//
// `done` comes exactly once. Nothing follows it.
//
// The script sees these globals: tools, ALL_TOOLS, console, exit.

(() => {
  "use strict";

  // Kept before the script runs, so a script that replaces them can't break the prelude.
  const stringify = JSON.stringify;
  const promiseThen = Promise.prototype.then;
  const defineProperty = Object.defineProperty;
  const freeze = Object.freeze;
  const ErrorCtor = Error;
  const TypeErrorCtor = TypeError;
  // A renamed eval is an indirect eval: it runs code in the global scope, where
  // this closure is invisible.
  const indirectEval = eval;

  // Each event is serialized when it's pushed, so one value that can't be
  // serialized fails where it was made, not in flush().
  let outbox = [];
  // id -> {resolve, reject} for tool calls waiting on settle().
  const pending = new Map();
  let nextId = 1;
  let started = false;
  let finished = false;
  // Thrown by exit() to unwind the script after it has reported success.
  // defined this way so user provided scripts can't accidentally or on purpose throw the same thing
  const EXIT = freeze({});

  // The file name this prelude runs under, as the engine prints it in stacks.
  // Each codemode runtime names it differently, so read it from a stack made here.
  const ownFile = frameFile(new ErrorCtor().stack.split("\n").find(isFrame) || "");

  function isFrame(line) {
    return /^\s*at /.test(line);
  }

  // The file of a frame line: the last `file:line:col` in it.
  function frameFile(line) {
    const match = /([^\s()]+):\d+:\d+\)?$/.exec(line);
    return match ? match[1] : null;
  }

  // "Name: message" and the script's frames. Frames in this prelude and
  // engine frames without a location, like `at stringify (native)`, are left out.
  // QuickJS stacks hold frames only. V8 stacks start with the head line.
  function errorText(error) {
    if (!(error instanceof ErrorCtor)) return format(error);
    const head = error.message ? error.name + ": " + error.message : String(error.name);
    const stack = typeof error.stack === "string" ? error.stack : "";
    const frames = stack.split("\n").filter((line) => {
      const file = isFrame(line) && frameFile(line);
      return file && file !== ownFile;
    });
    return [head, ...frames].join("\n");
  }

  // Strings as they are, errors as errorText, everything else as JSON.
  function format(value) {
    if (typeof value === "string") return value;
    if (value instanceof ErrorCtor) return errorText(value);
    try {
      const json = stringify(value);
      return json === undefined ? String(value) : json;
    } catch {
      return String(value);
    }
  }

  function push(event) {
    outbox.push(stringify(event));
  }

  function done(event) {
    if (finished) return;
    finished = true;
    try {
      push({ done: event });
    } catch (error) {
      // The value can't be serialized: a BigInt, a cycle, a throwing toJSON.
      push({ done: { ok: false, error: errorText(error) } });
    }
  }

  function fail(error) {
    done({ ok: false, error: errorText(error) });
  }

  function succeed(value) {
    done({ ok: true, value });
  }

  // ---- Script globals ---------------------------------------------------------

  function caller(name) {
    return (args) =>
      new Promise((resolve, reject) => {
        // A run that has finished starts nothing new. The promise never settles.
        if (finished) return;
        const id = nextId++;
        try {
          push({ call: { id, name, args } });
        } catch (error) {
          reject(error);
          return;
        }
        pending.set(id, { resolve, reject });
      });
  }

  // Reading a tool that doesn't exist throws a TypeError naming the tools that do.
  function guard(target, names) {
    return new Proxy(target, {
      get(object, property, receiver) {
        // `then` and `toJSON` are probed by await and JSON.stringify.
        if (typeof property !== "string" || property in object || property === "then" || property === "toJSON") {
          return Reflect.get(object, property, receiver);
        }
        throw new TypeErrorCtor("tools." + property + " does not exist. Available: " + names.join(", ") + ".");
      },
    });
  }

  const console = {};
  for (const level of ["log", "info", "warn", "error", "debug"]) {
    console[level] = (...args) => {
      if (!finished) push({ output: { text: args.map(format).join(" ") } });
    };
  }
  freeze(console);

  function exit() {
    succeed(undefined);
    throw EXIT;
  }

  function install(tools, allTools) {
    const globals = { tools, ALL_TOOLS: allTools, console, exit };
    for (const name in globals) {
      defineProperty(globalThis, name, { value: globals[name], enumerable: true });
    }
  }

  // ---- Methods ----------------------------------------------------------------

  return {
    // Installs the globals and runs `code` as an async function body until it
    // first waits. `tools` lists {name, description}.
    start(json) {
      if (started) throw new ErrorCtor("start was already called");
      started = true;
      const { code, tools = [] } = JSON.parse(json);

      const toolFns = Object.create(null);
      const allTools = [];
      for (const { name, description } of tools) {
        toolFns[name] = caller(name);
        allTools.push(freeze({ name, description }));
      }
      install(guard(freeze(toolFns), allTools.map((tool) => tool.name)), freeze(allTools));

      // The prefix shares the script's first line, so line numbers match the script.
      // V8 names the script's frames by its sourceURL: `at f (script.js:1:5)`.
      // QuickJS ignores it and prints `<input>`.
      let fn;
      try {
        fn = indirectEval("(async () => {" + code + "\n})\n//# sourceURL=script.js");
      } catch (error) {
        fail(error); // a SyntaxError
        return;
      }
      promiseThen.call(fn(), succeed, (error) => {
        if (error !== EXIT) fail(error);
      });
    },

    // Resolves call `id` with `payload`, or rejects it with an Error whose message is `payload`.
    settle(json) {
      const { id, ok, payload } = JSON.parse(json);
      const entry = pending.get(id);
      if (!entry) {
        if (finished) return; // the script ended; late results are dropped
        throw new ErrorCtor("no pending call with id " + stringify(id));
      }
      pending.delete(id);
      if (ok) entry.resolve(payload);
      else entry.reject(new ErrorCtor(payload));
    },

    // Called by the codemode runtime after every method, once the job queue is empty.
    flush() {
      // Nothing pending and no timers: a script that hasn't finished never will.
      if (started && !finished && pending.size === 0) {
        fail(new ErrorCtor("The script is waiting on a promise that can never settle. No tool call is pending, and there are no timers."));
      }
      const events = outbox;
      outbox = [];
      return "[" + events.join(",") + "]";
    },
  };
})()
