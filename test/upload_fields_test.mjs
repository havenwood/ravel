import assert from "node:assert/strict";
import test from "node:test";
import * as fields from "../public/js/upload-fields.js";

const response = (headers) => new Response(null, { headers });
const limits = (value) => fields.limits(response({ "Upload-Limit": value }));
const offset = (value) => fields.offset(response({ "Upload-Offset": value }));

test("upload fields accept parameters and optional offsets", () => {
  const upload = response({
    "Upload-Complete": '?0;note="a,b"',
    "Upload-Length": "123;created=@42",
  });
  assert.equal(fields.complete(upload), false);
  assert.equal(fields.length(upload), 123);
  assert.equal(fields.offset(upload), null);
  assert.deepEqual(fields.limits(upload), {});
  assert.equal(fields.complete(response({ "Upload-Complete": "?1" })), true);
  assert.equal(fields.complete(response({ "Upload-Complete": "1" })), null);
});

test("offsets must be nonnegative integers up to 15 digits", () => {
  assert.equal(offset('0;flag;bin=:YQ==:;text=%"%c3%a9"'), 0);
  assert.equal(offset("999999999999999"), 999_999_999_999_999);
  assert.equal(offset("1000000000000000"), null);
  const invalid = ["", "-1", "1.0", "2, 3", "4;", "2;x=:a:", '2;x=%"%ff"'];
  for (const value of invalid) {
    assert.equal(offset(value), null, JSON.stringify(value));
  }
});

test("limits ignore extensions and keep the last value per key", () => {
  const value = 'max-size=8, ext=("a,b" ?1 -1.25 token @1);ok, max-age=0, max-size=9';
  assert.deepEqual(limits(value), { "max-size": 9, "max-age": 0 });
});

test("limits reject malformed fields and invalid values", () => {
  assert.throws(() => limits("max-size=3, ext=(1"), /Invalid upload header/);
  for (const value of ["max-append-size=0", "max-size=?1", "max-age=-1"]) {
    assert.throws(() => limits(value), /Invalid upload limits/, value);
  }
});

test("minimum sizes cannot exceed maximum sizes", () => {
  const conflicts = [
    "min-size=5, max-size=4",
    "min-append-size=5, max-append-size=4",
    "min-append-size=5, max-size=4",
  ];
  for (const value of conflicts) {
    assert.throws(() => limits(value), /Inconsistent upload limits/, value);
  }
});
