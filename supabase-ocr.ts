// Facturas — распознавание сканов счетов (Supabase Edge Function «ocr»).
// Ключ Anthropic хранится в секретах Supabase (ANTHROPIC_API_KEY) и в браузер не попадает.
// Пользоваться могут только администратор и бухгалтер.
import { createClient } from "npm:@supabase/supabase-js@2";

const MODEL = "claude-sonnet-5-5";
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...cors, "content-type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  try {
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const secret = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || (() => {
      try { const o = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}"); return o.default || Object.values(o)[0] || ""; }
      catch { return ""; }
    })();
    const admin = createClient(Deno.env.get("SUPABASE_URL")!, secret as string);
    const { data: u, error: ue } = await admin.auth.getUser(token);
    if (ue || !u?.user) return json({ error: "auth" }, 401);
    const { data: p } = await admin.from("profiles").select("role").eq("id", u.user.id).maybeSingle();
    if (!p || !["admin", "accountant"].includes(p.role)) return json({ error: "forbidden" }, 403);

    const key = Deno.env.get("ANTHROPIC_API_KEY");
    if (!key) return json({ error: "no_key" }, 500);

    const { prompt, images } = await req.json();
    if (typeof prompt !== "string" || !Array.isArray(images) || images.length < 1 || images.length > 5)
      return json({ error: "bad_request" }, 400);
    let size = 0;
    const content: unknown[] = [];
    for (const im of images) {
      if (!/^image\/(jpeg|png|webp)$/.test(im?.media_type) || typeof im?.data !== "string")
        return json({ error: "bad_image" }, 400);
      size += im.data.length;
      content.push({ type: "image", source: { type: "base64", media_type: im.media_type, data: im.data } });
    }
    if (size > 14_000_000) return json({ error: "too_large", message: "файлы слишком большие" }, 413);
    content.push({ type: "text", text: prompt.slice(0, 20000) + "\n\nReply with the JSON object only." });

    const r = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" },
      body: JSON.stringify({ model: MODEL, max_tokens: 1500, messages: [{ role: "user", content }] }),
    });
    const out = await r.json().catch(() => null);
    if (!r.ok)
      return json({ error: r.status === 429 ? "rate_limited" : "upstream", message: out?.error?.message || "HTTP " + r.status }, 502);
    const text = (out?.content || []).filter((c: { type: string }) => c.type === "text").map((c: { text: string }) => c.text).join("");
    return json({ text });
  } catch (e) {
    return json({ error: "server", message: String(e) }, 500);
  }
});
