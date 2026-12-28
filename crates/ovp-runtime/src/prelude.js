(() => {
  "use strict";

  const rawSync = globalThis.__ovpSync;
  delete globalThis.__ovpSync;
  const rawAsync = globalThis.__ovpAsync;
  delete globalThis.__ovpAsync;

  let activeCallId = "__init__";
  let pluginInstance = null;
  let pluginConfig = { env: {}, settings: {}, endpoint: null };
  let nextTaskId = 1;
  const pendingAsync = new Map();
  let nextTimerId = 1;
  const activeTimers = new Map();

  function callAsync(op, payload, options) {
    const opts = options || {};
    const signal = opts.signal;
    const postProcess = opts.postProcess;
    if (signal && signal.aborted) {
      return Promise.reject(new OvpError("CANCELLED", "request aborted"));
    }
    const taskId = String(nextTaskId++);
    return new Promise((resolve, reject) => {
      let onAbort = null;
      const cleanup = () => {
        if (signal && onAbort && typeof signal.removeEventListener === "function") {
          try { signal.removeEventListener("abort", onAbort); } catch {}
        }
        onAbort = null;
      };
      if (signal && typeof signal.addEventListener === "function") {
        onAbort = () => {
          const entry = pendingAsync.get(taskId);
          if (!entry) return;
          pendingAsync.delete(taskId);
          cleanup();
          try { rawAsync(taskId, "cancel", "{}"); } catch {}
          reject(new OvpError("CANCELLED", "request aborted"));
        };
        signal.addEventListener("abort", onAbort);
      }
      pendingAsync.set(taskId, { resolve, reject, postProcess, cleanup });
      try {
        rawAsync(taskId, op, JSON.stringify(payload === undefined ? {} : payload));
      } catch (err) {
        pendingAsync.delete(taskId);
        cleanup();
        reject(err);
      }
    });
  }

  function ovpSetTimeout(fn, delayMs, ...args) {
    if (typeof fn !== "function") {
      throw new TypeError("setTimeout callback must be a function");
    }
    const timerId = nextTimerId++;
    const ms = Math.max(0, Math.min(60000, Number(delayMs) || 0));
    const taskId = String(nextTaskId++);
    activeTimers.set(timerId, taskId);
    pendingAsync.set(taskId, {
      resolve() {
        if (!activeTimers.has(timerId)) return;
        activeTimers.delete(timerId);
        fn(...args);
      },
      reject() {
        activeTimers.delete(timerId);
      },
      postProcess: null,
      cleanup() {},
    });
    try {
      rawAsync(taskId, "timer.sleep", JSON.stringify({ ms }));
    } catch {
      pendingAsync.delete(taskId);
      activeTimers.delete(timerId);
    }
    return timerId;
  }

  function ovpClearTimeout(timerId) {
    const taskId = activeTimers.get(timerId);
    if (!taskId) return;
    activeTimers.delete(timerId);
    const entry = pendingAsync.get(taskId);
    if (entry) {
      pendingAsync.delete(taskId);
      entry.cleanup();
    }
    try { rawAsync(taskId, "cancel", "{}"); } catch {}
  }

  function callNative(op, payload) {
    const raw = rawSync(op, JSON.stringify(payload === undefined ? {} : payload), activeCallId);
    const envelope = JSON.parse(raw);
    if (!envelope.ok) {
      throw new OvpError(
        envelope.code || "INTERNAL",
        envelope.message || "native host call failed",
        {
          retryAfterSec: envelope.retryAfterSec,
          retryable: envelope.retryable,
          details: envelope.details,
        }
      );
    }
    return envelope.data;
  }

  class OvpError extends Error {
    constructor(code, message, options) {
      super(message || String(code));
      this.name = "OvpError";
      this.code = String(code || "INTERNAL");
      if (options && typeof options === "object") {
        if (options.retryAfterSec !== undefined) this.retryAfterSec = options.retryAfterSec;
        if (options.retryable !== undefined) this.retryable = options.retryable;
        if (options.details !== undefined) this.details = options.details;
      }
    }
  }

  function toBytesBase64(input) {
    if (typeof input === "string") {
      return callNative("codec.utf8ToBase64", { text: input });
    }
    let view;
    if (input instanceof Uint8Array) {
      view = input;
    } else if (ArrayBuffer.isView(input)) {
      view = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    } else if (input instanceof ArrayBuffer) {
      view = new Uint8Array(input);
    } else {
      throw new OvpError("INVALID_ARGUMENT", "expected string or Uint8Array");
    }
    let bin = "";
    const chunk = 8192;
    for (let i = 0; i < view.length; i += chunk) {
      bin += String.fromCharCode.apply(null, view.subarray(i, i + chunk));
    }
    return callNative("codec.latin1ToBase64", { latin1: bin });
  }

  function fromBase64ToUint8Array(b64) {
    const arr = callNative("codec.base64ToBytes", { text: b64 });
    return new Uint8Array(arr);
  }

  function viewToByteArray(input) {
    if (input === undefined || input === null) return [];
    let view;
    if (input instanceof Uint8Array) {
      view = input;
    } else if (ArrayBuffer.isView(input)) {
      view = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    } else if (input instanceof ArrayBuffer) {
      view = new Uint8Array(input);
    } else {
      throw new OvpError("INVALID_ARGUMENT", "expected ArrayBuffer or TypedArray");
    }
    return Array.from(view);
  }

  class TextEncoder {
    get encoding() {
      return "utf-8";
    }
    encode(input = "") {
      const arr = callNative("codec.utf8Encode", { text: String(input) });
      return new Uint8Array(arr);
    }
  }

  class TextDecoder {
    constructor(label = "utf-8") {
      this._label = String(label || "utf-8").trim().toLowerCase();
    }
    get encoding() {
      return this._label;
    }
    decode(input) {
      if (input === undefined || input === null) return "";
      const bytes = viewToByteArray(input);
      return callNative("codec.decodeText", { bytes, charset: this._label });
    }
  }

  class URLSearchParams {
    constructor(init) {
      this._entries = [];
      this._onChange = null;
      if (typeof init === "string") {
        const raw = init.startsWith("?") ? init.slice(1) : init;
        if (raw.length > 0) {
          this._entries = callNative("url.parseQuery", { query: raw });
        }
      } else if (init instanceof URLSearchParams) {
        this._entries = init._entries.map(([k, v]) => [k, v]);
      } else if (Array.isArray(init)) {
        for (const pair of init) {
          if (!Array.isArray(pair) || pair.length !== 2) {
            throw new TypeError("URLSearchParams sequence entry must have 2 elements");
          }
          this._entries.push([String(pair[0]), String(pair[1])]);
        }
      } else if (init && typeof init === "object") {
        for (const k of Object.keys(init)) {
          this._entries.push([String(k), String(init[k])]);
        }
      }
    }
    _notify() {
      if (this._onChange) this._onChange(this.toString());
    }
    append(name, value) {
      this._entries.push([String(name), String(value)]);
      this._notify();
    }
    delete(name) {
      const key = String(name);
      this._entries = this._entries.filter(([k]) => k !== key);
      this._notify();
    }
    get(name) {
      const key = String(name);
      const found = this._entries.find(([k]) => k === key);
      return found ? found[1] : null;
    }
    getAll(name) {
      const key = String(name);
      return this._entries.filter(([k]) => k === key).map(([, v]) => v);
    }
    has(name) {
      const key = String(name);
      return this._entries.some(([k]) => k === key);
    }
    set(name, value) {
      const key = String(name);
      const val = String(value);
      let replaced = false;
      const next = [];
      for (const [k, v] of this._entries) {
        if (k === key) {
          if (!replaced) {
            next.push([key, val]);
            replaced = true;
          }
        } else {
          next.push([k, v]);
        }
      }
      if (!replaced) next.push([key, val]);
      this._entries = next;
      this._notify();
    }
    entries() {
      return this._entries[Symbol.iterator]();
    }
    keys() {
      return this._entries.map(([k]) => k)[Symbol.iterator]();
    }
    values() {
      return this._entries.map(([, v]) => v)[Symbol.iterator]();
    }
    forEach(cb, thisArg) {
      for (const [k, v] of this._entries) cb.call(thisArg, v, k, this);
    }
    [Symbol.iterator]() {
      return this.entries();
    }
    toString() {
      return callNative("url.formatQuery", { entries: this._entries });
    }
  }

  class URL {
    constructor(input, base) {
      const parsed = callNative("url.parse", {
        input: String(input),
        base: base === undefined ? null : String(base),
      });
      this._apply(parsed);
    }
    _apply(parts) {
      this._parts = parts;
      this._params = new URLSearchParams(parts.search);
      this._params._onChange = (qs) => {
        const updated = callNative("url.mutate", {
          href: this._parts.href,
          field: "search",
          value: qs,
        });
        this._parts = updated;
      };
    }
    _mutate(field, value) {
      const updated = callNative("url.mutate", {
        href: this._parts.href,
        field,
        value: String(value),
      });
      this._apply(updated);
    }
    get href() { return this._parts.href; }
    set href(v) { this._apply(callNative("url.parse", { input: String(v), base: null })); }
    get origin() { return this._parts.origin; }
    get protocol() { return this._parts.protocol; }
    set protocol(v) { this._mutate("protocol", v); }
    get username() { return this._parts.username; }
    set username(v) { this._mutate("username", v); }
    get password() { return this._parts.password; }
    set password(v) { this._mutate("password", v); }
    get host() { return this._parts.host; }
    set host(v) { this._mutate("host", v); }
    get hostname() { return this._parts.hostname; }
    set hostname(v) { this._mutate("hostname", v); }
    get port() { return this._parts.port; }
    set port(v) { this._mutate("port", v); }
    get pathname() { return this._parts.pathname; }
    set pathname(v) { this._mutate("pathname", v); }
    get search() { return this._parts.search; }
    set search(v) { this._mutate("search", v); }
    get searchParams() { return this._params; }
    get hash() { return this._parts.hash; }
    set hash(v) { this._mutate("hash", v); }
    toString() { return this._parts.href; }
    toJSON() { return this._parts.href; }
  }

  function makeHtmlNode(docId, nodeId, tag) {
    return Object.freeze({
      get tag() { return tag; },
      select(selector) {
        const list = callNative("html.select", { docId, nodeId, selector: String(selector) });
        return list.map(([id, t]) => makeHtmlNode(docId, id, t));
      },
      first(selector) {
        const list = callNative("html.select", { docId, nodeId, selector: String(selector) });
        return list.length > 0 ? makeHtmlNode(docId, list[0][0], list[0][1]) : null;
      },
      text() { return callNative("html.text", { docId, nodeId }); },
      ownText() { return callNative("html.ownText", { docId, nodeId }); },
      attr(name) { return callNative("html.attr", { docId, nodeId, name: String(name) }); },
      attrs() { return callNative("html.attrs", { docId, nodeId }); },
      html() { return callNative("html.innerHtml", { docId, nodeId }); },
      outerHtml() { return callNative("html.outerHtml", { docId, nodeId }); },
      parent() {
        const p = callNative("html.parent", { docId, nodeId });
        return p ? makeHtmlNode(docId, p[0], p[1]) : null;
      },
      children() {
        const list = callNative("html.children", { docId, nodeId });
        return list.map(([id, t]) => makeHtmlNode(docId, id, t));
      },
    });
  }

  function logMessage(level, source, args) {
    const parts = [];
    for (const arg of args) {
      if (typeof arg === "string") {
        parts.push(arg);
      } else {
        try {
          parts.push(JSON.stringify(arg));
        } catch {
          parts.push(String(arg));
        }
      }
    }
    try {
      callNative("log.push", { level, source, message: parts.join(" ") });
    } catch {
      // Never throw from logging.
    }
  }

  globalThis.TextEncoder = TextEncoder;
  globalThis.TextDecoder = TextDecoder;
  globalThis.URL = URL;
  globalThis.URLSearchParams = URLSearchParams;
  globalThis.setTimeout = ovpSetTimeout;
  globalThis.clearTimeout = ovpClearTimeout;
  globalThis.console = Object.freeze({
    debug: (...a) => logMessage("debug", "console", a),
    log: (...a) => logMessage("info", "console", a),
    info: (...a) => logMessage("info", "console", a),
    warn: (...a) => logMessage("warn", "console", a),
    error: (...a) => logMessage("error", "console", a),
  });

  function buildHostApi() {
    return Object.freeze({
      get env() { return pluginConfig.env; },
      endpoint: Object.freeze({
        get current() { return pluginConfig.endpoint; },
        url(path) {
          const ep = pluginConfig.endpoint;
          if (!ep || !ep.url) {
            throw new OvpError("INVALID_ARGUMENT", "no active endpoint configured");
          }
          return new URL(String(path), ep.url).href;
        },
      }),
      settings: Object.freeze({
        get(key) {
          return Object.prototype.hasOwnProperty.call(pluginConfig.settings, key)
            ? pluginConfig.settings[key]
            : undefined;
        },
        getAll() {
          return Object.assign({}, pluginConfig.settings);
        },
      }),
      crypto: Object.freeze({
        digest(algorithm, data) {
          const b64 = callNative("crypto.digest", {
            algorithm: String(algorithm),
            dataB64: toBytesBase64(data),
          });
          return fromBase64ToUint8Array(b64);
        },
        hmac(algorithm, key, data) {
          const b64 = callNative("crypto.hmac", {
            algorithm: String(algorithm),
            keyB64: toBytesBase64(key),
            dataB64: toBytesBase64(data),
          });
          return fromBase64ToUint8Array(b64);
        },
        aesEncrypt(params, data) {
          const b64 = callNative("crypto.aesEncrypt", {
            mode: String(params.mode),
            keyB64: toBytesBase64(params.key),
            ivB64: params.iv ? toBytesBase64(params.iv) : null,
            padding: params.padding ? String(params.padding) : "pkcs7",
            aadB64: params.aad ? toBytesBase64(params.aad) : null,
            dataB64: toBytesBase64(data),
          });
          return fromBase64ToUint8Array(b64);
        },
        aesDecrypt(params, data) {
          const b64 = callNative("crypto.aesDecrypt", {
            mode: String(params.mode),
            keyB64: toBytesBase64(params.key),
            ivB64: params.iv ? toBytesBase64(params.iv) : null,
            padding: params.padding ? String(params.padding) : "pkcs7",
            aadB64: params.aad ? toBytesBase64(params.aad) : null,
            dataB64: toBytesBase64(data),
          });
          return fromBase64ToUint8Array(b64);
        },
        rsaEncrypt(params, data) {
          const b64 = callNative("crypto.rsaEncrypt", {
            publicKey: String(params.publicKey),
            padding: String(params.padding),
            dataB64: toBytesBase64(data),
          });
          return fromBase64ToUint8Array(b64);
        },
        randomBytes(length) {
          const b64 = callNative("crypto.randomBytes", { length: Number(length) });
          return fromBase64ToUint8Array(b64);
        },
        randomUUID() {
          return callNative("crypto.randomUUID", {});
        },
      }),
      codec: Object.freeze({
        base64Encode(data, options) {
          return callNative("codec.base64Encode", {
            dataB64: toBytesBase64(data),
            urlSafe: Boolean(options && options.urlSafe),
            pad: options && options.pad === false ? false : true,
          });
        },
        base64Decode(text) {
          const b64 = callNative("codec.base64DecodeToCanonical", { text: String(text) });
          return fromBase64ToUint8Array(b64);
        },
        hexEncode(data) {
          return callNative("codec.hexEncode", { dataB64: toBytesBase64(data) });
        },
        hexDecode(text) {
          const b64 = callNative("codec.hexDecodeToBase64", { text: String(text) });
          return fromBase64ToUint8Array(b64);
        },
        utf8Encode(text) {
          return new TextEncoder().encode(text);
        },
        utf8Decode(data) {
          return new TextDecoder("utf-8").decode(data);
        },
        decodeText(data, charset) {
          return new TextDecoder(charset).decode(data);
        },
      }),
      html: Object.freeze({
        parse(html) {
          const res = callNative("html.parse", { html: String(html) });
          return makeHtmlNode(res.docId, res.nodeId, res.tag);
        },
      }),
      log: Object.freeze({
        debug: (...a) => logMessage("debug", "plugin", a),
        info: (...a) => logMessage("info", "plugin", a),
        warn: (...a) => logMessage("warn", "plugin", a),
        error: (...a) => logMessage("error", "plugin", a),
      }),
      http: Object.freeze({
        fetch(request) {
          try {
            const req = typeof request === "string" ? { url: request } : Object.assign({}, request);
            if (!req.url) {
              return Promise.reject(new OvpError("INVALID_ARGUMENT", "http.fetch requires url"));
            }
            let bodyB64 = null;
            const headers = Object.assign({}, req.headers || {});
            if (req.body !== undefined && req.body !== null) {
              if (typeof req.body === "string") {
                bodyB64 = toBytesBase64(req.body);
              } else if (req.body instanceof Uint8Array || ArrayBuffer.isView(req.body) || req.body instanceof ArrayBuffer) {
                bodyB64 = toBytesBase64(req.body);
              } else if (req.body && typeof req.body === "object" && Object.prototype.hasOwnProperty.call(req.body, "json")) {
                bodyB64 = toBytesBase64(JSON.stringify(req.body.json));
                if (!Object.keys(headers).some((k) => k.toLowerCase() === "content-type")) {
                  headers["Content-Type"] = "application/json";
                }
              } else if (req.body && typeof req.body === "object" && Object.prototype.hasOwnProperty.call(req.body, "form")) {
                const params = new URLSearchParams();
                for (const k of Object.keys(req.body.form || {})) {
                  params.append(k, String(req.body.form[k]));
                }
                bodyB64 = toBytesBase64(params.toString());
                if (!Object.keys(headers).some((k) => k.toLowerCase() === "content-type")) {
                  headers["Content-Type"] = "application/x-www-form-urlencoded";
                }
              }
            }
            let targetUrl = String(req.url);
            if (req.query && typeof req.query === "object") {
              const u = new URL(targetUrl);
              for (const k of Object.keys(req.query)) {
                const v = req.query[k];
                if (v !== undefined && v !== null) u.searchParams.set(k, String(v));
              }
              targetUrl = u.href;
            }
            return callAsync(
              "http.fetch",
              {
                url: targetUrl,
                method: req.method || "GET",
                headers,
                bodyB64,
                timeoutMs: req.timeoutMs || 15000,
                redirect: req.redirect || "follow",
                credentials: req.credentials || "include",
                maxBytes: req.maxBytes || 8388608,
                cacheTtlSec: req.cache && req.cache.ttlSec ? Number(req.cache.ttlSec) : null,
              },
              {
                signal: req.signal,
                postProcess(res) {
                  const bytes = fromBase64ToUint8Array(res.bodyB64);
                  let data;
                  const rt = req.responseType || "text";
                  if (rt === "bytes") {
                    data = bytes;
                  } else {
                    const charset = req.charset || extractCharset(res.headers) || "utf-8";
                    const text = new TextDecoder(charset).decode(bytes);
                    data = rt === "json" ? JSON.parse(text) : text;
                  }
                  return {
                    status: res.status,
                    ok: res.ok,
                    url: res.url,
                    headers: res.headers,
                    setCookies: res.setCookies || [],
                    data,
                    fromCache: Boolean(res.fromCache),
                  };
                },
              }
            );
          } catch (err) {
            return Promise.reject(err);
          }
        },
      }),
      cookies: Object.freeze({
        get(params) {
          try {
            return Promise.resolve(callNative("cookies.get", { url: String(params.url) }));
          } catch (err) {
            return Promise.reject(err);
          }
        },
        set(params) {
          try {
            callNative("cookies.set", { url: String(params.url), cookie: params.cookie || {} });
            return Promise.resolve();
          } catch (err) {
            return Promise.reject(err);
          }
        },
        clear(params) {
          try {
            callNative("cookies.clear", { url: params && params.url ? String(params.url) : null });
            return Promise.resolve();
          } catch (err) {
            return Promise.reject(err);
          }
        },
      }),
      storage: Object.freeze({
        get(key) {
          try {
            const val = callNative("storage.get", { key: String(key) });
            if (val === null || val === undefined) return Promise.resolve(undefined);
            return Promise.resolve(decodeStorageValue(val));
          } catch (err) {
            return Promise.reject(err);
          }
        },
        set(key, value, options) {
          try {
            callNative("storage.set", {
              key: String(key),
              value: encodeStorageValue(value),
              ttlSec: options && options.ttlSec ? Number(options.ttlSec) : null,
            });
            return Promise.resolve();
          } catch (err) {
            return Promise.reject(err);
          }
        },
        delete(key) {
          try {
            callNative("storage.delete", { key: String(key) });
            return Promise.resolve();
          } catch (err) {
            return Promise.reject(err);
          }
        },
        keys(prefix) {
          try {
            return Promise.resolve(
              callNative("storage.keys", { prefix: prefix === undefined ? null : String(prefix) })
            );
          } catch (err) {
            return Promise.reject(err);
          }
        },
        clear() {
          try {
            callNative("storage.clear", {});
            return Promise.resolve();
          } catch (err) {
            return Promise.reject(err);
          }
        },
      }),
      OvpError,
      PluginError: OvpError,
    });
  }

  function extractCharset(headers) {
    if (!headers) return null;
    const ct = headers["content-type"] || headers["Content-Type"];
    if (!ct) return null;
    const m = /charset\s*=\s*["']?([^;"'\s]+)/i.exec(ct);
    return m ? m[1] : null;
  }

  function encodeStorageValue(v) {
    if (v === null || v === undefined) return { t: "null" };
    if (typeof v === "boolean") return { t: "bool", v };
    if (typeof v === "number") return { t: "number", v };
    if (typeof v === "string") return { t: "string", v };
    if (v instanceof Uint8Array) return { t: "bytes", v: Array.from(v) };
    if (Array.isArray(v)) return { t: "array", v: v.map(encodeStorageValue) };
    if (typeof v === "object") {
      const obj = {};
      for (const k of Object.keys(v)) obj[k] = encodeStorageValue(v[k]);
      return { t: "object", v: obj };
    }
    return { t: "string", v: String(v) };
  }

  function decodeStorageValue(w) {
    if (!w || typeof w !== "object") return undefined;
    switch (w.t) {
      case "null": return null;
      case "bool":
      case "number":
      case "string":
        return w.v;
      case "bytes":
        return new Uint8Array(w.v || []);
      case "array":
        return (w.v || []).map(decodeStorageValue);
      case "object": {
        const out = {};
        const src = w.v || {};
        for (const k of Object.keys(src)) out[k] = decodeStorageValue(src[k]);
        return out;
      }
      default:
        return undefined;
    }
  }

  function serializeError(err) {
    if (err instanceof OvpError) {
      return {
        code: err.code,
        message: err.message,
        retryAfterSec: err.retryAfterSec,
        retryable: err.retryable,
        details: err.details,
      };
    }
    return {
      code: "INTERNAL",
      message: err && err.message ? String(err.message) : String(err),
    };
  }

  function discoverMethods(inst, knownList) {
    const found = [];
    if (!inst || typeof inst !== "object") return found;
    for (const full of knownList) {
      const parts = full.split(".");
      if (parts.length === 1) {
        if (typeof inst[parts[0]] === "function") found.push(full);
      } else if (parts.length === 2) {
        const ns = inst[parts[0]];
        if (ns && typeof ns === "object" && typeof ns[parts[1]] === "function") {
          found.push(full);
        }
      }
    }
    return found;
  }

  function resolveMethod(inst, full) {
    if (!inst || typeof inst !== "object") return null;
    const parts = full.split(".");
    if (parts.length === 1 && typeof inst[parts[0]] === "function") {
      return { target: inst, fn: inst[parts[0]] };
    }
    if (parts.length === 2) {
      const ns = inst[parts[0]];
      if (ns && typeof ns === "object" && typeof ns[parts[1]] === "function") {
        return { target: ns, fn: ns[parts[1]] };
      }
    }
    return null;
  }

  // Internal runtime controller returned only to Rust (never exposed on globalThis).
  return {
    extractMeta(ns) {
      if (!ns || typeof ns.meta !== "object" || ns.meta === null) {
        throw new OvpError("INVALID_ARGUMENT", "plugin module must export `meta` object");
      }
      return JSON.stringify(ns.meta);
    },

    initFactory(ns, configJson, knownMethodsJson) {
      pluginConfig = JSON.parse(configJson);
      const known = JSON.parse(knownMethodsJson);
      const factory =
        typeof ns.create === "function"
          ? ns.create
          : typeof ns.default === "function"
            ? ns.default
            : null;
      if (!factory) {
        throw new OvpError("INVALID_ARGUMENT", "plugin module must export `create(host)` or default factory");
      }
      const hostApi = buildHostApi();
      activeCallId = "__factory__";
      const box = { done: false, ok: false, methodsJson: "[]", errorJson: null };
      Promise.resolve()
        .then(() => factory(hostApi))
        .then((inst) => {
          if (!inst || typeof inst !== "object") {
            throw new OvpError("INVALID_ARGUMENT", "plugin factory must return an object");
          }
          pluginInstance = inst;
          box.methodsJson = JSON.stringify(discoverMethods(inst, known));
          box.ok = true;
          box.done = true;
        })
        .catch((err) => {
          box.errorJson = JSON.stringify(serializeError(err));
          box.ok = false;
          box.done = true;
        });
      return box;
    },

    invokeMethod(methodName, argsJson, requestId, deadlineMs) {
      const resolved = resolveMethod(pluginInstance, methodName);
      if (!resolved) {
        throw new OvpError("UNSUPPORTED", `plugin does not implement ${methodName}`);
      }
      const args = JSON.parse(argsJson);
      let aborted = false;
      const listeners = [];
      const signal = {
        get aborted() { return aborted; },
        addEventListener(type, fn) {
          if (type === "abort" && typeof fn === "function") listeners.push(fn);
        },
        removeEventListener(type, fn) {
          const i = listeners.indexOf(fn);
          if (i >= 0) listeners.splice(i, 1);
        },
      };
      const ctx = Object.freeze({
        requestId,
        deadlineMs: deadlineMs === null ? null : Number(deadlineMs),
        signal,
      });

      const box = {
        done: false,
        ok: false,
        resultJson: "null",
        errorJson: null,
        abort() {
          if (aborted) return;
          aborted = true;
          for (const fn of listeners.slice()) {
            try { fn(); } catch {}
          }
        },
      };

      activeCallId = requestId;
      Promise.resolve()
        .then(() => resolved.fn.call(resolved.target, args, ctx))
        .then((res) => {
          box.resultJson = JSON.stringify(res === undefined ? null : res);
          box.ok = true;
          box.done = true;
        })
        .catch((err) => {
          box.errorJson = JSON.stringify(serializeError(err));
          box.ok = false;
          box.done = true;
        });
      return box;
    },

    disposeSync() {
      activeCallId = "__dispose__";
      if (pluginInstance && typeof pluginInstance.dispose === "function") {
        try {
          pluginInstance.dispose();
        } catch {
          // Ignore errors thrown during best-effort dispose.
        }
      }
      pluginInstance = null;
    },

    settleAsync(taskId, envelopeJson) {
      const entry = pendingAsync.get(taskId);
      if (!entry) return;
      pendingAsync.delete(taskId);
      entry.cleanup();
      let envelope;
      try {
        envelope = JSON.parse(envelopeJson);
      } catch {
        entry.reject(new OvpError("INTERNAL", "invalid async bridge envelope"));
        return;
      }
      if (!envelope || !envelope.ok) {
        entry.reject(
          new OvpError(
            (envelope && envelope.code) || "INTERNAL",
            (envelope && envelope.message) || "async host call failed",
            {
              retryAfterSec: envelope ? envelope.retryAfterSec : undefined,
              retryable: envelope ? envelope.retryable : undefined,
              details: envelope ? envelope.details : undefined,
            }
          )
        );
        return;
      }
      try {
        const value = entry.postProcess ? entry.postProcess(envelope.data) : envelope.data;
        entry.resolve(value);
      } catch (err) {
        entry.reject(err);
      }
    },

    clearPendingAsync() {
      for (const entry of pendingAsync.values()) {
        entry.cleanup();
      }
      pendingAsync.clear();
      activeTimers.clear();
    },
  };
})();
