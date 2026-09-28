import { createRequire } from "node:module";
import { expect, it } from "vitest";
const require = createRequire(import.meta.url);
const { metadataHeaders } = require("./buildMetadata.js") as {
  metadataHeaders: (
    paths: string[],
    hashes: { path: string; hash: string }[],
    options?: { complete?: boolean }
  ) => Record<string, string>;
};

it("encodes Unicode filenames as valid ASCII HTTP headers without losing paths", () => {
  const paths = ["論文/導入.tex", "figures/📊.pdf"];
  const headers = metadataHeaders(paths, [{ path: paths[0], hash: "a".repeat(40) }]);
  expect(headers["X-Dependencies"]).toMatch(/^[\x20-\x7e]+$/);
  expect(JSON.parse(headers["X-Dependencies"])).toEqual(paths);
});

it("omits large optional hashes before omitting input paths", () => {
  const paths = Array.from({ length: 200 }, (_, i) => `section${i}.tex`);
  const headers = metadataHeaders(paths, paths.map(path => ({ path, hash: "a".repeat(40) })));
  expect(JSON.parse(headers["X-Dependencies"])).toEqual(paths);
  expect(headers).not.toHaveProperty("X-Dependency-Hashes");
  expect(metadataHeaders(["x".repeat(12001)], [])).toEqual({});
});

it("vouches for input paths only when they are complete and transferred", () => {
  expect(metadataHeaders(["main.tex"], [], { complete: true })["X-Dependencies-Complete"]).toBe("1");
  expect(metadataHeaders(["main.tex"], [])).not.toHaveProperty("X-Dependencies-Complete");
  expect(metadataHeaders(["x".repeat(12001)], [], { complete: true })).toEqual({});
});
