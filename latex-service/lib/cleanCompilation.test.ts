import { spawn, execFileSync } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, mkdir, writeFile, rm, realpath, readdir } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import net from "node:net";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";

it("builds complete, isolated checkouts at the requested revision and rejects failed output", async () => {
  const root = await realpath(await mkdtemp(path.join(tmpdir(), "carrel-clean-test-")));
  const repo = path.join(root, "source");
  const bin = path.join(root, "bin");
  await mkdir(repo);
  await mkdir(bin);
  const git = execFileSync("which", ["git"], { encoding: "utf8" }).trim();
  const serviceDir = fileURLToPath(new URL("..", import.meta.url));
  const listener = net.createServer();
  listener.listen(0, "127.0.0.1");
  await once(listener, "listening");
  const port = (listener.address() as net.AddressInfo).port;
  await new Promise<void>(resolve => listener.close(() => resolve()));
  const url = `http://127.0.0.1:${port}`;
  const gitCommand = (args: string[]) => execFileSync(git, ["-C", repo, ...args], { encoding: "utf8" });
  const commit = () => {
    gitCommand(["add", "."]);
    gitCommand(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-m", "fixture"]);
    return gitCommand(["rev-parse", "HEAD"]).trim();
  };
  await writeFile(path.join(repo, "main.tex"), "original");
  await writeFile(path.join(repo, "main.pdf"), "%PDF-stale committed output");
  for (let i = 0; i < 7; i++) await writeFile(path.join(repo, `section${i}.tex`), `Section ${i}.\n`);
  gitCommand(["init", "-b", "main"]);
  const originalCommit = commit();
  // Use real shallow Git clones without external services or credentials.
  await writeFile(path.join(bin, "git"), `#!${process.execPath}\nconst {spawnSync}=require('node:child_process');
const args=process.argv.slice(2).map(a=>a==='https://example.com/fixture.git'?${JSON.stringify(`file://${repo}`)}:a);
const r=spawnSync(${JSON.stringify(git)},args,{stdio:'inherit'});process.exit(r.status??1);\n`, { mode: 0o755 });
  await writeFile(path.join(bin, "latexmk"), `#!${process.execPath}
const fs=require('node:fs'),path=require('node:path');
const out=process.argv.find(a=>a.startsWith('-outdir='))?.slice(8);
if(!out || fs.readdirSync(out).length) throw Error('Output directory must start empty');
for(let i=0;i<7;i++) if(!fs.existsSync('section'+i+'.tex')) throw Error('Missing input '+i);
const source=fs.readFileSync('main.tex','utf8');
fs.writeFileSync(path.join(out,'main.aux'),'build state');
if(source!=='no-fls') fs.writeFileSync(path.join(out,'main.fls'),'PWD '+process.cwd()+'\\nINPUT main.tex\\nINPUT section0.tex\\n');
if(source!=='no-output') fs.writeFileSync(path.join(out,'main.pdf'),source==='invalid-output'?'invalid':'%PDF-1.4\\n'+source);
if(source==='failure') {console.log('Intentional compilation failure');process.exit(1);}
`, { mode: 0o755 });
  const server = spawn(process.execPath, ["server.js"], {
    cwd: serviceDir,
    env: { ...process.env, PATH: `${bin}${path.delimiter}${process.env.PATH}`, PORT: String(port),
      WORK_DIR: path.join(root, "work"), NODE_ENV: "production", LATEX_SERVICE_API_KEY: "test-key" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let logs = "";
  server.stdout.on("data", data => { logs += data; });
  server.stderr.on("data", data => { logs += data; });
  const exited = once(server, "exit");
  try {
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`Service did not start: ${logs}`)), 5000);
      server.stdout.on("data", () => {
        if (logs.includes("service running")) { clearTimeout(timer); resolve(); }
      });
      server.once("error", error => { clearTimeout(timer); reject(error); });
    });
    const compile = async (commitHash?: string, target = "main.tex") => {
      const response = await fetch(`${url}/compile-from-git`, {
        method: "POST", headers: { "Content-Type": "application/json", "X-API-Key": "test-key" },
        body: JSON.stringify({ gitUrl: "https://example.com/fixture.git", branch: "main", target,
          compiler: "pdflatex", commitHash }),
        signal: AbortSignal.timeout(15000),
      });
      return { response, body: await response.text() };
    };
    const first = await compile(originalCommit);
    expect(first.response.status, first.body).toBe(200);
    expect(first.body).toContain("original");
    expect(JSON.parse(first.response.headers.get("X-Dependency-Hashes")!)).toContainEqual({
      path: "main.tex", hash: gitCommand(["rev-parse", "HEAD:main.tex"]).trim(),
    });
    expect(JSON.parse(first.response.headers.get("X-Dependencies")!)).toEqual(["main.tex", "section0.tex"]);
    expect(first.response.headers.get("X-Dependencies-Complete")).toBe("1");
    await writeFile(path.join(repo, "main.tex"), "updated");
    const updatedCommit = commit();
    const updated = await compile(updatedCommit);
    expect(updated.response.status, updated.body).toBe(200);
    expect(updated.body).toContain("updated");
    // The branch advanced; a request already bound to the old revision must
    // still compile that revision, with no previous output or auxiliary files.
    const pinned = await compile(originalCommit);
    expect(pinned.response.status, pinned.body).toBe(200);
    expect(pinned.body).toContain("original");
    expect(pinned.body).not.toContain("updated");
    // Without a recorder file only the target is known, so the list is not vouched for.
    await writeFile(path.join(repo, "main.tex"), "no-fls");
    const unrecorded = await compile(commit());
    expect(unrecorded.response.status, unrecorded.body).toBe(200);
    expect(JSON.parse(unrecorded.response.headers.get("X-Dependencies")!)).toEqual(["main.tex"]);
    expect(unrecorded.response.headers.get("X-Dependencies-Complete")).toBeNull();
    for (const source of ["failure", "no-output"]) {
      await writeFile(path.join(repo, "main.tex"), source);
      const failed = await compile(commit());
      expect(failed.response.status, failed.body).toBe(400);
      expect(JSON.parse(failed.body).error).toBe("Compilation failed");
    }
    await writeFile(path.join(repo, "main.tex"), "invalid-output");
    const invalid = await compile(commit());
    expect(invalid.response.status, invalid.body).toBe(400);
    expect(JSON.parse(invalid.body).error).toBe("Compiler produced an invalid PDF");
    expect((await compile(undefined, "missing.tex")).response.status).toBe(404);
    expect((await compile("--invalid")).response.status).toBe(400);
    expect(logs.match(/Compiler finished/g)).toHaveLength(7);
  } finally {
    server.kill("SIGTERM");
    await exited;
    expect(await readdir(path.join(root, "work", "jobs"))).toEqual([]);
    await rm(root, { recursive: true, force: true });
  }
}, 60000);
