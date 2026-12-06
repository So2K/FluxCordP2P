using System.Net.Http;
using System.Net.WebSockets;
using System.Text.Json;

namespace FluxCord;

// Shims for the Discord REST/gateway plumbing that the shared UI code (ported from FluxCord 1.1.21) expects.
// FluxCord P2P talks to the Jetson hub, not to discord.com: REST and gateway calls are no-ops that report failure,
// so the Discord-only features degrade quietly instead of sending the room secret anywhere.
public sealed partial class DiscordClient
{
    private ClientWebSocket? _gw => null;
    private string _token => "";
    private long _lastThrottledNotifyTick;

    private Task<HttpResponseMessage?> SendRestAsync(Func<HttpRequestMessage> buildReq, string tag)
        => Task.FromResult<HttpResponseMessage?>(null);

    private static Task SendWsTextAsync(ClientWebSocket? ws, string text, CancellationToken ct) => Task.CompletedTask;

    private void NotifyThrottled(int minIntervalMs = 300)
    {
        long now = Environment.TickCount64;
        if (now - Interlocked.Read(ref _lastThrottledNotifyTick) < minIntervalMs) return;
        Interlocked.Exchange(ref _lastThrottledNotifyTick, now);
        Notify();
    }

    private static ulong ParsePermBits(JsonElement el)
    {
        if (el.ValueKind == JsonValueKind.String && ulong.TryParse(el.GetString(), out var s)) return s;
        if (el.ValueKind == JsonValueKind.Number && el.TryGetUInt64(out var n)) return n;
        return 0UL;
    }

    private static void RebuildGuildVisibleChannels(DiscordGuild g) { }

    private static (string UserId, string Status, string Activity) ExtractPresenceTuple(JsonElement pr)
    {
        string uid = "";
        if (pr.TryGetProperty("user_id", out var uie) && uie.ValueKind == JsonValueKind.String) uid = uie.GetString() ?? "";
        else if (pr.TryGetProperty("user", out var u) && u.ValueKind == JsonValueKind.Object && u.TryGetProperty("id", out var ie)) uid = ie.GetString() ?? "";
        string st = pr.TryGetProperty("status", out var se) && se.ValueKind == JsonValueKind.String ? se.GetString() ?? "offline" : "offline";
        return (uid, st, "");
    }

    private (bool Changed, bool IsFriend) ApplyPresenceTuple(string uid, string st, string act, bool allowInsert = false)
    {
        if (string.IsNullOrEmpty(uid)) return (false, false);
        bool changed = false;
        if (Users.TryGetValue(uid, out var uo))
        {
            if (uo.Status != st || uo.ActivityText != act) { uo.Status = st; uo.ActivityText = act; changed = true; }
        }
        else if (allowInsert)
        {
            Users[uid] = new DiscordUser { Id = uid, Status = st, ActivityText = act };
            changed = true;
        }
        bool isFriend = false;
        lock (Friends)
        {
            var fr = Friends.FirstOrDefault(f => f.UserId == uid);
            if (fr != null)
            {
                isFriend = true;
                if (fr.Status != st || fr.ActivityText != act) { fr.Status = st; fr.ActivityText = act; changed = true; }
            }
        }
        return (changed, isFriend);
    }

    private static (string Display, string ApiKey) ParseEmojiKey(JsonElement em)
    {
        string name = em.TryGetProperty("name", out var en) && en.ValueKind == JsonValueKind.String ? en.GetString() ?? "" : "";
        string id = em.TryGetProperty("id", out var ei) && ei.ValueKind == JsonValueKind.String ? ei.GetString() ?? "" : "";
        if (string.IsNullOrEmpty(name)) return ("", "");
        if (!string.IsNullOrEmpty(id)) return ($":{name}:", $"{name}:{id}");
        return (name, name);
    }
}
