// Нушики — Edge Function "remind"
// Вечірнє нагадування дитині, якщо задачі на сьогодні не зроблені.
// Викликається щогодини з pg_cron (див. supabase/reminder_cron.sql).
// Надсилає не більше одного нагадування на дитину на день, лише в годину,
// вибрану батьками, тож зайві виклики нічого не роблять.
// Секрети ті самі, що й у "notify": VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY, VAPID_SUBJECT.

import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

function serviceKey(): string {
  const legacy = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (legacy) return legacy;
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    return keys.default ?? Object.values(keys)[0];
  } catch { return ""; }
}
webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT") ?? "mailto:parent@example.com",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

const WD = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
export function localNow(tz: string, d = new Date()) {
  let f: Intl.DateTimeFormat;
  try {
    f = new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", hourCycle: "h23", weekday: "short" });
  } catch {
    f = new Intl.DateTimeFormat("en-CA", { timeZone: "Europe/Kiev", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", hourCycle: "h23", weekday: "short" });
  }
  const p = Object.fromEntries(f.formatToParts(d).map((x) => [x.type, x.value]));
  return { date: `${p.year}-${p.month}-${p.day}`, hour: Number(p.hour) % 24, wd: WD.indexOf(p.weekday) };
}

// понеділок тижня для дати "YYYY-MM-DD"
function weekStart(date: string) {
  const d = new Date(date + "T12:00:00Z");
  d.setUTCDate(d.getUTCDate() - ((d.getUTCDay() + 6) % 7));
  return d.toISOString().slice(0, 10);
}

function nush(n: number) {
  const a = Math.abs(n) % 100, b = a % 10;
  if (a > 10 && a < 20) return "балів";
  if (b === 1) return "бал";
  if (b >= 2 && b <= 4) return "бали";
  return "балів";
}
function zadach(n: number) {
  const a = n % 100, b = n % 10;
  if (a > 10 && a < 20) return "задач";
  if (b === 1) return "задача";
  if (b >= 2 && b <= 4) return "задачі";
  return "задач";
}

Deno.serve(async () => {
  try {
    const db = createClient(Deno.env.get("SUPABASE_URL")!, serviceKey());
    const { data: fams, error } = await db.from("families")
      .select("id, timezone, reminder_hour, reminder_enabled").eq("reminder_enabled", true);
    if (error) throw error;

    const results: unknown[] = [];
    for (const f of fams ?? []) {
      const now = localNow(f.timezone || "Europe/Kyiv");
      if (now.hour !== f.reminder_hour) continue;

      const [kids, tasks, comps] = await Promise.all([
        db.from("profiles").select("id, display_name").eq("family_id", f.id).eq("role", "child"),
        db.from("tasks").select("id, title, emoji, points, days, child_id, once_per_week, one_time").eq("family_id", f.id).eq("active", true),
        db.from("completions").select("task_id, child_id, status, for_date").eq("family_id", f.id).gte("for_date", weekStart(now.date)),
      ]);

      for (const k of kids.data ?? []) {
        const todo = (tasks.data ?? [])
          .filter((t) => (t.one_time || (t.days ?? []).includes(now.wd)) && (!t.child_id || t.child_id === k.id))
          .filter((t) => !(comps.data ?? []).some((c) => c.task_id === t.id && c.child_id === k.id && c.status !== "rejected"
            && (c.for_date === now.date || t.once_per_week || t.one_time)));
        if (!todo.length) continue;

        // запис спершу: якщо вже є — нагадування сьогодні вже було
        const ins = await db.from("reminders_sent").insert({ family_id: f.id, child_id: k.id, for_date: now.date });
        if (ins.error) continue;

        const pts = todo.reduce((s, t) => s + t.points, 0);
        const list = todo.slice(0, 3).map((t) => `${t.emoji} ${t.title}`).join(", ") + (todo.length > 3 ? "…" : "");
        const payload = JSON.stringify({
          title: `🌙 ${k.display_name}, ще ${todo.length} ${zadach(todo.length)} на сьогодні`,
          body: `${list}. Можна заробити ще ${pts} ${nush(pts)}!`,
          url: "./",
        });

        const { data: subs } = await db.from("push_subscriptions").select("*").eq("user_id", k.id);
        let sent = 0;
        for (const s of subs ?? []) {
          try {
            await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 60 * 60 * 3, urgency: "high" });
            sent++;
          } catch (e) {
            const code = (e as { statusCode?: number }).statusCode;
            if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("endpoint", s.endpoint);
            else console.error("push error", code, e);
          }
        }
        results.push({ child: k.id, todo: todo.length, sent });
      }
    }
    return json({ ok: true, results });
  } catch (e) {
    console.error(e);
    return json({ error: (e as { message?: string })?.message ?? JSON.stringify(e) }, 500);
  }
});
