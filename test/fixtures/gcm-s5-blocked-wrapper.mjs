#!/usr/bin/env node

import { dirname } from "node:path";
import { mkdirSync, renameSync, writeFileSync } from "node:fs";
import { spawn, spawnSync } from "node:child_process";

const wrapperArgs = process.argv.slice(2);
const hasInjectedConfig = wrapperArgs.length >= 3 && wrapperArgs[0] === "--config";
const binary = hasInjectedConfig ? wrapperArgs[2] : (wrapperArgs[0] ?? "");
const childArgs = hasInjectedConfig
  ? [wrapperArgs[0], wrapperArgs[1], ...wrapperArgs.slice(3)]
  : wrapperArgs.slice(1);
const readyPath = process.env.GCM_S5_READY_PATH ?? "";
const stopSeenPath = process.env.GCM_S5_STOP_SEEN_PATH ?? "";
const childEnvironment = { ...process.env };
const childDyldLibraryPath = childEnvironment.GCM_S5_CHILD_DYLD_LIBRARY_PATH ?? "";
const emitInvalidUtf8 = childEnvironment.GCM_S5_INVALID_UTF8_STDOUT === "1";
delete childEnvironment.GCM_S5_CHILD_DYLD_LIBRARY_PATH;
delete childEnvironment.GCM_S5_INVALID_UTF8_STDOUT;
if (childDyldLibraryPath.length > 0) {
  childEnvironment.DYLD_LIBRARY_PATH = childDyldLibraryPath;
}

function diagnostic(code) {
  process.stderr.write(`gcm_s5_wrapper=${code}\n`);
}

function atomicWrite(path, content) {
  mkdirSync(dirname(path), { recursive: true });
  const temporary = `${path}.tmp-${process.pid}`;
  writeFileSync(temporary, content, { mode: 0o600 });
  renameSync(temporary, path);
}

function processGroupId(pid) {
  const result = spawnSync("/bin/ps", ["-o", "pgid=", "-p", String(pid)], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
  });
  if (result.status !== 0) return 0;
  const parsed = Number.parseInt(result.stdout.trim(), 10);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : 0;
}

if (binary.length === 0 || readyPath.length === 0 || stopSeenPath.length === 0) {
  diagnostic("missing_required_input");
  process.exit(64);
}

process.on("SIGTERM", () => {
  diagnostic("term_ignored");
});

const descendant = spawn(
  process.execPath,
  ["-e", "process.on('SIGTERM',()=>{});setInterval(()=>{},1000)"],
  { detached: false, stdio: ["ignore", "inherit", "inherit"] },
);
const gcm = spawn(binary, childArgs, {
  detached: false,
  stdio: ["pipe", "pipe", "pipe"],
  env: childEnvironment,
});

let readyChildren = 0;
let stopSeen = false;
let exiting = false;

function killDescendant() {
  if (descendant.pid === undefined) return;
  try {
    process.kill(descendant.pid, "SIGKILL");
  } catch {
    // The process was already collected by the owner process group.
  }
}

function fail(code) {
  if (exiting) return;
  exiting = true;
  diagnostic(code);
  killDescendant();
  try {
    if (gcm.pid !== undefined) process.kill(gcm.pid, "SIGKILL");
  } catch {
    // The GCM child already exited.
  }
  process.stdin.pause();
  setTimeout(() => process.exit(70), 0);
}

function publishReady() {
  readyChildren += 1;
  if (readyChildren !== 2 || gcm.pid === undefined || descendant.pid === undefined) return;
  const wrapperPgid = processGroupId(process.pid);
  const gcmPgid = processGroupId(gcm.pid);
  const descendantPgid = processGroupId(descendant.pid);
  if (wrapperPgid === 0 || wrapperPgid !== gcmPgid || wrapperPgid !== descendantPgid) {
    fail("process_group_mismatch");
    return;
  }
  try {
    atomicWrite(
      readyPath,
      `${JSON.stringify({
        wrapperPid: process.pid,
        gcmPid: gcm.pid,
        descendantPid: descendant.pid,
        pgid: wrapperPgid,
      })}\n`,
    );
    if (emitInvalidUtf8) {
      process.stdout.write(Buffer.from([0xff, 0xfe, 0x0a]));
      diagnostic("invalid_utf8_emitted");
    }
  } catch {
    fail("ready_marker_failed");
  }
}

descendant.once("spawn", publishReady);
gcm.once("spawn", publishReady);
descendant.once("error", () => fail("descendant_spawn_failed"));
gcm.once("error", () => fail("gcm_spawn_failed"));

gcm.stdout.on("data", (chunk) => {
  process.stdout.write(chunk);
});
gcm.stderr.on("data", (chunk) => {
  process.stderr.write(chunk);
});
gcm.stdin.on("error", () => {
  diagnostic("gcm_stdin_closed");
});

function isStopFrame(line) {
  try {
    const decoded = JSON.parse(line.toString("utf8").trim());
    return decoded !== null && typeof decoded === "object" && decoded.type === "request" && decoded.method === "stop";
  } catch {
    return false;
  }
}

function forwardInputLine(line) {
  if (isStopFrame(line)) {
    if (!stopSeen) {
      stopSeen = true;
      try {
        atomicWrite(stopSeenPath, "1\n");
      } catch {
        fail("stop_marker_failed");
      }
    }
    return;
  }
  if (!gcm.stdin.destroyed) gcm.stdin.write(line);
}

let stdinBuffer = Buffer.alloc(0);
process.stdin.on("data", (chunk) => {
  stdinBuffer = Buffer.concat([stdinBuffer, chunk]);
  while (true) {
    const newline = stdinBuffer.indexOf(0x0a);
    if (newline < 0) break;
    const line = stdinBuffer.subarray(0, newline + 1);
    stdinBuffer = stdinBuffer.subarray(newline + 1);
    forwardInputLine(line);
  }
});
process.stdin.on("end", () => {
  if (stdinBuffer.length > 0) forwardInputLine(stdinBuffer);
  stdinBuffer = Buffer.alloc(0);
  if (!stopSeen && !gcm.stdin.destroyed) gcm.stdin.end();
});

gcm.once("exit", (code, signal) => {
  if (exiting) return;
  if (signal === "SIGTERM") {
    diagnostic("gcm_term_observed");
    return;
  }
  exiting = true;
  killDescendant();
  if (signal !== null) {
    diagnostic("gcm_signalled");
    process.stdin.pause();
    setTimeout(() => process.exit(128), 0);
  } else {
    process.stdin.pause();
    setTimeout(() => process.exit(code ?? 1), 0);
  }
});
