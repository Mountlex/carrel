// Keep optional build diagnostics below common HTTP header limits. Missing
// metadata must never make an otherwise valid PDF response fail to transfer.
// X-Dependencies-Complete vouches that X-Dependencies lists every input, so
// callers may skip commits that touch none of them.
function metadataHeaders(paths, hashes, { complete = false } = {}) {
  const encode = (value) => JSON.stringify(value).replace(/[^\x20-\x7e]/g,
    (char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`);
  const dependencies = encode(paths);
  const dependencyHashes = encode(hashes);
  const maxBytes = 12000;
  const headers = {};
  if (dependencies.length <= maxBytes) {
    headers["X-Dependencies"] = dependencies;
    if (complete) {
      headers["X-Dependencies-Complete"] = "1";
    }
    if (dependencies.length + dependencyHashes.length <= maxBytes) {
      headers["X-Dependency-Hashes"] = dependencyHashes;
    }
  }
  return headers;
}

module.exports = { metadataHeaders };
