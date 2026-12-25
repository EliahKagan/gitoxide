// Test that this example really works when its page is opened in a browser.
//
// This is checked in headless Chrome for each way of running the example:
//
// - `npm run build`, with nothing but the resulting `dist` directory served.
// - `npm run serve`, as the readme recommends.
//
// In both cases, opening `/` must load the page, its JavaScript, and its
// WebAssembly, which must use `gix-reqwest` to fetch a commit from the GitHub
// API and hand it back to be logged to the browser console. How the page is
// generated doesn't matter.
//
// Chrome is told to answer the API request with a made-up commit, because the
// real API's rate limits would make this unreliable. So this can't tell if the
// real API changes.
//
// This runs code from the example's npm packages with your full access, as
// running the example itself does. So `just qa` leaves it out, and only the
// `gix-reqwest` workflow runs it automatically.
//
// This needs Node.js, Chrome, `wasm-pack`, and Rust with the
// `wasm32-unknown-unknown` target. Without `wasm-pack`, the example's webpack
// plugin would install the latest version from npm. To use locked dependencies,
// first copy the workspace's `Cargo.lock` here and run `npm ci --ignore-scripts`.
//
// Set `CHROME` to the browser's path if it is not available as `google-chrome`.
// Port 8080 must be free.

import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, openSync, readFileSync, rmSync } from 'node:fs';
import { readdir, readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

const TIMEOUT_MS = 60_000;
const PORT = 8080;
process.chdir(import.meta.dirname);

const tmp = mkdtempSync(join(tmpdir(), 'wasm-github-fetch-'));
const chromeLog = join(tmp, 'chrome.log');
const chromeLogFd = openSync(chromeLog, 'w');
const children = [];

// Clean up on success, failure and signals alike. Each program has its own
// process group, because stopping only `npm` can leave the dev server running.
process.on('exit', (code) => {
    for (const { pid } of children) {
        try {
            process.kill(-pid, 'SIGKILL');
        } catch {
            // Nothing in the group is still running, or it never started.
        }
    }
    if (code !== 0) console.error(`Chrome's own output:\n${readFileSync(chromeLog, 'utf8') || '(nothing)'}`);
    try {
        rmSync(tmp, { recursive: true, force: true, maxRetries: 10 });
    } catch (error) {
        console.warn(error); // This must not affect the result of the test.
    }
});
for (const signal of ['SIGHUP', 'SIGINT', 'SIGQUIT', 'SIGTERM']) process.on(signal, () => process.exit(1));

function start(command, args, stdio) {
    const child = spawn(command, args, { stdio, detached: true });
    children.push(child);
    return child;
}

/** Start Chrome, and return a function that opens `url` and checks the page. */
async function startChrome() {
    // Chrome's debugging protocol is JSON messages, each ending in a null byte,
    // on file descriptors 3 (to Chrome) and 4 (from Chrome).
    const chrome = start(
        process.env.CHROME ?? 'google-chrome',
        ['--headless', '--no-first-run', '--remote-debugging-pipe', `--user-data-dir=${tmp}`],
        ['ignore', chromeLogFd, chromeLogFd, 'pipe', 'pipe'],
    );
    await once(chrome, 'spawn');

    // Fail at once if Chrome exits, whatever the test is waiting for. Writing to
    // it can then fail too, but that error would be less clear.
    chrome.on('exit', (code, signal) => {
        throw new Error(`Chrome exited early (${signal ?? `status ${code}`})`);
    });
    chrome.stdio[3].on('error', () => {});

    const replies = new Map();
    let onEvent = () => {};
    let nextId = 1;
    const send = (method, params = {}, sessionId = undefined) => {
        const id = nextId++;
        chrome.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + '\0');
        return new Promise((resolve, reject) => {
            replies.set(id, { resolve, reject });
            setTimeout(() => reject(new Error(`Chrome did not answer ${method}`)), TIMEOUT_MS / 2).unref();
        });
    };
    let buffer = '';
    chrome.stdio[4].setEncoding('utf8').on('data', (chunk) => {
        const messages = (buffer + chunk).split('\0');
        buffer = messages.pop();
        for (const { id, error, result, method, params } of messages.map((m) => JSON.parse(m))) {
            if (id === undefined) onEvent(method, params);
            else if (error) replies.get(id).reject(new Error(error.message));
            else replies.get(id).resolve(result);
        }
    });

    return async function checkPage(url) {
        // This is different each time, so it can only have come from here.
        const sha = randomUUID();
        const person = { name: 'Stub Author', email: 'stub@example.com' };
        const branch = { name: 'stub', commit: { sha, commit: { author: person, committer: person } } };

        const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
        const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
        const seen = [];
        const logged = new Promise((resolve) => {
            onEvent = (method, params) => {
                if (method === 'Fetch.requestPaused') {
                    const found = params.request.method === 'GET' &&
                        params.request.url === 'https://api.github.com/repos/rustwasm/wasm-bindgen/branches/master';
                    // This fails if the dev server just reloaded the page. It will then ask again.
                    send('Fetch.fulfillRequest', {
                        requestId: params.requestId,
                        responseCode: found ? 200 : 404,
                        responseHeaders: [{ name: 'Access-Control-Allow-Origin', value: '*' }],
                        body: Buffer.from(JSON.stringify(found ? branch : {})).toString('base64'),
                    }, sessionId).catch((error) => seen.push(`(could not answer the API request: ${error.message})`));
                } else if (method === 'Runtime.consoleAPICalled') {
                    const message = params.args.map((arg) => arg.value ?? arg.description).join(' ');
                    seen.push(message);
                    if ([sha, person.name, person.email].every((v) => message.includes(v))) resolve(true);
                } else if (method === 'Runtime.exceptionThrown') {
                    const { text, exception } = params.exceptionDetails;
                    seen.push(exception?.description ?? text);
                }
            };
        });
        await send('Runtime.enable', {}, sessionId);
        await send('Fetch.enable', { patterns: [{ urlPattern: 'https://api.github.com/*' }] }, sessionId);
        await send('Page.navigate', { url }, sessionId);
        const ok = await Promise.race([logged, sleep(TIMEOUT_MS / 2, false, { ref: false })]);
        await send('Target.closeTarget', { targetId });
        if (!ok) throw new Error(`${url} did not log the fetched commit. It logged:\n${seen.join('\n') || '(nothing)'}`);
    };
}

