// Нушики — Edge Function "notify"
// Надсилає push-сповіщення батькам або дитині після подій у застосунку.
// Потрібні секрети (Edge Functions → Secrets): VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT
// SUPABASE_URL і SUPABASE_SERVICE_ROLE_KEY Supabase підставляє автоматично.

import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
// Старі проєкти мають SUPABASE_SERVICE_ROLE_KEY, нові — SUPABASE_SECRET_KEYS (JSON)
function serviceKey(): string {
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    return keys.default ?? Object.values(keys)[0];
  } catch { return ""; }
}
const SERVICE_KEY = serviceKey();
webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT") ?? "mailto:parent@example.com",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function nush(n: number) {
  const a = Math.abs(n) % 100, b = a % 10;
  if (a > 10 && a < 20) return "балів";
  if (b === 1) return "бал";
  if (b >= 2 && b <= 4) return "бали";
  return "балів";
}
const fmt = (n: number) => `${n} ${nush(n)}`;
const money = (v: number | string) => `${Number(v).toLocaleString("uk-UA", { maximumFractionDigits: 2 })} грн`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const db = createClient(SUPABASE_URL, SERVICE_KEY);
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: { user } } = await db.auth.getUser(token);
    if (!user) return json({ error: "unauthorized" }, 401);

    const { data: me } = await db.from("profiles").select("*").eq("id", user.id).single();
    if (!me) return json({ error: "no profile" }, 403);

    const { event, id } = await req.json();
    const fam = me.family_id;
    const parents = async () =>
      ((await db.from("profiles").select("id").eq("family_id", fam).eq("role", "parent")).data ?? []).map((p) => p.id);

    let to: string[] = [];
    let title = "", body = "";

    if (event === "completion" || event === "completion_reviewed") {
      const { data: c } = await db.from("completions").select("*, tasks(title, emoji)").eq("id", id).single();
      if (!c || c.family_id !== fam) return json({ error: "not found" }, 404);
      const t = c.tasks ?? { title: "Задача", emoji: "⭐" };
      if (event === "completion") {
        if (c.child_id !== me.id) return json({ error: "forbidden" }, 403);
        to = await parents();
        title = `${me.emoji} ${me.display_name}: задачу виконано`;
        body = `${t.emoji} ${t.title} · +${fmt(c.points)}${c.photo_path ? " · 📷 є фото" : ""}. Натисніть, щоб перевірити.`;
      } else {
        if (me.role !== "parent") return json({ error: "forbidden" }, 403);
        to = [c.child_id];
        title = c.status === "approved" ? "✅ Задачу зараховано!" : "↩️ Треба переробити";
        body = `${t.emoji} ${t.title}${c.status === "approved" ? ` · +${fmt(c.points)}` : ""}`;
      }
    } else if (event === "exchange" || event === "exchange_reviewed") {
      const { data: x } = await db.from("exchanges").select("*").eq("id", id).single();
      if (!x || x.family_id !== fam) return json({ error: "not found" }, 404);
      if (event === "exchange") {
        if (x.child_id !== me.id) return json({ error: "forbidden" }, 403);
        to = await parents();
        title = `💸 ${me.display_name} хоче обміняти магічні бали`;
        body = `${fmt(x.points)} → ${money(x.uah)}`;
      } else {
        if (me.role !== "parent") return json({ error: "forbidden" }, 403);
        to = [x.child_id];
        title = x.status === "approved" ? "💸 Гроші твої!" : "Обмін відхилено";
        body = `${fmt(x.points)} → ${money(x.uah)}`;
      }
    } else if (event === "points_adjusted") {
      const { data: l } = await db.from("ledger").select("*").eq("id", id).single();
      if (!l || l.family_id !== fam || me.role !== "parent") return json({ error: "not found" }, 404);
      to = [l.child_id];
      title = l.amount > 0 ? `🎉 Бонус від ${me.emoji} ${me.display_name}!` : `⚠️ ${me.emoji} ${me.display_name}: знято бали`;
      body = `${l.amount > 0 ? "+" : "−"}${fmt(Math.abs(l.amount))}${l.reason ? ` · ${l.reason}` : ""}`;
    } else if (event === "gift_sent" || event === "gift_opened") {
      const { data: g } = await db.from("gifts").select("*").eq("id", id).single();
      if (!g || g.family_id !== fam) return json({ error: "not found" }, 404);
      if (event === "gift_sent") {
        if (me.role !== "parent" || g.from_id !== me.id) return json({ error: "forbidden" }, 403);
        to = [g.child_id];
        title = `🎁 ${me.emoji} ${me.display_name} надсилає тобі подарунок!`;
        body = `${g.reason ? `«${g.reason}» ` : ""}Відкрий, щоб дізнатися, скільки магічних балів усередині 🐱`;
      } else {
        if (g.child_id !== me.id) return json({ error: "forbidden" }, 403);
        to = await parents();
        title = `🎁 ${me.emoji} ${me.display_name}: подарунок відкрито!`;
        body = `+${fmt(g.amount)}${g.reason ? ` · ${g.reason}` : ""}`;
      }
    } else {
      return json({ error: "unknown event" }, 400);
    }

    if (!to.length) return json({ sent: 0 });
    const { data: subs } = await db.from("push_subscriptions").select("*").in("user_id", to);
    const payload = JSON.stringify({ title, body, url: "./" });

    let sent = 0;
    await Promise.all((subs ?? []).map(async (s) => {
      try {
        await webpush.sendNotification(
          { endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } },
          payload,
          { TTL: 60 * 60 * 24, urgency: "high" },
        );
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("endpoint", s.endpoint);
        else console.error("push error", code, e);
      }
    }));
    return json({ sent });
  } catch (e) {
    console.error(e);
    return json({ error: (e as { message?: string })?.message ?? JSON.stringify(e) }, 500);
  }
});
