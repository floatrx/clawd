// orca-deck bridge: reads and writes an Orca chat agent session through the runtime RPCs the Orca
// clients use. Runs under Orca's own Electron in node mode, so Orca's runtime client and its helpers
// resolve exactly as they do for the CLI (same pattern as reveal.cjs):
//
//   ELECTRON_RUN_AS_NODE=1 /Applications/Orca.app/Contents/MacOS/Orca agent.cjs history <sessionId>
//   ELECTRON_RUN_AS_NODE=1 /Applications/Orca.app/Contents/MacOS/Orca agent.cjs say <sessionId>   (text on stdin)
//   ELECTRON_RUN_AS_NODE=1 /Applications/Orca.app/Contents/MacOS/Orca agent.cjs answer <sessionId> (JSON on stdin)
//   ELECTRON_RUN_AS_NODE=1 /Applications/Orca.app/Contents/MacOS/Orca agent.cjs context|stop <sessionId>
//
// history → {"message": <newest assistant text>, "working": bool, "fence": n, "question"?: {…}} — `question` is
//           the newest pending question the user can act on (an AskUserQuestion), as Orca's renderer finds it.
// say     → {"sent": true, "dispatch": <agent.send status>} — Orca's `agent.send` RPC (the `orca agent send`
//           path): the server builds the message; a busy chat queues it behind the running turn.
// answer  → {"answered": true[, "via": "message"]} — stdin {"itemId", "revision", "optionId" | "answers"};
//           agentSession.respondToQuestion with the envelope Orca's renderer builds (fingerprint method
//           "agentSession.respondTo:question"). Orca 1.4.321 refuses that from the bridge, so on its refusal the
//           turn is stopped and the picked labels go as a plain message ("via": "message").
// context → {"used", "window", "percentage", "model"} — the latest turn's contextUsage (the knob's Context app).
// stop    → {"stopped": true} — agentSession.cancel without a turn id: stops what is in flight (Orca's Stop).
// Every failure prints {"error": …} and exits 1. The text is read from stdin so it never shows up in `ps`.
const OUT = "/Applications/Orca.app/Contents/Resources/app.asar.unpacked/out";
// Orca moves its internals between releases (2026-11-12: shared/ → shared/agent-session/{requests,lifecycle}/):
// take the first path that exists.
function requireFirst(paths) {
  for (const path of paths) {
    try {
      return require(OUT + path);
    } catch (error) {
      if (error.code !== "MODULE_NOT_FOUND") throw error;
    }
  }
  throw new Error("Orca module not found: " + paths.join(" | "));
}
// Orca 1.4.259 (2026-11-14) split cli/runtime-client.js into cli/runtime/{client,metadata}.js: every send failed
// with "exit 1" (MODULE_NOT_FOUND) until this looked in both places.
const { RuntimeClient } = requireFirst(["/cli/runtime/client.js", "/cli/runtime-client.js"]);
const { getDefaultUserDataPath } = requireFirst(["/cli/runtime/profile/metadata.js", "/cli/runtime/metadata.js",
  "/cli/runtime-client.js"]);
// Orca 1.4.299 (2026-12-08) moved metadata to cli/runtime/profile/ and the mutation helpers to
// shared/agent-session/lifecycle/operations/, and dropped the send-mutation helpers from out/: every say failed
// with "exit 1" again. `say` now goes through `agent.send`, the RPC `orca agent send` uses (the server builds
// the mutation), so it no longer depends on those internals.
const mutation = requireFirst(["/shared/agent-session/lifecycle/operations/structured-agent-session-mutation.js",
  "/shared/agent-session/lifecycle/structured-agent-session-mutation.js", "/shared/structured-agent-session-mutation.js"]);
const { randomBytes } = require("node:crypto");

const [mode, sessionId] = process.argv.slice(2);
const HISTORY_LIMIT = 40;

function textOf(body) {
  return (body.blocks || []).filter((block) => block.type === "text").map((block) => block.text).join("").trim();
}

async function tail(client) {
  const answer = await client.call("agentSession.history", { sessionId, direction: "tail", limit: HISTORY_LIMIT });
  const page = (answer.result ?? answer).page;
  if (!page) throw new Error("no history page: " + JSON.stringify(answer).slice(0, 200));
  return page;
}

