import { describe, test, expect, beforeAll, afterAll } from "bun:test";
import { $, spawn, file } from "bun";
import { mkdirSync, rmSync, writeFileSync } from "fs";
import { join } from "path";
import { BINARY, ensureBinary, tmpFile, trackProc, waitForLog, until } from "./helpers";

const isLinux = process.platform === "linux";

// PipeWire restarts under a running capsper whenever the desktop session ends:
// a logout stops the user's PipeWire and the next login starts a new one, while
// capsper's own service carries on. The meeting sink lived on the connection
// to the old server, so it went with it and nothing put it back -- the output
// picker lost "Capsper: Transcribe" until capsper itself was restarted.
//
// Restarting the user's real PipeWire to test that would cut their audio, so
// this test brings up a graph of its own: a private PipeWire and WirePlumber on
// a runtime directory nobody else uses, with every hardware monitor off so it
// never touches a real card.

const SINK = "test_capsper_reconnect";
const OUTPUT = "test_capsper_reconnect_out";
const NEAR = "test_capsper_reconnect_mic";
const HTTP_PORT = 43921;

// A socket path has to fit in 108 bytes, which a temp directory under a long
// scratch path does not, so the runtime directory sits under the user's own.
const RUNTIME = `/run/user/${process.getuid?.() ?? 1000}/capsper-test-${process.pid}`;
const HOME = tmpFile("capsper-reconnect-home", "");

const ENV: Record<string, string> = {
    ...(process.env as Record<string, string>),
    XDG_RUNTIME_DIR: RUNTIME,
    PIPEWIRE_RUNTIME_DIR: RUNTIME,
    XDG_CONFIG_HOME: join(HOME, "config"),
    XDG_STATE_HOME: join(HOME, "state"),
};
delete ENV.PIPEWIRE_REMOTE;
// WirePlumber reaches for the session bus to reserve devices. With no devices
// to reserve it has no need of it, and leaving the user's bus in reach would
// let it talk to their real session.
delete ENV.DBUS_SESSION_BUS_ADDRESS;

const WIREPLUMBER_CONF = `wireplumber.profiles = {
  main = {
    monitor.alsa = disabled
    monitor.alsa-midi = disabled
    monitor.bluez = disabled
    monitor.bluez-midi = disabled
    monitor.v4l2 = disabled
    monitor.libcamera = disabled
  }
}
`;

let pipewire: ReturnType<typeof spawn> | null = null;
let wireplumber: ReturnType<typeof spawn> | null = null;

async function nodeNames(): Promise<string[]> {
    const { stdout, exitCode } = await $`pw-dump`.env(ENV).quiet().nothrow();
    if (exitCode !== 0) return [];
    try {
        return JSON.parse(stdout.toString())
            .filter((o: any) => o.type === "PipeWire:Interface:Node")
            .map((o: any) => o.info?.props?.["node.name"] ?? "");
    } catch {
        return [];
    }
}

async function nullNode(name: string, mediaClass: string): Promise<void> {
    const props =
        `{ factory.name = support.null-audio-sink node.name = ${name} ` +
        `media.class = ${mediaClass} object.linger = true audio.position = [ FL FR ] }`;
    await $`pw-cli create-node adapter ${props}`.env(ENV).quiet();
}

/** Bring the private graph up, with the nodes capsper is pointed at. */
async function startGraph(): Promise<void> {
    pipewire = spawn(["pipewire"], { env: ENV, stdout: "ignore", stderr: "ignore" });
    trackProc(pipewire);
    await until("the private PipeWire to answer", async () =>
        (await $`pw-cli info 0`.env(ENV).quiet().nothrow()).exitCode === 0);

    wireplumber = spawn(["wireplumber"], { env: ENV, stdout: "ignore", stderr: "ignore" });
    trackProc(wireplumber);
    await until("WirePlumber to join the graph", async () =>
        (await nodeNames()).length > 0 &&
        (await $`pw-cli ls Client`.env(ENV).quiet().nothrow()).stdout.toString().includes("WirePlumber"));

    await nullNode(OUTPUT, "Audio/Sink");
    await nullNode(NEAR, "Audio/Source/Virtual");
}

