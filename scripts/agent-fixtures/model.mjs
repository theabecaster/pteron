// A stand-in for the agents' model servers, inside the container: Anthropic's messages and
// OpenAI's responses, streamed. The person's last message decides what it does.
import { createServer } from "node:http";
import { appendFileSync } from "node:fs";

const wait = (ms) => new Promise((done) => setTimeout(done, ms));
const line = (n) => `Line ${n} of the made-up report: the blue kite flew over the quiet harbour.\n\n`;

/// What to answer: text in pieces, with a pause after each, then a tool call or nothing.
function plan(said, afterTool) {
  if (afterTool) return { text: ["Done."] };
  if (/report/.test(said)) return { text: Array.from({ length: 24 }, (_, i) => line(i + 1)), pause: 400 };
  if (/run the check/.test(said)) return { text: ["I will run it."], before: 3500, tool: "shell" };
  if (/ask me/.test(said)) return { text: ["One question."], before: 500, tool: "question" };
  return { text: ["Ready."] };
}

const shell = { command: "touch checked.txt", description: "Mark the check as done" };
const secret = { questions: [{ id: "word", header: "Word", question: "Which made-up word opens the box?", isSecret: true, is_secret: true, isOther: true,
  options: [{ label: "None", description: "There is no word" }, { label: "Later", description: "Ask again later" }] }] };

function textOf(content) {
  if (typeof content === "string") return content;
  return (content ?? []).map((c) => c.text ?? "").join("\n").replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, "");
}

async function anthropic(body, send) {
  const last = body.messages.at(-1);
  const users = body.messages.filter((m) => m.role === "user" && textOf(m.content).trim());
  const afterTool = Array.isArray(last.content) && last.content.some((c) => c.type === "tool_result");
  const real = (body.tools ?? []).some((t) => t.name === "Bash");
  const p = real ? plan(textOf(users.at(-1)?.content), afterTool) : { text: ["Kite"] };
  const event = (type, data) => send(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
  event("message_start", { message: { id: "msg_1", type: "message", role: "assistant", model: body.model, content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 10, output_tokens: 1 } } });
  await wait(p.before ?? 0);
  event("content_block_start", { index: 0, content_block: { type: "text", text: "" } });
  for (const text of p.text) {
    event("content_block_delta", { index: 0, delta: { type: "text_delta", text } });
    await wait(p.pause ?? 0);
  }
  event("content_block_stop", { index: 0 });
  if (p.tool === "shell") {
    event("content_block_start", { index: 1, content_block: { type: "tool_use", id: "toolu_1", name: "Bash", input: {} } });
    event("content_block_delta", { index: 1, delta: { type: "input_json_delta", partial_json: JSON.stringify(shell) } });
    event("content_block_stop", { index: 1 });
  }
  event("message_delta", { delta: { stop_reason: p.tool === "shell" ? "tool_use" : "end_turn", stop_sequence: null }, usage: { output_tokens: 5 } });
  event("message_stop", {});
}

async function openai(body, send) {
  const input = Array.isArray(body.input) ? body.input : [{ role: "user", content: body.input }];
  const users = input.filter((i) => i.role === "user");
  const afterTool = /_output$/.test(input.at(-1)?.type ?? "");
  const said = textOf(users.at(-1)?.content);
  // Codex asks for a title in a thread of its own.
  const p = /^Generate a concise/.test(said) ? { text: ["Kite"] } : plan(said, afterTool);
  let n = 0;
  const event = (type, data) => send(`event: ${type}\ndata: ${JSON.stringify({ type, sequence_number: n++, ...data })}\n\n`);
  event("response.created", { response: { id: "resp_1", status: "in_progress", output: [] } });
  await wait(p.before ?? 0);
  const message = (text, status) => ({ id: "msg_1", type: "message", role: "assistant", status, content: text ? [{ type: "output_text", text, annotations: [] }] : [] });
  event("response.output_item.added", { output_index: 0, item: message("", "in_progress") });
  for (const delta of p.text) {
    event("response.output_text.delta", { item_id: "msg_1", output_index: 0, content_index: 0, delta });
    await wait(p.pause ?? 0);
  }
  event("response.output_item.done", { output_index: 0, item: message(p.text.join(""), "completed") });
  const item = (type, name, more) => event("response.output_item.done", { output_index: 1, item: { type, id: "call_1", call_id: "call_1", name, ...more } });
  if (p.tool === "question") item("function_call", "request_user_input", { arguments: JSON.stringify(secret) });
  if (p.tool === "shell") {
    const args = { cmd: shell.command, sandbox_permissions: "require_escalated", justification: "May I mark the check as done?" };
    item("custom_tool_call", "exec", { namespace: "functions", input: `text(await tools.exec_command(${JSON.stringify(args)}));` });
  }
  event("response.completed", { response: { id: "resp_1", status: "completed", output: [], usage: { input_tokens: 10, output_tokens: 5, total_tokens: 15 } } });
}

createServer(async (request, reply) => {
  const parts = [];
  for await (const part of request) parts.push(part);
  let body = {};
  try { body = JSON.parse(Buffer.concat(parts)); } catch {}
  appendFileSync("/tmp/model.log", `${request.method} ${request.url} ${(body.tools ?? []).map((t) => t.name).join(",").slice(0, 400)}\n`);
  const answer = /\/messages(\?|$)/.test(request.url) ? anthropic : /\/responses$/.test(request.url) ? openai : null;
  if (!answer || request.method !== "POST") {
    reply.writeHead(answer ? 405 : 404, { "content-type": "application/json" }).end("{}");
    return;
  }
  reply.writeHead(200, { "content-type": "text/event-stream" });
  await answer(body, (text) => reply.write(text));
  reply.end();
}).listen(8099, "127.0.0.1");
