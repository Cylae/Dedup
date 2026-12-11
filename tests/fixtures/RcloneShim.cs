using System;
using System.IO;
using System.Threading;

internal static class RcloneShim
{
    private static int Main(string[] args)
    {
        string fixtures = Environment.GetEnvironmentVariable("DEDUP_TEST_RCLONE_FIXTURES");
        if (String.IsNullOrEmpty(fixtures) || args.Length == 0) return 64;
        File.AppendAllText(Path.Combine(fixtures, "calls.tsv"), String.Join("\t", args) + Environment.NewLine);
        switch (args[0])
        {
            case "listremotes":
                Console.Write(File.ReadAllText(Path.Combine(fixtures, "remotes.json")));
                return 0;
            case "lsjson":
                if (Environment.GetEnvironmentVariable("DEDUP_TEST_RCLONE_MODE") == "timeout")
                    Thread.Sleep(15000);
                if (Environment.GetEnvironmentVariable("DEDUP_TEST_RCLONE_MODE") == "rate-limit")
                {
                    // Some rclone retries yield a partial JSON listing before the final API failure.
                    Console.Write("[\n");
                    Console.Error.WriteLine("429 userRateLimitExceeded");
                    return 5;
                }
                string leaf = args[1].Substring(args[1].LastIndexOfAny(new[] { ':', '/' }) + 1);
                string name = Array.IndexOf(args, "--stat") >= 0 ? "stat-" + leaf + ".json" : "inventory.json";
                Console.Write(File.ReadAllText(Path.Combine(fixtures, name)));
                return 0;
            case "deletefile":
                if (Array.IndexOf(args, "--drive-use-trash=true") < 0) return 65;
                File.WriteAllText(Path.Combine(fixtures, "trashed.txt"), args[1]);
                return 0;
            default:
                Console.Error.WriteLine("Unexpected command");
                return 66;
        }
    }
}
