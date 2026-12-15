#!/usr/bin/env node
// Run from the repo root. Add a rule only when you can replay a real regression.
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { posix } from 'node:path';
import { parseArgs } from 'node:util';

const started = performance.now();
const { values: { base } } = parseArgs({ options: { base: { type: 'string' } } });
const git = (...args) => execFileSync('git', args, { encoding: 'utf8' });
const files = new Set(git('ls-files', '-z').split('\0').filter(Boolean));
const read = file => readFileSync(file, 'utf8').replaceAll('\r\n', '\n');
const code = /\.(?:cs|xaml|swift|ps1|sh|[cm]?js)$/i;
let problems = 0;

function report(file, line, message) {
  console.error(file + ':' + line + '  ' + message);
  problems++;
}

// Never echo matching lines. A finding may contain a real credential.
const credential = /\b(?:gh[pousr]_\w{30,}|github_pat_\w{30,}|sk-(?:proj-|ant-|or-)?[\w-]{24,}|AKIA[A-Z0-9]{16}|AIza[\w-]{35}|xox[baprs]-[\w-]{24,})\b|-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----/;
const literal = /\b(?:[A-Z0-9_]+_(?:TOKEN|SECRET|API_KEY|PASSWORD)|apiKey|clientSecret|password)\b["']?\s*[:=]\s*(["'])[^'"\s$<>{}]{8,}\1/;
const blanket = /^\s*(?:#pragma\s+warning\s+disable\s*(?:\/\/.*)?|\/\/\s*swiftlint:disable\s+all|\/\*\s*eslint-disable\s*\*\/)\s*$/;

for (const file of files) {
  if (!existsSync(file)) continue; // Local deletion pending git add.
  if (/(^|\/)(?:\.env(?:\..+)?|[^/]+\.(?:pfx|p12))$/i.test(file) && !/\.(example|sample|template)$/.test(file)) {
    report(file, 1, 'Keep local credentials and signing files out of Git.');
    continue;
  }
  if (/\.(?:exe|dll|dmg|pdb|nupkg)$/i.test(file) || /^(?:\.dev|publish|src\/Framelock\/(?:bin|obj)|src\/Framelock\.Mac\/(?:\.build|dist))\//.test(file)) {
    report(file, 1, 'Remove build output. Restore FFmpeg with tools/restore-ffmpeg.ps1.');
    continue;
  }
  if (!code.test(file) && !/\.(?:md|txt|ya?ml|json|csproj|xml|config|manifest)$/i.test(file)) continue;
  const lines = read(file).split('\n');
  for (const [i, line] of lines.entries()) {
    if (/^(?:<{7}|>{7}|\|{7})(?:\s|$)/.test(line))
      report(file, i + 1, 'Resolve the merge conflict.');
    if (credential.test(line) || (!/\.(?:md|txt)$/i.test(file) && literal.test(line)))
      report(file, i + 1, 'Remove the credential and rotate it if exposed.');
    if (code.test(file) && blanket.test(line))
      report(file, i + 1, 'Fix the warning or suppress only the named diagnostic.');
  }
}

// Only measure new code against a supplied base. Existing large files are not failures.
if (base) {
  const added = new Set(git('diff', '--diff-filter=A', '--name-only', '-z', base, '--').split('\0'));
  let net = 0;
  for (const row of git('-c', 'core.quotePath=false', 'diff', '--numstat', base, '--').split('\n')) {
    const [plus, minus, file] = row.split('\t');
    if (!code.test(file) || plus === '-') continue;
    net += Number(plus) - Number(minus);
    if (added.has(file) && Number(plus) > 600)
      report(file, 601, 'Split this new file at an existing responsibility boundary.');
    if (/(?:Tests\.(?:cs|swift)|\.test\.mjs)$/i.test(file) && Number(plus) > 350)
      report(file, 1, 'Keep the test focused on the regression.');
  }
  if (net > 150 && /^(?:fix|bugfix|hotfix)\b/i.test(process.env.PR_TITLE))
    report('PR', 1, 'Bug fix adds ' + net + ' net source lines. Simplify or get lead review.');
}

// Map entries are relative file links. Check Git spelling even on Windows.
const map = 'docs/FEATURE-MAP.md';
let links = 0;
for (const [i, line] of read(map).split('\n').entries()) {
  for (const [, target] of line.matchAll(/\]\(([^)]+)\)/g)) {
    if (/^(?:https?:|#)/.test(target)) continue;
    const path = posix.join('docs', target.split('#')[0]);
    if (!files.has(path) || !existsSync(path))
      report(map, i + 1, 'Fix the link to ' + path + ' or stage its target.');
    links++;
  }
}

// Windows recording startup, PR #6 and commits eca9e24 and 7bb9b2b.
const controller = 'src/Framelock/Engine/RecorderController.cs';
// Limit each check to one method. Pause and stop legitimately request keyframes
// without opening a new file. Ignore commented-out calls but preserve line numbers.
function csharp(file) {
  return read(file).replace(/\/\/.*|\/\*[\s\S]*?\*\//g, comment => comment.replace(/[^\n]/g, ''));
}

const source = csharp(controller);
for (const method of ['StartRecordingAsync', 'SplitNow']) {
  const declaration = new RegExp('^([ \\t]*)(?:public|private|internal)\\b[^\\n]*\\b' + method + '\\s*\\(.*?^\\1}', 'ms');
  const match = declaration.exec(source);
  if (!match) {
    report(controller, 1, 'Update the recording checks for the new location of ' + method + '.');
    continue;
  }
  const body = match[0];
  const line = source.slice(0, match.index).split('\n').length;
  const sink = body.search(/\bCreateSink\s*\(/);
  const cut = body.search(/\bRequestKeyframe\s*\(/);
  if (sink < 0 || cut < sink)
    report(controller, line, method + ' must attach the file sink before requesting a keyframe or lose the first frames.');

  if (method !== 'StartRecordingAsync') continue;
  const countdown = body.indexOf('CountdownRequested');
  const before = body.slice(0, countdown);
  if (!/\bBuildPath\s*\(/.test(before))
    report(controller, line, 'Validate the output path before showing the countdown.');
  if (!/\bEnsureMicReadyAsync\s*\(/.test(before) || !body.slice(countdown, sink).includes('IsMicCapturing'))
    report(controller, line, 'Confirm the mic before countdown and recheck it before recording to avoid a silent take.');
}

// 93517bd: AMF only marked IDR packets as keyframes. Cuts ran up to a full GOP late.
const encoder = 'src/Framelock/Encoding/VideoEncoder.cs';
const options = csharp(encoder);
for (const family of ['Amf', 'Qsv']) {
  const branch = new RegExp('case\\s+EncoderFamily\\.' + family + '\\s*:');
  const start = options.search(branch);
  const line = start < 0 ? 1 : options.slice(0, start).split('\n').length;
  const block = options.slice(start).split(/case\s+EncoderFamily\./)[1];
  if (!/Opt\(\s*"forced_idr"\s*,\s*"1"\s*\)/.test(block))
    report(encoder, line, 'Enable forced_idr for ' + family + ' so pause and stop cut on time.');

  // a2a2ced: 4K HEVC/AV1 with CQP crashed inside AMD's driver.
  if (family === 'Amf' && !/Opt\(\s*"rc"\s*,\s*"qvbr"\s*\)/.test(block))
    report(encoder, line, 'Keep the AMF QVBR path for 4K HEVC and AV1.');
}

// Mac port session, 2026-12-14: replay the two known pause/resume failures.
const writer = 'src/Framelock.Mac/Sources/Framelock/Encoding/RecordingWriter.swift';
for (const [i, line] of read(writer).split('\n').entries()) {
  if (/^\s*AVVideoAllowFrameReorderingKey\s*:\s*true\b/.test(line))
    report(writer, i + 1, 'Keep frame reordering off for H.264 or fragmented MP4 can fail on resume.');
  if (/^\s*(?:writtenAudioFrames\s*=\s*targetAudioFrames|pauseCutoffFileTime\s*=\s*videoEnd)\b/.test(line))
    report(writer, i + 1, 'Keep audio time monotonic when audio leads video across a pause.');
}

// 463ca84: a recoverable take can be the only file left after a crash.
const names = 'src/Framelock.Mac/Sources/Framelock/Core/Formatters.swift';
const naming = read(names).replace(/\/\/.*/g, '');
if (/fileExists\(atPath:\s*candidate\.path/.test(naming) && !/recordingPath\(for:\s*candidate\)/.test(naming))
  report(names, 1, 'Reserve the unfinished .recording file when picking the next name.');

// PR #3: a tag lookup can miss the draft we just created.
const release = '.github/workflows/release.yml';
for (const [i, line] of read(release).split('\n').entries()) {
  if (/^\s*gh\s+release\s+upload\b/.test(line))
    report(release, i + 1, 'Upload assets directly to the new draft using its upload_url.');
}

if (problems) process.exitCode = 1;
console.log('Slop Guard checked ' + links + ' links, found ' + problems + ' problems in ' +
  Math.round(performance.now() - started) + ' ms.');