function newestAssistantText(page) {
  const items = [...(page.items || [])].sort((a, b) => (a.sequence ?? 0) - (b.sequence ?? 0));
  for (let i = items.length - 1; i >= 0; i--) {
    const body = items[i].body || {};
    if (body.kind === "message" && body.role === "assistant") {
      const text = textOf(body);
      if (text) return text;
    }
  }
  return "";
}

// The newest question the user can still answer: pending, and actionable per the page (the renderer's filter).
// `answerable` is false when the watch cannot answer it with one tap: several questions, multi-select, or no
// options (free text only). `questions` carries every question; `groupAnswerable`: each has options, so the knob
// can answer them all (multi-select too) with `answers`.
function pendingQuestion(page) {
  const actionable = new Set(page.actionablePromptIds || []);
  const items = [...(page.items || [])].sort((a, b) => (a.sequence ?? 0) - (b.sequence ?? 0));
  for (let i = items.length - 1; i >= 0; i--) {
    const item = items[i];
    const body = item.body || {};
    if (body.kind !== "question" || body.resolution?.state !== "pending" || !actionable.has(item.itemId)) continue;
    const questions = body.questions || [{ question: body.question, options: body.options, multiSelect: false }];
    const first = questions[0] || {};
    const options = (first.options || body.options || []).map((option) => ({ id: option.id, label: option.label }));
    return {
      itemId: item.itemId,
      revision: item.revision,
      text: first.question || body.question || "",
      ...(first.header ? { header: first.header } : {}),
      options,
      answerable: questions.length === 1 && first.multiSelect !== true && options.length > 0,
      ...(body.questions ? {
        questions: body.questions.map((q) => ({
          id: q.id, text: q.question || "", ...(q.header ? { header: q.header } : {}), multiSelect: q.multiSelect === true,
          options: (q.options || []).map((option) => ({ id: option.id, label: option.label })),
        })),
        groupAnswerable: body.questions.length > 0 && body.questions.every((q) => (q.options || []).length > 0),
      } : {}),
    };
  }
  return null;
}

// Orca's refusal of an answer from anything but its own desktop / mobile clients (orcad-server.js, vou()).
const ONLY_A_PERSON = /Only a person using Orca desktop or mobile/;

// agentSession.cancel without a turn id: stops what is in flight (Orca's Stop button).
async function cancel(client, page) {
  const fields = {};
  const envelope = {
    sessionId,
    clientOperationId: `${Date.now()}-${randomBytes(16).toString("hex")}`,
    expectedRuntimeFence: page.fence ?? null,
    payloadFingerprint: mutation.structuredAgentSessionPayloadFingerprint({ method: "agentSession.cancel", sessionId, fields }),
  };
  const answer = (await client.call("agentSession.cancel", { envelope, ...fields })).result;
  if (!answer || answer.ok !== true) {
    throw new Error(answer?.refusal?.details?.reason || answer?.refusal?.code || "stop refused");
  }
}

// The picked options as the text a person would type: one line per question, the option labels in the order
// the question lists them. Throws when an id is not an option of the pending question (a stale pick).
function answerText(question, request) {
  const questions = question.questions || [{ id: null, text: question.text, options: question.options }];
  const picks = Array.isArray(request.answers)
    ? request.answers
    : [{ questionId: questions[0].id, optionIds: [request.optionId] }];
  const lines = picks.map((pick) => {
    const asked = questions.find((q) => q.id === pick.questionId) || (questions.length === 1 ? questions[0] : null);
    if (!asked) throw new Error("answer names an unknown question");
    const labels = asked.options.filter((option) => (pick.optionIds || []).includes(option.id)).map((option) => option.label);
    if (labels.length !== (pick.optionIds || []).length || labels.length === 0) throw new Error("answer names an unknown option");
    return `«${asked.text}» → ${labels.join(", ")}`;
  });
  return lines.length === 1 ? `Відповідь на твоє питання ${lines[0]}` : `Відповіді на твої питання:\n${lines.join("\n")}`;
}

// The fallback for Orca's refusal: stop the turn, wait until it has ended (a send into a stopping turn lands in
// the queue, and Orca pauses the queue after a Stop), then send the answer as a person's message.
async function answerAsMessage(client, page, request) {
  const question = pendingQuestion(page);
  if (!question || question.itemId !== request.itemId) throw new Error("the question is no longer pending");
  const text = answerText(question, request);
  await cancel(client, page);
  for (let waited = 0; ; waited += 500) {
    if ((await tail(client)).working !== true) break;
    if (waited >= 15000) throw new Error("the turn did not stop");
    await new Promise((resolve) => setTimeout(resolve, 500));
  }
  const sent = (await client.call("agent.send", { id: "orca_session_id:" + sessionId, text })).result;
  if (!sent || sent.status === "refused") throw new Error(sent?.message || sent?.code || "send refused");
}

