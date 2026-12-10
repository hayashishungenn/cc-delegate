using System;
using System.IO;
using System.Threading;
public class FakeClaude {
    public static int Main(string[] args) {
        try { File.WriteAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "args.txt"), string.Join("\n", args)); } catch {}
        string sleepMs = Environment.GetEnvironmentVariable("CC_DELEGATE_FAKE_SLEEP_MS");
        int ms = 0;
        if (!string.IsNullOrEmpty(sleepMs)) { int.TryParse(sleepMs, out ms); }
        if (ms > 0) { Thread.Sleep(ms); }
        Console.WriteLine("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"session_id\":\"00000000-0000-0000-0000-000000000001\",\"result\":\"FAKE-OK\",\"num_turns\":1,\"duration_ms\":5,\"total_cost_usd\":0,\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0},\"modelUsage\":{\"fake-model\":{\"inputTokens\":1,\"outputTokens\":1,\"cacheReadInputTokens\":0,\"cacheCreationInputTokens\":0,\"costUSD\":0}},\"permission_denials\":[],\"subagent_stats\":{\"spawned\":0}}");
        return 0;
    }
}
