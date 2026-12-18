// Parse extensions before skipping them. Quoted commas are literal (RFC 9651).
const keyPattern = /[a-z*][a-z0-9_.*-]*/y;
const bareItemPatterns = {
  boolean: /\?[01]/,
  decimal: /-?\d{1,12}\.\d{1,3}/,
  integerOrDate: /@?-?\d{1,15}/,
  token: /[a-zA-Z*][a-zA-Z0-9!#$%&'*+.^_\x60|~:/-]*/,
  string: /"(?:[\x20-\x21\x23-\x5b\x5d-\x7e]|\\["\\])*"/,
  bytes: /:[a-zA-Z0-9+/]*={0,2}:/,
  displayString: /%"(?:[\x20-\x21\x23-\x24\x26-\x7e]|%[0-9a-f]{2})*"/,
};
// Match decimals before their integer prefix.
const bareItemPattern = new RegExp(
  Object.values(bareItemPatterns).map((pattern) => pattern.source).join("|"),
  "y",
);

function parse(value, { dictionary = false } = {}) {
  let index = 0;
  function take(pattern) {
    pattern.lastIndex = index;
    const match = pattern.exec(value);
    if (!match) throw new Error("Invalid upload header.");
    index = pattern.lastIndex;
    return match[0];
  }

  function item() {
    const raw = take(bareItemPattern);
    if (raw.startsWith(":")) atob(raw.slice(1, -1));
    if (raw.startsWith("%")) decodeURIComponent(raw.slice(2, -1));
    return raw;
  }

  function parameters() {
    while (value[index] === ";") {
      take(/; */y);
      take(keyPattern);
      if (value[index] === "=") {
        index++;
        item();
      }
    }
  }

  function memberValue() {
    if (value[index] !== "=") return "?1";
    index++;
    if (value[index] !== "(") return item();

    // Validate extension lists but never treat them as numeric limits.
    take(/\( */y);
    while (value[index] !== ")") {
      item();
      parameters();
      if (value[index] !== ")") take(/ +/y);
    }
    index++;
    return null;
  }

  take(/ */y);
  if (!dictionary) {
    const raw = item();
    parameters();
    take(/ */y);
    if (index !== value.length) throw new Error("Invalid upload header.");
    return raw;
  }

  const members = new Map();
  while (index < value.length) {
    const name = take(keyPattern);
    const raw = memberValue();
    parameters();
    members.set(name, raw);
    take(/[ \t]*/y);
    if (index < value.length) take(/,[ \t]*(?=[a-z*])/y);
  }
  return members;
}

function field(response, name) {
  const value = response.headers.get(name);
  try {
    return value && parse(value);
  } catch {
    return null;
  }
}

function integer(raw) {
  if (!/^-?\d{1,15}$/.test(raw)) return null;
  const number = Number(raw);
  return number >= 0 ? number : null;
}

export function complete(response) {
  const raw = field(response, "Upload-Complete");
  if (raw === "?1") return true;
  if (raw === "?0") return false;
  return null;
}

export function offset(response) {
  return integer(field(response, "Upload-Offset"));
}

export function length(response) {
  return integer(field(response, "Upload-Length"));
}

const limitNames = [
  "min-size",
  "max-size",
  "max-age",
  "min-append-size",
  "max-append-size",
];

export function limits(response) {
  const value = response.headers.get("Upload-Limit");
  if (!value) return {};
  const result = {};
  const members = parse(value, { dictionary: true });
  for (const name of limitNames) {
    if (!members.has(name)) continue;
    const number = integer(members.get(name));
    if (
      number === null ||
      (number === 0 && name.startsWith("max-") && name !== "max-age")
    ) {
      throw new Error("Invalid upload limits.");
    }
    result[name] = number;
  }
  if (
    result["min-size"] > result["max-size"] ||
    result["min-append-size"] > result["max-append-size"] ||
    result["min-append-size"] > result["max-size"]
  ) {
    throw new Error("Inconsistent upload limits.");
  }
  return result;
}