/** Wait until `url` can be loaded, but not after `server` has exited. */
async function waitForServer(url, server) {
    const deadline = Date.now() + TIMEOUT_MS;
    while (server.exitCode === null && server.signalCode === null && Date.now() < deadline) {
        const response = await fetch(url, { signal: AbortSignal.timeout(5_000) }).catch(() => null);
        if (response?.ok) return;
        await sleep(250);
    }
    throw new Error(`${url} could not be loaded from \`npm run serve\``);
}

// Start each check without earlier output, which could hide missing files.
function removeOutput() {
    for (const dir of ['dist', 'pkg']) rmSync(dir, { recursive: true, force: true });
}

const checkPage = await startChrome();

removeOutput();
const types = { html: 'text/html', js: 'text/javascript', wasm: 'application/wasm' };
const distServer = createServer(async (request, response) => {
    const name = request.url.split('?')[0].slice(1) || 'index.html';
    // Require the exact name of a file in `dist`, even where file names ignore case.
    const files = await readdir('dist', { recursive: true }).catch(() => []);
    const body = files.includes(name) ? await readFile(join('dist', name)).catch(() => null) : null;
    response.writeHead(body ? 200 : 404, { 'Content-Type': types[name.split('.').pop()] ?? 'text/plain' });
    response.end(body);
});
await once(distServer.listen(PORT, 'localhost'), 'listening');
const [buildStatus] = await once(start('npm', ['run', 'build'], 'inherit'), 'exit');
if (buildStatus !== 0) throw new Error('`npm run build` failed');
await checkPage(`http://localhost:${PORT}/`);
console.log('build: ok: the page logged the commit its WebAssembly fetched');

removeOutput();
// The dev server uses the same port.
distServer.closeAllConnections();
await once(distServer.close(), 'close');
const devServer = start('npm', ['run', 'serve', '--', '--host', 'localhost', '--port', PORT], 'inherit');
await waitForServer(`http://localhost:${PORT}/`, devServer);
await checkPage(`http://localhost:${PORT}/`);
console.log('serve: ok: the page logged the commit its WebAssembly fetched');
process.exit(); // The dev server and Chrome are still running.