/** Take the whole graph down, as a logout does. */
async function stopGraph(): Promise<void> {
    for (const proc of [wireplumber, pipewire]) {
        if (!proc) continue;
        try { proc.kill(); } catch {}
        await proc.exited;
    }
    wireplumber = pipewire = null;
}

/** Play a short tone into the sink, as a meeting app would. */
async function playIntoSink(): Promise<void> {
    const tone = tmpFile("capsper-reconnect-tone", ".wav");
    await $`ffmpeg -y -f lavfi -i ${"sine=frequency=440:duration=2:sample_rate=48000"} -ac 2 ${tone}`.quiet();
    await $`pw-play --target ${SINK} ${tone}`.env(ENV).quiet();
    rmSync(tone, { force: true });
}

function count(text: string, pattern: RegExp): number {
    return (text.match(new RegExp(pattern.source, "g")) ?? []).length;
}

describe.skipIf(!isLinux)("virtual sink: PipeWire restarts", () => {
    let capsper: ReturnType<typeof spawn>;
    let logFile = "";
    let sessionsDir = "";

    beforeAll(async () => {
        ensureBinary();
        mkdirSync(RUNTIME, { recursive: true, mode: 0o700 });
        mkdirSync(join(HOME, "config", "wireplumber", "wireplumber.conf.d"), { recursive: true });
        writeFileSync(join(HOME, "config", "wireplumber", "wireplumber.conf.d", "90-no-devices.conf"), WIREPLUMBER_CONF);
        await startGraph();

        sessionsDir = tmpFile("capsper-reconnect-sessions", "");
        const configFile = join(HOME, "capsper.zon");
        writeFileSync(
            configFile,
            `.{ .meeting = .{ .enabled = true, .sink_name = "${SINK}", .output = "${OUTPUT}",` +
                ` .near = "${NEAR}", .aec = .{ .enabled = false }, .idle_close_seconds = 1,` +
                ` .dir = "${sessionsDir}" }, .http = .{ .port = ${HTTP_PORT} } }\n`,
        );

        logFile = tmpFile("capsper-reconnect", ".log");
        capsper = spawn([BINARY, "--config", configFile], {
            env: ENV,
            stdout: "ignore",
            stderr: Bun.file(logFile),
        });
        trackProc(capsper);
        await waitForLog(logFile, new RegExp(`Meeting sink '${SINK}' is up`), capsper, 180);
    }, 240_000);

    afterAll(async () => {
        if (capsper) {
            try { capsper.kill(); } catch {}
            await capsper.exited;
        }
        await stopGraph();
        for (const path of [RUNTIME, HOME, sessionsDir, logFile]) {
            if (path) rmSync(path, { recursive: true, force: true });
        }
    });

    test("records a call before the restart", async () => {
        await until("the sink to reach the graph", async () => (await nodeNames()).includes(SINK));
        await playIntoSink();
        await waitForLog(logFile, /session opened/, capsper, 30);
        await waitForLog(logFile, /session (closed|discarded)/, capsper, 30);
    }, 60_000);

    test("puts the sink back in the graph when PipeWire comes back", async () => {
        await stopGraph();
        await startGraph();

        const back = await until(
            "the sink to come back",
            async () => (await nodeNames()).includes(SINK),
            { timeoutSec: 15 },
        );
        expect(back).toBe(true);
    }, 60_000);

    test("still records a call played into the new sink", async () => {
        // The sink being back is not the whole of it: gate 1 watches the sink
        // on a connection of its own, and a watch left on the old server would
        // count no streams for ever, so no call would open a session.
        await playIntoSink();
        await until("a second session to open", async () =>
            count(await file(logFile).text(), /session opened/) >= 2,
            { timeoutSec: 30 });
        expect(capsper.exitCode).toBeNull();
    }, 60_000);
});