function readStdin() {
  return new Promise((resolve) => {
    let data = "";
    process.stdin.setEncoding("utf8");
    process.stdin.on("data", (chunk) => (data += chunk));
    process.stdin.on("end", () => resolve(data));
  });
}

(async () => {
  if (!sessionId) throw new Error("usage: agent.cjs history|context|stop|say|answer <sessionId>");
  const client = new RuntimeClient(getDefaultUserDataPath(), undefined, null, null);
  if (mode === "history") {
    const page = await tail(client);
    const question = pendingQuestion(page);
    process.stdout.write(JSON.stringify({
      message: newestAssistantText(page), working: page.working === true, fence: page.fence,
      ...(question ? { question } : {}),
    }) + "\n");
    return;
  }
  if (mode === "context") {  // the knob's Context app: how full the session's window is (the turn's contextUsage)
    const page = await tail(client);
    const used = page.latestTurn?.turn?.contextUsage?.used || {};
    process.stdout.write(JSON.stringify({
      used: used.usedTokens ?? null, window: used.windowTokens ?? null, percentage: used.percentage ?? null, model: used.model ?? null,
    }) + "\n");
    return;
  }
  if (mode === "stop") {  // the knob's Turns app: stop whatever the session has in flight (Orca's Stop button)
    await cancel(client, await tail(client));
    process.stdout.write(JSON.stringify({ stopped: true }) + "\n");
    return;
  }
  if (mode === "answer") {
    const request = JSON.parse((await readStdin()) || "{}");
    // Several questions or a multi-select go as one "question-group:" option, the encoding Orca's own renderer
    // uses (its eV / nV: JSON of [{questionId, optionIds}], "%" escaped).
    if (Array.isArray(request.answers)) {
      request.optionId = "question-group:" + JSON.stringify(request.answers.map((a) => ({
        questionId: a.questionId, optionIds: a.optionIds,
      }))).replaceAll("%", "%25");
    }
    if (typeof request.itemId !== "string" || typeof request.optionId !== "string" || !Number.isInteger(request.revision)) {
      throw new Error("answer needs itemId, revision and optionId");
    }
    const page = await tail(client);
    const fields = { itemId: request.itemId, expectedRevision: request.revision, optionId: request.optionId };
    const envelope = {
      sessionId,
      clientOperationId: `${Date.now()}-${randomBytes(16).toString("hex")}`,
      expectedRuntimeFence: page.fence ?? null,
      payloadFingerprint: mutation.structuredAgentSessionPayloadFingerprint({
        method: "agentSession.respondTo:question", sessionId, fields,
      }),
    };
    let answer;
    try {
      answer = (await client.call("agentSession.respondToQuestion", { envelope, ...fields })).result;
    } catch (error) {
      if (!ONLY_A_PERSON.test(String(error?.message ?? error))) throw error;
      // Orca 1.4.321+ takes answers from its desktop / mobile clients only. The bridge never poses as one: it
      // stops the turn (which closes the question, as Esc does) and sends the picked options as a plain message.
      await answerAsMessage(client, page, request);
      process.stdout.write(JSON.stringify({ answered: true, via: "message" }) + "\n");
      return;
    }
    if (!answer || answer.ok !== true) {
      throw new Error(answer?.refusal?.details?.reason || answer?.refusal?.code || "answer refused");
    }
    process.stdout.write(JSON.stringify({ answered: true }) + "\n");
    return;
  }
  if (mode === "say") {
    const text = (await readStdin()).trim();
    if (!text) throw new Error("empty text");
    // A busy chat queues it behind the running turn, as a person's message would (`orca agent send` without --now).
    const answer = (await client.call("agent.send", { id: "orca_session_id:" + sessionId, text })).result;
    if (!answer || answer.status === "refused") throw new Error(answer?.message || answer?.code || "send refused");
    process.stdout.write(JSON.stringify({ sent: true, dispatch: answer.status ?? null }) + "\n");
    return;
  }
  throw new Error(`unknown mode "${mode}": use history, context, stop, say or answer`);
})().catch((error) => {
  process.stdout.write(JSON.stringify({ error: String(error?.message ?? error) }) + "\n");
  process.exit(1);
});
